# frozen_string_literal: true

require_relative 'test_helper'

class ConfigTest < Minitest::Test
  def with_config(yaml)
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, 'config.yaml'), yaml)
      prev = ENV['AGENT_CLI_CONFIG_DIR']
      ENV['AGENT_CLI_CONFIG_DIR'] = dir
      begin
        yield AgentCli::Config.load, dir
      ensure
        ENV['AGENT_CLI_CONFIG_DIR'] = prev
      end
    end
  end

  BASIC = <<~YAML
    worktree_root: ~/code/worktrees
    projects:
      rails-app:
        repo_path: ~/code/rails-app
        variables:
          rails_port: { type: numeric }
          sidecar_port: { type: numeric }
      node-client:
        repo_path: ~/code/node-client
        variables:
          client_port: { type: numeric }
          sidecar_port: { type: numeric }
  YAML

  def test_worktree_root_expanded
    with_config(BASIC) do |config, _|
      assert_equal File.expand_path('~/code/worktrees'), config.worktree_root
    end
  end

  def test_project_names_and_lookup
    with_config(BASIC) do |config, _|
      assert_equal %w[rails-app node-client], config.project_names
      assert_equal 'rails-app', config.project('rails-app').name
      assert_nil config.project('nope')
    end
  end

  def test_variable_options_union
    with_config(BASIC) do |config, _|
      opts = config.variable_options
      assert_equal 3, opts.size
      assert_equal %w[rails_port sidecar_port client_port], opts.keys
      assert_equal :numeric, opts['rails_port']
    end
  end

  TASKS = <<~YAML
    worktree_root: ~/code/worktrees
    projects:
      a:
        repo_path: ~/code/a
        tasks:
          setup_db: [[run, x]]
          seed: [[run, y]]
        post_create: [setup_db, seed]
      b:
        repo_path: ~/code/b
        tasks:
          seed: [[run, z]]
          build_assets: [[run, w]]
  YAML

  def test_task_names_union
    with_config(TASKS) do |config, _|
      assert_equal %w[setup_db seed build_assets], config.task_names
    end
  end

  def test_resolve_explicit_project
    with_config(BASIC) do |config, _|
      project, reason = config.resolve_project('node-client')
      assert_equal 'node-client', project.name
      assert_equal :explicit, reason
    end
  end

  def test_resolve_unknown_project
    with_config(BASIC) do |config, _|
      project, reason = config.resolve_project('ghost')
      assert_nil project
      assert_equal :unknown_project, reason
    end
  end

  def test_resolve_unresolved_outside_repo
    with_config(BASIC) do |config, _|
      Dir.mktmpdir do |empty|
        project, reason = config.resolve_project(nil, cwd: empty)
        assert_nil project
        assert_equal :unresolved, reason
      end
    end
  end

  def test_resolve_via_agent_json
    with_config(BASIC) do |config, _|
      Dir.mktmpdir do |wt|
        File.write(File.join(wt, '.agent.json'), JSON.generate('name' => 'demo', 'project' => 'rails-app'))
        project, reason = config.resolve_project(nil, cwd: wt)
        assert_equal 'rails-app', project.name
        assert_equal :agent_json, reason
      end
    end
  end

  def test_resolve_via_cwd_repo_match
    Dir.mktmpdir do |repo_raw|
      repo = File.realpath(repo_raw)
      system('git', 'init', '-q', repo, out: File::NULL, err: File::NULL)
      yaml = <<~YAML
        worktree_root: ~/code/worktrees
        projects:
          myrepo:
            repo_path: #{repo}
            variables: {}
      YAML
      with_config(yaml) do |config, _|
        project, reason = config.resolve_project(nil, cwd: repo)
        refute_nil project, 'expected cwd repo to resolve'
        assert_equal 'myrepo', project.name
        assert_equal :cwd_repo, reason
      end
    end
  end
end
