# frozen_string_literal: true

require 'English'
require 'fileutils'
require 'json'
require 'shellwords'
require 'time'
require 'colorize'

module AgentCli
  # The agent-worktree engine, parameterized by a resolved Project.
  # Creates an isolated git worktree + Docker stack per agent, driven by config.
  class Runner
    NAME_PATTERN = /\A[a-z0-9]([a-z0-9-]*[a-z0-9])?\z/
    MAX_NAME_LENGTH = 40

    EPHEMERAL_FILES = ['.agent.json', 'compose.override.yaml', 'CLAUDE.md'].freeze

    attr_reader :project

    def initialize(project)
      @project = project
    end

    def create(name, opts)
      validate_name!(name)
      agent_path = project.agent_path(name)
      abort "Agent '#{name}' already exists at #{agent_path}".red if Dir.exist?(agent_path)

      branch = opts[:branch]
      branch_auto_created = branch.nil?
      branch ||= "#{project.branch_prefix}#{name}"

      if branch_auto_created
        base = opts[:base] || project.base
        puts "Creating branch '#{branch}' from '#{base}'...".green
        git('branch', branch, base) || abort("Failed to create branch '#{branch}' from '#{base}'".red)
      end

      FileUtils.mkdir_p(project.worktree_base_dir)
      puts "Creating worktree at #{agent_path}...".green
      unless git('worktree', 'add', agent_path, branch)
        git('branch', '-D', branch) if branch_auto_created
        abort 'Failed to create worktree'.red
      end

      vars = collect_variables(opts)

      # Metadata first so `destroy` works even if a later step fails.
      write_metadata(name, branch: branch, branch_auto_created: branch_auto_created, variables: vars)
      copy_env_files(name)
      render_templates(name, vars)

      puts 'Building Docker images...'.green
      agent_compose(name, 'build') || abort('Docker build failed'.red)

      puts 'Starting containers...'.green
      agent_compose(name, 'up', '-d') || abort('Failed to start containers'.red)

      wait_for_ready(name)
      run_post_create(name, opts)

      print_summary(name, branch, branch_auto_created, vars, opts)
    end

    def list
      base = project.worktree_base_dir
      agents = agent_names
      if agents.empty?
        puts 'No agents found.'.yellow
        return
      end

      puts 'Agents:'.green
      puts '-' * 60
      agents.each do |name|
        meta = read_metadata(name)
        running = containers_running?(name)
        status = running ? 'running'.ljust(20).green : 'stopped'.ljust(20).yellow
        ports = port_summary(meta)
        puts "  #{name.ljust(20)} #{status} #{meta['branch'].to_s.ljust(25)} #{ports}"
      end
    end

    def start(name)
      name = resolve_name(name)
      validate_agent_exists!(name)
      puts "Starting agent '#{name}'...".green
      agent_compose(name, 'up', '-d') || abort('Failed to start agent'.red)
      puts "Agent '#{name}' started.".green
    end

    def stop(name)
      name = resolve_name(name)
      validate_agent_exists!(name)
      puts "Stopping agent '#{name}'...".green
      agent_compose(name, 'stop') || abort('Failed to stop agent'.red)
      puts "Agent '#{name}' stopped.".green
    end

    def destroy(name, opts)
      name = resolve_name(name)
      agent_path = project.agent_path(name)
      unless Dir.exist?(agent_path)
        abort "Agent '#{name}' not found. Run `agent list` to see available agents.".red
      end

      meta = begin
        read_metadata(name)
      rescue StandardError
        nil
      end

      unless opts[:force]
        print "Destroy agent '#{name}' and all its data? (y/N): "
        response = $stdin.gets.to_s.chomp.downcase
        abort 'Cancelled.'.yellow unless %w[y yes].include?(response)
      end

      # Move out of the agent directory before destroying it.
      if Dir.pwd.start_with?(agent_path)
        Dir.chdir(File.dirname(agent_path))
        puts "Changed directory to #{Dir.pwd}".green
      end

      puts 'Removing Docker containers, volumes, and images...'.green
      agent_compose(name, 'down', '--volumes', '--rmi', 'all')

      puts 'Removing worktree...'.green
      unless git('worktree', 'remove', agent_path, '--force')
        puts 'Warning: worktree removal failed, removing directory manually'.yellow
      end

      if Dir.exist?(agent_path)
        FileUtils.rm_rf(agent_path)
        git('worktree', 'prune')
      end

      if meta && meta['branch_auto_created'] && meta['branch']
        puts "Deleting branch '#{meta['branch']}'...".green
        git('branch', '-D', meta['branch'])
      end

      puts "Agent '#{name}' destroyed.".green
    end

    def nuke
      agents = agent_names
      if agents.empty?
        puts 'No agents found.'.yellow
        return
      end

      puts "This will destroy #{agents.length} agent(s) for project '#{project.name}':".red
      agents.each { |name| puts "  - #{name}" }
      print "\nAre you sure? Type 'nuke' to confirm: "
      abort 'Cancelled.'.yellow unless $stdin.gets.to_s.chomp == 'nuke'

      agents.each do |name|
        puts "\nDestroying '#{name}'...".green
        destroy(name, force: true)
      end
      puts "\nAll agents destroyed.".green
    end

    def mount(name, opts)
      name = resolve_name(name)
      validate_agent_exists!(name)
      meta = read_metadata(name)
      vars = meta['variables'] || {}

      project.variable_names.each do |vname|
        value = opts[vname.to_sym]
        vars[vname] = value unless value.nil?
      end

      if vars.values.all?(&:nil?)
        abort "No ports configured — pass one of: #{project.variable_names.map { |v| "--#{v}" }.join(', ')}".red
      end

      puts "Mounting ports for agent '#{name}'...".green
      render_templates(name, vars)
      meta['variables'] = vars
      write_metadata_raw(name, meta)
      agent_compose(name, 'up', '-d') || abort('Failed to apply port change'.red)
      puts "Agent '#{name}': #{port_summary(meta)}.".green
    end

    def unmount(name)
      name = resolve_name(name)
      validate_agent_exists!(name)
      meta = read_metadata(name)
      vars = meta['variables'] || {}
      primary = project.primary_variable

      vars[primary] = nil if primary
      puts "Unmounting #{primary} for agent '#{name}'...".green
      render_templates(name, vars)
      meta['variables'] = vars
      write_metadata_raw(name, meta)
      agent_compose(name, 'up', '-d') || abort('Failed to apply port change'.red)
      remaining = port_summary(meta)
      note = remaining == 'headless' ? '' : " (#{remaining} still active)"
      puts "Agent '#{name}' #{primary} removed#{note}.".green
    end

    # cmd is the array of command tokens after `--`.
    def run(cmd)
      name = default_agent_name
      abort 'Not inside an agent worktree (no .agent.json in the current directory).'.red if name.nil?
      validate_agent_exists!(name)
      abort 'No command specified. Usage: agent run -- COMMAND...'.red if cmd.empty?

      Kernel.exec(*compose_base(name), 'run', '--rm', project.service, *cmd)
    end

    private

    # ── validation / name resolution ────────────────────────────────────────

    def validate_name!(name)
      abort "Agent name must be #{MAX_NAME_LENGTH} characters or fewer".red if name.length > MAX_NAME_LENGTH
      return if name.match?(NAME_PATTERN)

      abort 'Agent name must be lowercase alphanumeric with hyphens (e.g. "feature-x")'.red
    end

    def validate_agent_exists!(name)
      return if File.exist?(File.join(project.agent_path(name), '.agent.json'))

      abort "Agent '#{name}' not found. Run `agent list` to see available agents.".red
    end

    def default_agent_name
      path = File.join(Dir.pwd, '.agent.json')
      return nil unless File.exist?(path)

      JSON.parse(File.read(path))['name']
    rescue StandardError
      nil
    end

    def resolve_name(name)
      name ||= default_agent_name
      abort 'No agent name given and no .agent.json found in the current directory.'.red if name.nil?
      name
    end

    def agent_names
      base = project.worktree_base_dir
      return [] unless Dir.exist?(base)

      Dir.children(base).sort.select { |e| File.exist?(File.join(base, e, '.agent.json')) }
    end

    # ── variables / metadata ────────────────────────────────────────────────

    def collect_variables(opts)
      project.variable_names.each_with_object({}) do |vname, acc|
        acc[vname] = opts[vname.to_sym]
      end
    end

    def write_metadata(name, branch:, branch_auto_created:, variables:)
      meta = {
        'name' => name,
        'project' => project.name,
        'branch' => branch,
        'branch_auto_created' => branch_auto_created,
        'variables' => variables,
        'created_at' => Time.now.utc.iso8601
      }
      write_metadata_raw(name, meta)
      skip_worktree(name, '.agent.json')
    end

    def write_metadata_raw(name, meta)
      File.write(File.join(project.agent_path(name), '.agent.json'), "#{JSON.pretty_generate(meta)}\n")
    end

    def read_metadata(name)
      JSON.parse(File.read(File.join(project.agent_path(name), '.agent.json')))
    end

    def port_summary(meta)
      parts = (meta['variables'] || {}).reject { |_, v| v.nil? }.map { |k, v| "#{k}:#{v}" }
      parts.empty? ? 'headless' : parts.join(' ')
    end

    # ── env files / templates ───────────────────────────────────────────────

    def copy_env_files(name)
      agent_path = project.agent_path(name)
      project.env_files.each do |env_file|
        src = File.join(project.repo_path, env_file)
        if File.exist?(src)
          FileUtils.cp(src, File.join(agent_path, env_file))
          puts "Copied #{env_file}".green
        else
          puts "Warning: #{env_file} not found in repo, skipping".yellow
        end
      end
    end

    def render_templates(name, vars)
      ctx = template_context(name, vars)
      render_one(name, 'compose.override.yaml', ctx, required: true)
      render_one(name, 'CLAUDE.md', ctx, required: false)
    end

    def template_context(name, vars)
      ctx = {
        name: name,
        image: project.image(name),
        project: project.name,
        repo_path: project.repo_path
      }
      vars.each { |k, v| ctx[k.to_sym] = v }
      ctx
    end

    def render_one(name, filename, ctx, required:)
      template = File.join(Config.config_dir, project.name, "#{filename}.tt")
      unless File.exist?(template)
        if required
          abort "Missing required template #{template}.\n" \
                "Create it (see the README \"Templates\" section), or run " \
                "`agent onboard #{project.name}` to scaffold a starter.".red
        end
        puts "Warning: template #{template} not found, skipping #{filename}".yellow
        return
      end

      File.write(File.join(project.agent_path(name), filename), TemplateRenderer.render(template, ctx))
      skip_worktree(name, filename)
    end

    # ── lifecycle hooks ─────────────────────────────────────────────────────

    def wait_for_ready(name)
      wf = project.wait_for
      return unless wf

      service = wf['service']
      command = Array(wf['command'])
      retries = wf['retries'] || 30
      interval = wf['interval'] || 2

      puts "Waiting for #{service} to be ready...".green
      retries.times do
        ok = system(*compose_base(name), 'exec', '-T', service, *command,
                    out: File::NULL, err: File::NULL)
        if ok
          puts "#{service} is ready.".green
          return
        end
        sleep interval
      end
      abort "Timed out waiting for #{service} to be ready".red
    end

    # Runs the project's post_create task list in order. Each entry is a task
    # name resolved against project.tasks; any task is skippable via --skip-<name>.
    def run_post_create(name, opts)
      project.post_create.each do |tname|
        steps = project.tasks[tname]
        unless steps
          defined = project.task_names.empty? ? '(none)' : project.task_names.join(', ')
          abort "Unknown task '#{tname}' referenced in post_create for project " \
                "'#{project.name}'. Defined tasks: #{defined}".red
        end

        if opts[:"skip_#{tname.tr('-', '_')}"]
          puts "Skipping task '#{tname}' (--skip-#{tname}).".yellow
          next
        end

        puts "Running task '#{tname}'...".green
        steps.each do |args|
          agent_compose(name, *args) || abort("Task '#{tname}' failed: docker compose #{args.join(' ')}".red)
        end
      end
    end

    # ── docker / git helpers ────────────────────────────────────────────────

    def compose_base(name)
      agent_path = project.agent_path(name)
      cmd = ['docker', 'compose', '--project-directory', agent_path]
      if project.compose_env_file
        cmd += ['--env-file', File.join(agent_path, project.compose_env_file)]
      end
      cmd
    end

    def agent_compose(name, *args)
      system(*compose_base(name), *args)
    end

    def containers_running?(name)
      base = compose_base(name).map { |a| Shellwords.escape(a) }.join(' ')
      output = `#{base} ps --status running -q 2>/dev/null`.strip
      !output.empty?
    end

    def git(*args)
      system('git', '-C', project.repo_path, *args)
    end

    def skip_worktree(name, file)
      system('git', '-C', project.agent_path(name), 'update-index', '--skip-worktree', file)
    end

    def print_summary(name, branch, branch_auto_created, vars, opts)
      puts "\nAgent '#{name}' created successfully!".green
      puts "  Path: #{project.agent_path(name)}"
      puts "  Branch: #{branch}"
      puts "  Base: #{opts[:base] || project.base}" if branch_auto_created
      set = vars.reject { |_, v| v.nil? }
      if set.empty?
        puts '  Ports: none (headless)'
      else
        set.each { |k, v| puts "  #{k}: #{v}" }
      end
    end
  end
end
