# frozen_string_literal: true

require 'erb'

module AgentCli
  # Renders a Thor-style .tt (ERB) template against a hash of variables.
  # Templates may freely reference `name`, `image`, `project`, `repo_path`, and
  # every variable declared for the project; unknown references resolve to nil
  # so user-authored templates stay forgiving.
  module TemplateRenderer
    module_function

    def render(template_path, vars)
      content = File.read(template_path)
      erb = ERB.new(content, trim_mode: '-')
      erb.result(Context.new(vars).get_binding)
    end

    def render_string(content, vars)
      ERB.new(content, trim_mode: '-').result(Context.new(vars).get_binding)
    end

    # Binding object exposing each var as a bare method (e.g. `<%= rails_port %>`).
    class Context
      def initialize(vars)
        @vars = {}
        (vars || {}).each { |k, v| @vars[k.to_sym] = v }
      end

      def get_binding
        binding
      end

      def method_missing(name, *_args)
        @vars[name]
      end

      def respond_to_missing?(_name, _include_private = false)
        true
      end
    end
  end
end
