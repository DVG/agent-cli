# frozen_string_literal: true

require 'yaml'
require 'json'
require 'shellwords'

module AgentCli
  # Loads and queries ~/.config/agent-cli/config.yaml and resolves which project
  # a command applies to.
  class Config
    DEFAULT_CONFIG_DIR = File.expand_path('~/.config/agent-cli')

    class << self
      # Allow overriding the config dir (used by tests, and handy for sandboxing).
      def config_dir
        env = ENV['AGENT_CLI_CONFIG_DIR']
        env && !env.empty? ? File.expand_path(env) : DEFAULT_CONFIG_DIR
      end

      def config_path
        File.join(config_dir, 'config.yaml')
      end

      def exist?
        File.exist?(config_path)
      end

      # Raises if no config file is present.
      def load
        new(read_yaml(config_path))
      end

      # Returns a Config or nil if the file is missing/unreadable. Used at CLI
      # class-load time to declare dynamic options without exploding pre-install.
      def load_or_nil
        return nil unless exist?

        new(read_yaml(config_path))
      rescue StandardError
        nil
      end

      private

      def read_yaml(path)
        YAML.safe_load_file(path) || {}
      end
    end

    attr_reader :raw

    def initialize(raw)
      @raw = raw || {}
    end

    def worktree_root
      File.expand_path(@raw['worktree_root'] || '~/code/worktrees')
    end

    def project_names
      projects_raw.keys
    end

    def projects_raw
      @raw['projects'] || {}
    end

    def project(name)
      data = projects_raw[name.to_s]
      return nil unless data

      Project.new(name.to_s, data, worktree_root)
    end

    def projects
      project_names.map { |n| project(n) }
    end

    # Union of every project's declared variables -> Thor option type symbol.
    # Used to declare --<var> options on `create` / `mount`.
    def variable_options
      opts = {}
      projects.each do |proj|
        proj.variables.each do |vname, meta|
          opts[vname] ||= ((meta && meta['type']) || 'numeric').to_sym
        end
      end
      opts
    end

    # Union of every project's task names. Used to declare --skip-<task> flags.
    def task_names
      projects.flat_map(&:task_names).uniq
    end

    # Resolution precedence: explicit name -> cwd .agent.json project ->
    # cwd's git main worktree matched against a configured repo_path -> nil.
    # Returns [project_or_nil, reason_symbol].
    def resolve_project(explicit_name, cwd: Dir.pwd)
      if explicit_name
        proj = project(explicit_name)
        return [proj, proj ? :explicit : :unknown_project]
      end

      if (meta = agent_json_in(cwd)) && (proj = project(meta['project']))
        return [proj, :agent_json]
      end

      if (proj = project_for_repo(cwd))
        return [proj, :cwd_repo]
      end

      [nil, :unresolved]
    end

    # Reads a .agent.json sitting in the given directory, or nil.
    def agent_json_in(dir)
      path = File.join(dir, '.agent.json')
      return nil unless File.exist?(path)

      JSON.parse(File.read(path))
    rescue StandardError
      nil
    end

    private

    def project_for_repo(cwd)
      main = main_worktree_path(cwd)
      return nil unless main

      projects.find { |proj| proj.repo_path == main }
    end

    def main_worktree_path(cwd)
      out = `git -C #{Shellwords.escape(cwd)} worktree list --porcelain 2>/dev/null`.strip
      return nil if out.empty?

      first = out.split("\n\n").first
      m = first.match(/^worktree (.+)$/)
      m && File.expand_path(m[1])
    end
  end
end
