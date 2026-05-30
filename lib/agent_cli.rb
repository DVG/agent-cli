# frozen_string_literal: true

module AgentCli
  # Absolute path to the gem root (one level above lib/).
  ROOT = File.expand_path('..', __dir__)

  # Seed config copied into the user's config dir by `agent install`.
  SEED_CONFIG_PATH = File.join(ROOT, 'templates', 'config.yaml')

  # Reference templates (not auto-installed — compose overrides are stack-specific).
  # Referenced by the README and the test suite.
  EXAMPLES_DIR = File.join(ROOT, 'examples')
end

require 'agent_cli/version'
require 'agent_cli/config'
require 'agent_cli/project'
require 'agent_cli/template_renderer'
require 'agent_cli/runner'
require 'agent_cli/installer'
require 'agent_cli/cli'
