# frozen_string_literal: true

# Transforms CSS with [Lightning CSS](https://lightningcss.dev) through the
# `lightningcss` gem's native (Rust) bindings, for a set of browser targets:
# modern syntax (nesting, lab() colors, ...) is lowered and vendor prefixes
# are added for the targets.
#
# It's registered as an instance, as an exporter so it runs once on the
# complete CSS:
#
#     register_exporter 'text/css', Condenser::LightningCSSExporter.new(targets: { safari: 15.4, chrome: 100 })
#
# The default 'text/css' minifier, Condenser::LightningCSSMinifier, also
# takes targets, to lower syntax and minify in one pass.
#
# `new` takes `targets:` and other `LightningCSS.transform` options, e.g.
# `minify` (default false), `error_recovery` or `scope`. `filename` and
# `css_modules` raise an ArgumentError.
class Condenser::LightningCSSExporter < Condenser::Processor

  # The oldest lightningcss gem that applies targets without minifying,
  # accepts minor versions, gives errors a location, raises on unknown
  # browsers and makes source maps.
  MINIMUM_VERSION = '1.33.0.3'

  # The `LightningCSS.transform` options condenser sets, to why.
  RESERVED_OPTIONS = {
    filename: "condenser sets it to the asset's",
    css_modules: "the class names an exported stylesheet uses can't be renamed",
    source_map: "condenser sets it from the environment's sourcemap setting",
    input_source_map: "condenser sets it to the input's map",
    project_root: "the map's sources are the assets' logical paths"
  }.freeze

  # The options the given options are merged into, and the ones merged over
  # them.
  DEFAULT_OPTIONS = { minify: false }.freeze
  FORCED_OPTIONS = {}.freeze

  # The gem is loaded when the processor is set up, so it's only needed once
  # CSS is exported or minified.
  def setup(environment)
    require_lightningcss!
  end

  # targets - Hash of browser to version, the oldest browsers to transform the
  #           CSS for, e.g. `{ safari: 15.4, chrome: 100 }`. A version is a
  #           major version (Integer), or a Float or String with the minor and
  #           patch versions (`15.4`, `"15.4.1"`). The browsers are android,
  #           chrome, edge, firefox, ie, ios_saf, opera, safari and samsung.
  #           Default nil, which keeps the CSS as written. They're sorted so
  #           their order doesn't change the pipeline digest.
  # options - Options passed to `LightningCSS.transform`. Raises an
  #           ArgumentError for a key in RESERVED_OPTIONS.
  def initialize(targets: nil, **options)
    options = self.class::DEFAULT_OPTIONS.merge(options)
    options.each_key do |key|
      next unless (instead = self.class::RESERVED_OPTIONS[key.to_sym])
      raise ArgumentError, "#{self.class.name.split("::").last} options can't include #{key.inspect}, #{instead}"
    end
    options[:targets] = targets.transform_keys(&:to_s).sort.to_h if targets

    @transform_options = options.merge(self.class::FORCED_OPTIONS).freeze
  end

  # The targets, Lightning CSS options and version, which are part of the
  # export pipeline digest. Raises a LoadError if the gem isn't installed or
  # is too old.
  def options
    @options ||= @transform_options.merge(lightningcss: version).freeze
  end

  # Transforms the input's source, logging warnings with their location and
  # raising a Condenser::SyntaxError for invalid CSS. If the input has a map
  # (a String) the output's map is chained through it, and if it's true (the
  # stylesheet as written) the output is mapped to the input; otherwise
  # there's no map.
  def call(environment, input)
    options = @transform_options
    if input[:sourcemap]
      options = options.merge(source_map: true)
      options[:input_source_map] = input[:sourcemap] if input[:sourcemap].is_a?(String)
    end

    result = ::LightningCSS.transform(input[:source], filename: input[:filename], **options)

    result.warnings.each do |warning|
      environment.logger.warn(located_message(warning.message, warning.location, input[:filename]))
    end

    input[:source] = result.code
    input[:sourcemap] = result.map && Condenser::Sourcemap.without_unused_sources(result.map)
  rescue ::LightningCSS::ParseError => e
    raise syntax_error(e, input[:filename])
  end

  private

  # Loads the lightningcss gem, raising a LoadError naming the class if it's
  # missing or too old.
  def require_lightningcss!
    begin
      require 'lightningcss' unless defined?(::LightningCSS::Backend)
    rescue LoadError
      raise LoadError, "#{name} requires the lightningcss gem, add `gem 'lightningcss', '>= #{MINIMUM_VERSION}'` to your Gemfile"
    end

    if Gem::Version.new(::LightningCSS::VERSION) < Gem::Version.new(MINIMUM_VERSION)
      raise LoadError, "#{name} requires lightningcss #{MINIMUM_VERSION} or later, #{::LightningCSS::VERSION} is installed"
    end
  end

  # The lightningcss gem's version, which is the version of Lightning CSS it
  # bundles. Raises a LoadError if it isn't installed or is too old.
  def version
    require_lightningcss!
    ::LightningCSS::VERSION
  end

  # Returns "file:line:column: message", or the message prefixed with
  # +filename+ if there's no location. Location columns count from 0, the
  # message shows them from 1 as Lightning CSS's own messages do.
  def located_message(message, location, filename)
    if location
      "#{location.filename || filename}:#{location.line}:#{location.column + 1}: #{message}"
    else
      "#{filename}: #{message}"
    end
  end

  def syntax_error(error, filename)
    location = error.location
    # The gem's message ends with " at <location>"
    message = location ? error.message.delete_suffix(" at #{location}") : error.message

    syntax_error = Condenser::SyntaxError.new(located_message(message, location, filename))
    syntax_error.set_backtrace(["/assets/#{filename}:#{location&.line || 1}"] + caller)
    syntax_error.instance_variable_set(:@path, "/assets/#{filename}")
    syntax_error
  end

end
