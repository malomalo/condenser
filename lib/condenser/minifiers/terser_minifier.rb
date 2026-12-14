# frozen_string_literal: true

class Condenser::TerserMinifier < Condenser::NodeProcessor

  # The Terser options, which are part of the export pipeline digest.
  attr_reader :options

  def initialize(dir, options = {})
    super(dir)
    npm_install('terser')
    
    @options = options.merge({
      keep_classnames: true,
      keep_fnames: true
    }).freeze
  end

  def call(environment, input)
    opts = {
      # 'moduleRoot' => nil,
      # 'filename' => input[:filename],
      # 'moduleId' => input[:filename].sub(/(\..+)+/, ''),
      # 'filenameRelative' => input[:filename],#split_subpath(input[:load_path], input[:filename]),
      # 'sourceFileName' => input[:filename],
      # 'sourceMapTarget' => input[:filename]
      # # 'inputSourceMap'
    }.merge(@options)
    # Maps the minified code back through the exporter's map, or, if the
    # input is true (the script as written), to the input. Without a url
    # Terser adds no sourceMappingURL comment; Asset#export does. Since
    # Terser 5.51.3 the input map's sourcesContent is only kept with
    # includeSources.
    if input[:sourcemap].is_a?(String)
      opts[:sourceMap] = { content: input[:sourcemap], includeSources: true }
    elsif input[:sourcemap]
      opts[:sourceMap] = { includeSources: true }
    end

    result = exec_runtime(<<-JS, logger: environment.logger)
      const Terser = require("#{npm_module_path('terser')}");
      const source = #{JSON.generate(input[:filename] => input[:source])}
      const options = #{JSON.generate(opts)};


      Terser.minify(source, options).then((result) => {
        console.log(JSON.stringify({ code: result.code, map: result.map, warnings: result.warnings }));
      }, (error) => {
        console.log(JSON.stringify({'error': error.name + ": " + error.message}));
        process.exit(1);
      });
    JS

    exec_runtime_error(result['error']) if result['error']
    
    result['warnings']&.each { |w| environment.logger.warn(w) }
    
    input[:source] = result['code']
    input[:sourcemap] = result['map']
  end

end