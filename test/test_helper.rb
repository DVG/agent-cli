# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'

LIB = File.expand_path('../lib', __dir__)
$LOAD_PATH.unshift(LIB) unless $LOAD_PATH.include?(LIB)

# Load the pure-Ruby pieces directly (no thor/colorize needed for these units).
require 'agent_cli/version'
require 'agent_cli/config'
require 'agent_cli/project'
require 'agent_cli/template_renderer'

module AgentCli
  ROOT ||= File.expand_path('..', __dir__)
  SEED_CONFIG_PATH ||= File.join(ROOT, 'templates', 'config.yaml')
  EXAMPLES_DIR ||= File.join(ROOT, 'examples')
end
