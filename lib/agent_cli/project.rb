# frozen_string_literal: true

require 'pathname'

module AgentCli
  # A single project entry resolved from config, with all the per-project knobs
  # the runner needs (paths, image naming, env files, lifecycle hooks).
  class Project
    attr_reader :name, :raw

    def initialize(name, raw, global_worktree_root)
      @name = name
      @raw = raw || {}
      @global_worktree_root = global_worktree_root
    end

    def repo_path
      File.expand_path(@raw.fetch('repo_path'))
    end

    # Base directory holding this project's agent worktrees.
    # Absolute (or ~-prefixed) worktree_root is used as-is; a relative value is
    # joined onto the global worktree_root. Defaults to "<name>-agents".
    def worktree_base_dir
      wr = @raw['worktree_root'] || "#{name}-agents"
      if wr.start_with?('~', '/')
        File.expand_path(wr)
      else
        File.join(@global_worktree_root, wr)
      end
    end

    def agent_path(agent_name)
      File.join(worktree_base_dir, agent_name)
    end

    def branch_prefix
      @raw['branch_prefix'] || 'agent/'
    end

    def base
      @raw['base'] || 'main'
    end

    def image_prefix
      @raw['image_prefix'] || "#{name.tr('-', '_')}_agent_"
    end

    def image(agent_name)
      "#{image_prefix}#{agent_name.tr('-', '_')}"
    end

    def service
      @raw['service'] || 'app'
    end

    def env_files
      Array(@raw['env_files'])
    end

    def compose_env_file
      v = @raw['compose_env_file']
      v && !v.to_s.empty? ? v : nil
    end

    # Hash of variable name => metadata hash ({ "type" => ..., "container_port" => ... }).
    def variables
      @raw['variables'] || {}
    end

    def variable_names
      variables.keys
    end

    # The variable treated as the "exposed" port for unmount (first declared).
    def primary_variable
      variable_names.first
    end

    # nil, or { "service" =>, "command" =>, "retries" =>, "interval" => }.
    def wait_for
      @raw['wait_for']
    end

    # Named tasks: { "task_name" => [[compose, arg, list], ...] }. Each task
    # value is a list of docker-compose arg arrays (steps); a bare single
    # command (flat array of strings) is normalized to a one-step list.
    def tasks
      (@raw['tasks'] || {}).transform_values { |steps| normalize_steps(steps) }
    end

    def task_names
      tasks.keys
    end

    # Ordered list of task names to run after the stack is up. Each referenced
    # task can be skipped individually via --skip-<task-name>.
    def post_create
      Array(@raw['post_create'])
    end

    private

    def normalize_steps(steps)
      list = Array(steps)
      return [] if list.empty?

      list.first.is_a?(Array) ? list : [list]
    end
  end
end
