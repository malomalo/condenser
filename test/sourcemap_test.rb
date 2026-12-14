require 'test_helper'
require 'rack/builder'
require 'rack/test'
require 'rack/lint'

class SourcemapTest < ActiveSupport::TestCase
  include Rack::Test::Methods
  include SourcemapHelpers

  # Rewrites the bundle without updating the map, so it clears it.
  class RewritingMinifier < Condenser::Processor
    def call(environment, input)
      input[:source] = "/* minified */\n" + input[:source]
      input[:sourcemap] = nil
    end
  end

  # Leaves the bundle and its map as they are.
  class NoopMinifier < Condenser::Processor
    def call(environment, input)
    end
  end

  def setup
    super
    @dir = Dir.mktmpdir
    @packages = []
    file 'main.js', <<~JS
      import { cube } from './lib/math.js';

      // A comment, so the source lines differ from the bundle's.
      console.log( cube( 5 ) );
    JS
    file 'lib/math.js', <<~JS
      export function square ( x ) {
        return x * x;
      }

      export function cube ( number ) {
        return number * number * number;
      }
    JS
  end

  def teardown
    @packages.each { |package| FileUtils.rm_rf(package) }
    FileUtils.remove_entry(@dir, true)
    super
  end

  # sourcemap is set only through Condenser.new, so passing it replaces @env.
  def rolldown(sourcemap: nil, **options)
    @env = environment(sourcemap: sourcemap) unless sourcemap.nil?
    @env.unregister_minifier('application/javascript')
    @env.unregister_exporter('application/javascript')
    @env.register_exporter('application/javascript', Condenser::RolldownProcessor.new(@env.npm_path, **options))
  end

  def environment(sourcemap:)
    env = Condenser.new(@path, logger: @env.logger, npm_path: @npm_dir, base: @path, listen: false, sourcemap: sourcemap)
    env.unregister_writer(Condenser::ZlibWriter)
    env.unregister_writer(Condenser::BrotliWriter)
    env
  end

  def app
    server = Condenser::Server.new(@env)
    Rack::Lint.new(Rack::Builder.new { map("/assets") { run server } })
  end

  test 'sourcemap is false by default' do
    assert_equal false, @env.sourcemap
    assert_equal false, Condenser.new(@path, listen: false, pipeline: false).sourcemap
  end

  test 'sourcemap must be false, true, :linked or :headers' do
    error = assert_raises(ArgumentError) { Condenser.new(@path, listen: false, sourcemap: :hidden) }
    assert_equal 'sourcemap must be false, true, :linked or :headers, got :hidden', error.message

    error = assert_raises(ArgumentError) { Condenser.new(@path, listen: false, sourcemap: nil) }
    assert_equal 'sourcemap must be false, true, :linked or :headers, got nil', error.message

    [true, :linked, :headers, false].each do |value|
      assert_equal value, Condenser.new(@path, listen: false, pipeline: false, sourcemap: value).sourcemap
    end
  end

  test 'RolldownProcessor has no sourcemap option' do
    error = assert_raises(ArgumentError) { Condenser::RolldownProcessor.new(@env.npm_path, sourcemap: :linked) }
    assert_equal 'unknown keyword: :sourcemap', error.message
  end

  test 'sourcemap is in the export pipeline digest' do
    digests = [false, true, :linked, :headers].map do |value|
      rolldown(sourcemap: value)
      @env.export_pipeline_digest('application/javascript')
    end
    assert_equal 4, digests.uniq.size
  end

  test 'the etag and output change between values' do
    exports = [false, true, :linked, :headers].to_h do |value|
      env = Condenser.new(@path, logger: @env.logger, npm_path: @npm_dir, base: @path, listen: false, sourcemap: value)
      [value, env.find('main.js').export]
    end

    assert_equal @env.find('main.js').export.etag, exports[false].etag
    assert_equal 4, exports.values.map(&:etag).uniq.size
    assert_includes exports[:linked].source, 'sourceMappingURL'
    assert_not_includes exports[:headers].source, 'sourceMappingURL'
    assert_equal exports[:headers].source, exports[false].source
  end

  test 'sourcemap: false exports no map and no comment' do
    rolldown
    export = assert_exported_file 'main.js', 'application/javascript', <<~JS
      // lib/math.js
      function cube(number) {
      	return number * number * number;
      }
      // main.js
      console.log(cube(5));
    JS
    assert_nil export.sourcemap
    assert_nil export.sourcemap_path
    assert_nil export.to_json.fetch(:sourcemap)
  end

  test 'sourcemap: true exports a map and links it from the bundle' do
    rolldown(sourcemap: true)
    export = @env.find('main.js').export
    map = JSON.parse(export.sourcemap)

    assert_equal 3, map['version']
    assert_equal ['lib/math.js', 'main.js'], map['sources']
    assert_equal File.read(File.join(@path, 'lib/math.js')), map['sourcesContent'][0]
    assert_equal File.read(File.join(@path, 'main.js')), map['sourcesContent'][1]

    assert_equal "#{export.path}.map", export.sourcemap_path
    assert export.source.end_with?("console.log(cube(5));\n//# sourceMappingURL=#{File.basename(export.path)}.map\n")
    assert_equal @env.digestor.digest(export.source), export.digest
  end

  test 'sourcemap: :linked exports a map with the comment' do
    rolldown(sourcemap: :linked)
    export = @env.find('main.js').export

    assert_equal ['lib/math.js', 'main.js'], JSON.parse(export.sourcemap)['sources']
    assert export.source.end_with?("console.log(cube(5));\n//# sourceMappingURL=#{File.basename(export.path)}.map\n")
  end

  test 'sourcemap: :headers exports a map without the comment' do
    rolldown(sourcemap: :headers)
    export = @env.find('main.js').export

    assert_equal ['lib/math.js', 'main.js'], JSON.parse(export.sourcemap)['sources']
    assert_equal "#{export.path}.map", export.sourcemap_path
    assert_not_includes export.source, 'sourceMappingURL'
  end

  test 'Condenser.new(sourcemap:) sets it' do
    env = Condenser.new(@path, logger: @env.logger, npm_path: @npm_dir, base: @path, listen: false, sourcemap: :linked)
    export = env.find('main.js').export

    assert_equal :linked, env.sourcemap
    assert_equal ['lib/math.js', 'main.js'], JSON.parse(export.sourcemap)['sources']
    assert export.source.end_with?("\n//# sourceMappingURL=#{File.basename(export.path)}.map\n")
  end

  test 'the mappings point back to the sources' do
    rolldown(sourcemap: true)
    export = @env.find('main.js').export
    map = JSON.parse(export.sourcemap)

    assert_equal ['lib/math.js', 5, 2], original_position(export.source, map, 'return number')
    assert_equal ['main.js', 3, 0], original_position(export.source, map, 'console.log')
    assert_equal ['main.js', 3, 13], original_position(export.source, map, 'cube(5)')
  end

  test 'the mappings point back to the sources with minify: true' do
    rolldown(minify: true, sourcemap: true)
    export = @env.find('main.js').export
    map = JSON.parse(export.sourcemap)

    assert export.source.start_with?("function e(e){return e*e*e}console.log(e(5));\n//# sourceMappingURL=")
    assert_equal ['lib/math.js', 5, 2], original_position(export.source, map, 'return')
    assert_equal ['main.js', 3, 0], original_position(export.source, map, 'console.log')
    assert_includes map['names'], 'cube'
  end

  test 'npm sources are relative to the npm path' do
    package = File.join(@npm_dir, 'node_modules', 'condenser-rolldown-sourcemap-test')
    @packages << package
    FileUtils.mkdir_p(package)
    File.write(File.join(package, 'package.json'), JSON.generate(name: 'condenser-rolldown-sourcemap-test', module: './index.js'))
    File.write(File.join(package, 'index.js'), "export default function hello() { return 'hello'; }\n")
    file 'npm.js', <<~JS
      import hello from 'condenser-rolldown-sourcemap-test';
      console.log( hello() );
    JS

    rolldown(sourcemap: :headers)
    map = JSON.parse(@env.find('npm.js').export.sourcemap)
    assert_equal ['node_modules/condenser-rolldown-sourcemap-test/index.js', 'npm.js'], map['sources']
  end

  test 'a minifier that clears the map exports none' do
    rolldown(sourcemap: true)
    @env.register_minifier('application/javascript', RewritingMinifier.new)
    export = @env.find('main.js').export

    assert export.source.start_with?("/* minified */\n")
    assert_nil export.sourcemap
    assert_not_includes export.source, 'sourceMappingURL'
  end

  test 'a minifier that leaves the map keeps it' do
    rolldown(sourcemap: true)
    @env.register_minifier('application/javascript', NoopMinifier.new)
    export = @env.find('main.js').export

    assert_equal ['lib/math.js', 'main.js'], JSON.parse(export.sourcemap)['sources']
    assert export.source.end_with?("\n//# sourceMappingURL=#{File.basename(export.path)}.map\n")
  end

  test 'TerserMinifier maps the minified bundle back to the sources' do
    rolldown(sourcemap: true)
    @env.register_minifier('application/javascript', Condenser::TerserMinifier.new(@npm_dir))
    export = @env.find('main.js').export
    map = JSON.parse(export.sourcemap)

    assert_equal "function cube(c){return c*c*c}console.log(cube(5));\n//# sourceMappingURL=#{File.basename(export.path)}.map\n", export.source
    assert_equal 1, export.source.scan('sourceMappingURL').size
    assert_equal ['lib/math.js', 'main.js'], map['sources']
    assert_equal File.read(File.join(@path, 'lib/math.js')), map['sourcesContent'][0]
    assert_equal File.read(File.join(@path, 'main.js')), map['sourcesContent'][1]
    assert_equal ['lib/math.js', 5, 2], original_position(export.source, map, 'return')
    assert_equal ['main.js', 3, 0], original_position(export.source, map, 'console.log')
  end

  test 'TerserMinifier with sourcemap: :headers exports the map without the comment' do
    rolldown(sourcemap: :headers)
    @env.register_minifier('application/javascript', Condenser::TerserMinifier.new(@npm_dir))
    export = @env.find('main.js').export
    map = JSON.parse(export.sourcemap)

    assert_equal 'function cube(c){return c*c*c}console.log(cube(5));', export.source
    assert_equal ['lib/math.js', 'main.js'], map['sources']
    assert_equal ['lib/math.js', 5, 2], original_position(export.source, map, 'return')
  end

  test 'TerserMinifier maps an unbundled script to itself' do
    @env = environment(sourcemap: true)
    @env.unregister_exporter('application/javascript')
    @env.register_minifier('application/javascript', Condenser::TerserMinifier.new(@npm_dir))
    file 'plain.js', "function square ( x ) {\n  return x * x;\n}\nconsole.log( square( 5 ) );\n"
    export = @env.find('plain.js').export
    map = JSON.parse(export.sourcemap)

    assert_equal ['plain.js'], map['sources']
    assert_equal [File.read(File.join(@path, 'plain.js'))], map['sourcesContent']
    assert_equal ['plain.js', 1, 2], original_position(export.source, map, 'return')
  end

  test 'RolldownProcessor makes no map of an entry a transformer rewrote without one' do
    rolldown(sourcemap: true)
    file 'icon.svg', %(<svg xmlns="http://www.w3.org/2000/svg"><circle r="1"/></svg>\n)
    export = @env.find('icon.js').export

    assert_includes export.source, 'circle'
    assert_nil @env.find('icon.js').sourcemap
    assert_nil export.sourcemap
    assert_not_includes export.source, 'sourceMappingURL'
  end

  test 'an asset nothing maps has no map with the sourcemap setting on' do
    rolldown(sourcemap: true)
    file 'page.html', "<p>hi</p>\n"
    asset = @env.find('page.html')

    assert_nil asset.sourcemap
    assert_nil asset.export.sourcemap
    assert_equal "<p>hi</p>\n", asset.export.source
  end

  test 'TerserMinifier without sourcemap exports no map' do
    rolldown
    @env.register_minifier('application/javascript', Condenser::TerserMinifier.new(@npm_dir))
    export = @env.find('main.js').export

    assert_equal 'function cube(c){return c*c*c}console.log(cube(5));', export.source
    assert_nil export.sourcemap
  end

  test 'precompiling writes the map next to the bundle and lists it in the manifest' do
    rolldown(sourcemap: :headers)
    @env.register_writer(Condenser::ZlibWriter.new)
    manifest = Condenser::Manifest.new(@env, dir: @dir)
    manifest.compile('main.js')
    export = @env.find('main.js').export

    assert_equal export.sourcemap, File.read(File.join(@dir, "#{export.path}.map"))
    assert_not_includes File.read(File.join(@dir, export.path)), 'sourceMappingURL'
    assert File.exist?(File.join(@dir, "#{export.path}.gz"))
    assert_equal export.sourcemap, Zlib::GzipReader.open(File.join(@dir, "#{export.path}.map.gz"), &:read)

    data = JSON.parse(File.read(manifest.filename))
    assert_equal export.path, data['main.js']['path']
    assert_equal "#{export.path}.map", data['main.js']['sourcemap']

    outputs = export.write(File.join(@dir, 'again'))
    assert_includes outputs, "#{export.path}.map"
    assert_includes outputs, "#{export.path}.map.gz"
  end

  test 'precompiling without a map lists none' do
    rolldown
    manifest = Condenser::Manifest.new(@env, dir: @dir)
    manifest.compile('main.js')

    assert_nil JSON.parse(File.read(manifest.filename))['main.js'].fetch('sourcemap')
    assert_empty Dir.glob(File.join(@dir, '*.map'))
  end

  test 'the server serves the map and links it with a SourceMap header' do
    rolldown(sourcemap: true)
    export = @env.find('main.js').export

    get "/assets/#{export.path}"
    assert_equal 200, last_response.status
    assert_equal "/assets/#{export.path}.map", last_response.headers['SourceMap']

    get "/assets/#{export.path}.map"
    assert_equal 200, last_response.status
    assert_equal 'application/json', last_response.headers['Content-Type']
    assert_includes last_response.headers['Cache-Control'], 'immutable'
    assert_equal %("#{export.etag}"), last_response.headers['ETag']
    assert_nil last_response.headers['SourceMap']
    assert_equal export.sourcemap, last_response.body

    get "/assets/main.js.map"
    assert_equal 200, last_response.status
    assert_equal export.sourcemap, last_response.body

    head "/assets/#{export.path}.map"
    assert_equal 200, last_response.status
    assert_equal export.sourcemap.bytesize.to_s, last_response.headers['Content-Length']
    assert_empty last_response.body

    get "/assets/main.js.map", {}, 'HTTP_IF_NONE_MATCH' => %("#{export.etag}")
    assert_equal 304, last_response.status

    get "/assets/main-#{'0' * 64}.js.map"
    assert_equal 404, last_response.status
  end

  test 'the server sends the SourceMap header for :headers' do
    rolldown(sourcemap: :headers)
    export = @env.find('main.js').export

    get "/assets/#{export.path}"
    assert_equal 200, last_response.status
    assert_equal "/assets/#{export.path}.map", last_response.headers['SourceMap']
    assert_not_includes last_response.body, 'sourceMappingURL'
  end

  test 'the server sends no SourceMap header for :linked' do
    rolldown(sourcemap: :linked)
    export = @env.find('main.js').export

    get "/assets/#{export.path}"
    assert_equal 200, last_response.status
    assert_nil last_response.headers['SourceMap']
    assert_includes last_response.body, 'sourceMappingURL'

    get "/assets/#{export.path}.map"
    assert_equal 200, last_response.status
    assert_equal export.sourcemap, last_response.body
  end

  test 'a .js.map or .css.map file is a source map' do
    file 'vendor.js.map', '{"version":3,"sources":["vendor.js"],"mappings":""}'
    file 'theme.css.map', '{"version":3,"sources":["theme.css"],"mappings":""}'

    assert_equal [nil, 'vendor', ['.js.map'], ['application/sourcemap']], @env.decompose_path('vendor.js.map')
    assert_equal ['application/sourcemap'], @env.find('vendor.js.map').content_types
    assert_equal ['application/sourcemap'], @env.find('theme.css.map').content_types
    assert_equal ['application/sourcemap'], @env.find('vendor').content_types
    assert_nil @env.find('vendor.js')
  end

  test 'the etag goes before the whole extension of a .js.map or .css.map file' do
    file 'vendor.js.map', '{"version":3,"sources":["vendor.js"],"mappings":""}'
    file 'theme.css.map', '{"version":3,"sources":["theme.css"],"mappings":""}'

    vendor = @env.find_export('vendor.js.map')
    assert_equal "vendor-#{vendor.etag}.js.map", vendor.path
    assert_equal "vendor-#{vendor.etag}.js.map", @env.find('vendor.js.map').path
    theme = @env.find_export('theme.css.map')
    assert_equal "theme-#{theme.etag}.css.map", theme.path

    manifest = Condenser::Manifest.new(@env, dir: @dir)
    manifest.compile('vendor.js.map')
    assert File.exist?(File.join(@dir, "vendor-#{vendor.etag}.js.map"))
    assert_equal "vendor-#{vendor.etag}.js.map", JSON.parse(File.read(manifest.filename))['vendor.js.map']['path']
  end

  test 'path_with_etag puts the etag before the last registered extension' do
    assert_equal 'vendor-ab12.js.map',    @env.path_with_etag('vendor.js.map', 'ab12')
    assert_equal 'lib/theme-ab12.css.map', @env.path_with_etag('lib/theme.css.map', 'ab12')
    assert_equal 'tiles-ab12.map',        @env.path_with_etag('tiles.map', 'ab12')
    assert_equal 'jquery.min-ab12.js',    @env.path_with_etag('jquery.min.js', 'ab12')
    assert_equal 'app.js-ab12.erb',       @env.path_with_etag('app.js.erb', 'ab12')
    assert_equal 'data.v2-ab12.unknown',  @env.path_with_etag('data.v2.unknown', 'ab12')
    assert_equal 'v1.2/LICENSE',          @env.path_with_etag('v1.2/LICENSE', 'ab12')
  end

  test 'the server serves a .js.map or .css.map file' do
    rolldown
    file 'vendor.js.map', '{"version":3,"sources":["vendor.js"],"mappings":""}'
    file 'theme.css.map', '{"version":3,"sources":["theme.css"],"mappings":""}'

    %w[vendor.js.map theme.css.map].each do |name|
      export = @env.find_export(name)

      get "/assets/#{name}"
      assert_equal 200, last_response.status
      assert_equal export.source, last_response.body

      get "/assets/#{export.path}"
      assert_equal 200, last_response.status
      assert_equal export.source, last_response.body
    end
  end

  test 'the server serves a main.js.map file and the map of main.js by their etags' do
    rolldown(sourcemap: true)
    file 'main.js.map', '{"version":3,"sources":["other.js"],"mappings":""}'
    export = @env.find('main.js').export
    map_file = @env.find_export('main.js.map')
    assert_not_equal export.etag, map_file.etag

    get "/assets/#{export.path}.map"
    assert_equal 200, last_response.status
    assert_equal export.sourcemap, last_response.body

    get "/assets/#{map_file.path}"
    assert_equal 200, last_response.status
    assert_equal map_file.source, last_response.body

    # Without a fingerprint the file is served
    get "/assets/main.js.map"
    assert_equal 200, last_response.status
    assert_equal map_file.source, last_response.body

    get "/assets/main-#{'0' * 64}.js.map"
    assert_equal 404, last_response.status
  end

  test 'the server only serves a map at the URL plus .map' do
    rolldown(sourcemap: true)
    file 'jquery.min.js', "console.log('jquery');\n"
    main = @env.find('main.js').export
    jquery = @env.find('jquery.min.js').export
    assert main.sourcemap
    assert jquery.sourcemap

    get "/assets/jquery.min.js.map"
    assert_equal 200, last_response.status
    assert_equal jquery.sourcemap, last_response.body

    # "main" and "jquery.min" resolve to main.js and jquery.min.js, but have
    # no registered extension, so these aren't their maps
    get "/assets/main.map"
    assert_equal 404, last_response.status

    get "/assets/jquery.min.map"
    assert_equal 404, last_response.status

    get "/assets/#{main.path.delete_suffix('.js')}.map"
    assert_equal 404, last_response.status
  end

  # Makes a map for any asset, as an exporter for another type could.
  class MappingExporter < Condenser::Processor
    def call(environment, input)
      input[:sourcemap] = JSON.generate(version: 3, sources: [input[:filename]], mappings: '')
    end
  end

  test 'the server serves the map of an export of any type' do
    @env = environment(sourcemap: :headers)
    @env.register_exporter('image/svg+xml', MappingExporter.new)
    file 'icon.svg', '<svg xmlns="http://www.w3.org/2000/svg"></svg>'
    export = @env.find('icon.svg').export

    get "/assets/#{export.path}.map"
    assert_equal 200, last_response.status
    assert_equal export.sourcemap, last_response.body

    get "/assets/icon.svg.map"
    assert_equal 200, last_response.status
  end

  test 'the server 404s a map that is not exported' do
    rolldown
    export = @env.find('main.js').export

    get "/assets/#{export.path}"
    assert_nil last_response.headers['SourceMap']

    get "/assets/#{export.path}.map"
    assert_equal 404, last_response.status
  end
end
