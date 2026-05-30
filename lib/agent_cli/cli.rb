# frozen_string_literal: true

require 'thor'
require 'colorize'
require 'fileutils'
require 'yaml'
require 'shellwords'

module AgentCli
  # Thor entrypoint. Resolves the target project, then delegates to Runner.
  class CLI < Thor
    # Variable options are declared dynamically from config so each project's
    # ports (rails_port, client_port, ...) appear as real --flags. Guarded so a
    # missing/broken config does not break `install`.
    VARIABLE_OPTIONS = (Config.load_or_nil&.variable_options || {}).freeze

    # Task names (union across projects) become --skip-<task> flags on `create`.
    # Guarded so a missing/broken config does not break `install`.
    TASK_NAMES = (Config.load_or_nil&.task_names || []).freeze

    def self.exit_on_failure?
      true
    end

    def self.declare_variable_options
      VARIABLE_OPTIONS.each do |vname, type|
        option vname.to_sym, type: type, desc: "Set #{vname}"
      end
    end

    def self.declare_skip_options
      TASK_NAMES.each do |tname|
        option :"skip_#{tname.tr('-', '_')}", type: :boolean, default: false,
                                              desc: "Skip the '#{tname}' task during create"
      end
    end

    desc 'install', 'Seed ~/.config/agent-cli, then install the `agent` binstub onto your PATH'
    option :bindir, type: :string, desc: 'Directory to install the `agent` binstub into (default: Homebrew bin)'
    option :yes, type: :boolean, default: false, aliases: '-y', desc: 'Accept the default binstub location without prompting'
    def install
      Installer.run(bindir: options[:bindir], assume_yes: options[:yes])
    end

    desc 'create NAME', 'Create a new agent worktree with an isolated Docker stack'
    declare_variable_options
    declare_skip_options
    option :branch, type: :string, desc: 'Existing branch to use (default: <branch_prefix><NAME>)'
    option :base, type: :string, desc: 'Base branch/ref for the new branch (default: project base)'
    option :project, type: :string, desc: 'Project name (else inferred from the current directory)'
    def create(name)
      runner_for(options[:project]).create(name, options)
    end

    desc 'list', 'List all agent worktrees for a project'
    option :project, type: :string
    def list
      runner_for(options[:project]).list
    end

    desc 'start [NAME]', 'Start an existing agent stack'
    option :project, type: :string
    def start(name = nil)
      runner_for(options[:project]).start(name)
    end

    desc 'stop [NAME]', 'Stop an agent stack'
    option :project, type: :string
    def stop(name = nil)
      runner_for(options[:project]).stop(name)
    end

    desc 'destroy [NAME]', 'Destroy an agent worktree and its Docker resources'
    option :project, type: :string
    option :force, type: :boolean, default: false, desc: 'Skip confirmation prompt'
    def destroy(name = nil)
      runner_for(options[:project]).destroy(name, options)
    end

    desc 'nuke', 'Destroy ALL agent worktrees for a project'
    option :project, type: :string
    def nuke
      runner_for(options[:project]).nuke
    end

    desc 'mount [NAME]', 'Expose/update ports for an agent and re-render its compose override'
    declare_variable_options
    option :project, type: :string
    def mount(name = nil)
      runner_for(options[:project]).mount(name, options)
    end

    desc 'unmount [NAME]', 'Remove the primary port mapping for an agent'
    option :project, type: :string
    def unmount(name = nil)
      runner_for(options[:project]).unmount(name)
    end

    desc 'run -- COMMAND...', 'Run a command in the current agent container (from inside its worktree)'
    option :project, type: :string
    stop_on_unknown_option! :run_command
    map 'run' => :run_command
    def run_command(*cmd)
      runner_for(options[:project]).run(cmd)
    end

    desc 'onboard [PROJECT]', 'Interactively add a project to config.yaml and scaffold its templates'
    def onboard(name = nil)
      ensure_config!
      onboard_project(name)
    end

    private

    def runner_for(explicit_name)
      Runner.new(resolve_project!(explicit_name))
    end

    def ensure_config!
      return if Config.exist?

      abort "No config found at #{Config.config_path}.\nRun `agent install` first.".red
    end

    def resolve_project!(explicit_name)
      ensure_config!
      config = Config.load
      project, reason = config.resolve_project(explicit_name)
      return project if project

      case reason
      when :unknown_project
        abort "Unknown project '#{explicit_name}'. Configured: #{config.project_names.join(', ')}".red
      else
        abort <<~MSG.red
          Could not determine which project to use.
          Pass --project <name> (configured: #{config.project_names.join(', ')}),
          or run this from inside a configured repo / agent worktree.
          To add the current repo, run `agent onboard`.
        MSG
      end
    end

    # ── onboard ───────────────────────────────────────────────────────────

    def onboard_project(name)
      default_repo = current_repo_root
      name ||= ask('Project name:', default: default_repo ? File.basename(default_repo) : nil)
      abort 'Project name is required.'.red if name.to_s.empty?

      data = {
        'repo_path' => ask('Repo path:', default: default_repo || Dir.pwd),
        'worktree_root' => ask('Worktree subdir (relative to global root):', default: "#{name}-agents"),
        'branch_prefix' => ask('Branch prefix:', default: 'agent/'),
        'base' => ask('Base branch:', default: 'main'),
        'image_prefix' => ask('Docker image prefix:', default: "#{name.tr('-', '_')}_agent_"),
        'service' => ask('Primary compose service:', default: 'app')
      }

      env_files = ask('Env files to copy (space-separated):', default: '.env').split(/\s+/).reject(&:empty?)
      data['env_files'] = env_files
      compose_env = ask('compose --env-file (blank for none):', default: '')
      data['compose_env_file'] = compose_env.empty? ? nil : compose_env

      var_names = ask('Variable/port names (space-separated):', default: 'app_port').split(/\s+/).reject(&:empty?)
      data['variables'] = var_names.each_with_object({}) { |v, h| h[v] = { 'type' => 'numeric' } }
      data['wait_for'] = nil
      data['tasks'] = {}
      data['post_create'] = []

      append_project_to_config(name, data)
      scaffold_templates(name, data)
      puts "\nAdded project '#{name}' to #{Config.config_path}.".green
      puts "Edit #{File.join(Config.config_dir, name)}/*.tt to taste.".green
    end

    def append_project_to_config(name, data)
      raw = YAML.safe_load_file(Config.config_path) || {}
      raw['projects'] ||= {}
      if raw['projects'].key?(name)
        abort "Project '#{name}' already exists in #{Config.config_path}.".red
      end
      raw['projects'][name] = data
      File.write(Config.config_path, raw.to_yaml)
    end

    def scaffold_templates(name, data)
      dir = File.join(Config.config_dir, name)
      FileUtils.mkdir_p(dir)
      write_if_absent(File.join(dir, 'compose.override.yaml.tt'), example_compose_template(data))
      write_if_absent(File.join(dir, 'CLAUDE.md.tt'), example_claude_template)
    end

    def write_if_absent(path, content)
      if File.exist?(path)
        puts "  exists, skipping #{path}".yellow
      else
        File.write(path, content)
        puts "  wrote #{path}".green
      end
    end

    def example_compose_template(data)
      service = data['service']
      var = data['variables'].keys.first
      container = 3000
      <<~ERB
        # Auto-generated by agent -- DO NOT EDIT
        services:
          #{service}:
            image: <%= image %>
        <% if #{var} -%>
            ports: !override
              - "<%= #{var} %>:#{container}"
        <% else -%>
            ports: !override []
        <% end -%>
            networks: !override
              - default
        networks: !override
          default:
      ERB
    end

    def example_claude_template
      <<~ERB
        # Agent Worktree

        Ephemeral agent worktree. Agent name: `<%= name %>`.

        All commands run inside Docker via `bin/run`.
      ERB
    end

    def current_repo_root
      out = `git -C #{Shellwords.escape(Dir.pwd)} rev-parse --show-toplevel 2>/dev/null`.strip
      out.empty? ? nil : out
    end
  end
end
