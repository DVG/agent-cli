# frozen_string_literal: true

require_relative 'test_helper'

class ProjectTest < Minitest::Test
  GLOBAL = '/home/u/code/worktrees'

  def project(raw)
    AgentCli::Project.new('rails-app', raw, GLOBAL)
  end

  def test_relative_worktree_root_joined_onto_global
    p = project('repo_path' => '~/code/rails-app', 'worktree_root' => 'rails-app-agents')
    assert_equal File.join(GLOBAL, 'rails-app-agents'), p.worktree_base_dir
    assert_equal File.join(GLOBAL, 'rails-app-agents', 'demo'), p.agent_path('demo')
  end

  def test_absolute_worktree_root_used_as_is
    p = project('repo_path' => '/x', 'worktree_root' => '/var/agents')
    assert_equal '/var/agents', p.worktree_base_dir
  end

  def test_tilde_worktree_root_expanded
    p = project('repo_path' => '/x', 'worktree_root' => '~/agents')
    assert_equal File.expand_path('~/agents'), p.worktree_base_dir
  end

  def test_default_worktree_root_is_name_dash_agents
    p = project('repo_path' => '/x')
    assert_equal File.join(GLOBAL, 'rails-app-agents'), p.worktree_base_dir
  end

  def test_image_name_underscores_hyphens
    p = project('repo_path' => '/x', 'image_prefix' => 'rails_app_agent_')
    assert_equal 'rails_app_agent_feat_x_1', p.image('feat-x-1')
  end

  def test_default_image_prefix_from_name
    p = AgentCli::Project.new('node-client', { 'repo_path' => '/x' }, GLOBAL)
    assert_equal 'node_client_agent_demo', p.image('demo')
  end

  def test_repo_path_expanded
    p = project('repo_path' => '~/code/rails-app')
    assert_equal File.expand_path('~/code/rails-app'), p.repo_path
  end

  def test_defaults
    p = project('repo_path' => '/x')
    assert_equal 'agent/', p.branch_prefix
    assert_equal 'main', p.base
    assert_equal 'app', p.service
    assert_equal [], p.env_files
    assert_nil p.compose_env_file
    assert_nil p.wait_for
    assert_equal [], p.post_create
    assert_equal({}, p.tasks)
    assert_equal [], p.task_names
  end

  def test_tasks_normalized_to_step_lists
    p = project('repo_path' => '/x',
                'tasks' => {
                  'multi' => [%w[run a], %w[run b]],
                  'single' => %w[run c]
                },
                'post_create' => %w[multi single])
    assert_equal %w[multi single], p.task_names
    assert_equal [%w[run a], %w[run b]], p.tasks['multi']
    assert_equal [%w[run c]], p.tasks['single'], 'a flat command is wrapped into a one-step list'
    assert_equal %w[multi single], p.post_create
  end

  def test_variable_helpers
    p = project('repo_path' => '/x', 'variables' => { 'rails_port' => { 'type' => 'numeric' }, 'sidecar_port' => {} })
    assert_equal %w[rails_port sidecar_port], p.variable_names
    assert_equal 'rails_port', p.primary_variable
  end
end
