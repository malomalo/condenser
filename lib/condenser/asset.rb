# frozen_string_literal: true

require 'json'
require 'set'
require 'digest/md5'
require 'digest/sha1'
require 'digest/sha2'
require 'condenser/export'

class Condenser
  class Asset
    
    include EncodingUtils
    
    attr_reader :environment, :filename, :content_types, :source_file, :source_path
    attr_reader :content_types_digest
    attr_writer :source, :sourcemap

    attr_accessor :imports, :processed
    
    def initialize(env, attributes={})
      @environment    = env
      
      @filename       = attributes[:filename]
      @content_types  = Array(attributes[:content_types] || attributes[:content_type])
      @content_types_digest = Digest::SHA1.base64digest(@content_types.join(':'))

      @source_file    = attributes[:source_file]
      @source_path    = attributes[:source_path]
      
      @linked_assets        = Set.new
      @process_dependencies = Set.new
      @export_dependencies  = Set.new
      @file_dependencies    = Set.new
      @directory_dependencies = Set.new
      @env_dependencies     = []
      @default_export       = nil
      @exports              = nil
      @processed            = false
      @pcv                  = nil
      @export               = nil
      @ecv                  = nil
    end
    
    def path
      @environment.path_with_etag(filename, etag)
    end
    
    def content_type
      @content_types.last
    end
    
    def basepath
      dirname, basename, extensions, mime_types = @environment.decompose_path(filename)
      [dirname, basename].compact.join('/')
    end
    
    def restat!
      @stat = nil
    end
    
    def inspect
      dirname, basename, extensions, mime_types = @environment.decompose_path(@filename)
      <<-TEXT
        #<#{self.class.name}##{self.object_id} @filename=#{@filename} @content_types=#{@content_types.inspect} @source_file=#{@source_file} @source_mime_types=#{mime_types.inspect}>
      TEXT
    end
    
    # The dependencies recorded while processing: the assets, plus the plain
    # files and directories that aren't processed as assets.
    def direct_dependency_names(refresh: false)
      load_pipeline_processors
      @environment.cache.fetch "process-deps/#{cache_key}", force: refresh do
        process
        # Sort so etag and cache key are same irrelevant of ordering of
        # dependencies
        {
          assets: @process_dependencies.map { |fn| [normalize_filename_base(fn[0]), fn[1]] }.sort_by { |d| d[0] },
          files: @file_dependencies.map { |f| normalize_filename_base(f) }.sort,
          directories: @directory_dependencies.map { |d, *rest| [normalize_filename_base(d), *rest] }.sort_by { |d, globs, recursive| [d, globs, recursive ? 1 : 0] },
          env: @env_dependencies
        }
      end
    end

    # The names of the environment variables recorded while processing.
    def env_dependencies
      direct_dependency_names[:env] || []
    end

    # A digest of the values of the #env_dependencies, or nil if there are
    # none. It's read when the cache is checked, so a new process sees the
    # change; a running one doesn't watch ENV.
    def env_dependencies_digest
      keys = env_dependencies
      Digest::SHA1.base64digest(JSON.generate(keys.map { |k| [k, ENV[k]] })) if !keys.empty?
    end

    def process_dependencies
      direct_dependency_names[:assets].flat_map do |name, accept|
        resolve_process_dependency(name, accept: accept)
      end.tap { |assets| @environment.build_cache.record_process_dependencies(self, assets) }
    end

    # The assets a process dependency [name, accept] resolves to.
    def resolve_process_dependency(name, accept:)
      name = File.join(@environment.base, name.delete_prefix('!')) if name.start_with?('!') && @environment.base
      npm = !@environment.npm_path.nil? && name.start_with?('/')
      @environment.resolve(name, File.dirname(@source_file), accept: accept, npm: npm)
    end
    private :resolve_process_dependency

    # The file dependencies as recorded: absolute paths, or bare paths that
    # are looked up in the load paths.
    def file_dependencies
      direct_dependency_names[:files].map { |f| expand_filename_base(f) }
    end

    # As [name, globs, recursive]
    def directory_dependencies
      direct_dependency_names[:directories].map { |d, *rest| [expand_filename_base(d), *rest] }
    end

    # Each file dependency and the path it's at now, or nil if it's missing.
    def file_dependency_paths
      file_dependencies.to_h { |f| [f, resolve_dependency_path(f)] }
    end

    # Each directory dependency and the path it's at now, or nil if it's
    # missing.
    def directory_dependency_paths
      directory_dependencies.to_h { |d, *| [d, resolve_dependency_path(d, directory: true)] }
    end

    # A digest of where the file dependencies are and their contents, and of
    # the listings of the directory dependencies, or nil if there are none.
    def file_dependencies_digest
      return @fdd if @fdd_computed

      files = file_dependency_paths.to_a
      directory_paths = directory_dependency_paths
      directories = directory_dependencies.map { |d, *rest| [d, directory_paths[d], *rest] }
      @environment.build_cache.record_file_dependencies(self, files, directories)
      @fdd = if !files.empty? || !directories.empty?
        build_cache = @environment.build_cache
        Digest::SHA1.base64digest(JSON.generate([
          files.map { |f, path| [normalize_filename_base(f), path && normalize_filename_base(path), path && build_cache.file_digest(path)] },
          directories.map { |d, path, globs, recursive| [normalize_filename_base(d), path && normalize_filename_base(path), globs, recursive, path && build_cache.directory_digest(path, globs: globs, recursive: recursive)] }
        ]))
      end
      @fdd_computed = true
      @fdd
    end
    
    def export_dependencies
      export_dependency_names.inject([]) do |memo, i|
        i[0] = File.join(@environment.base, i[0].delete_prefix('!')) if i[0].start_with?('!') && @environment.base
        @environment.resolve(i[0], File.dirname(@source_file), accept: i[1], npm: true).each do |asset|
          memo << asset
        end
        memo
      end.tap { |assets| @environment.build_cache.record_export_dependencies(self, assets) }
    end

    # The imports and other dependencies recorded while processing, as
    # [name, accepted mime types] pairs.
    def export_dependency_names(refresh: false)
      load_pipeline_processors
      @environment.cache.fetch "export-deps/#{cache_key}", force: refresh do
        process
        # Sort so etag and cache key are same irrelevant of ordering of
        # dependencies
        (@export_dependencies + @process_dependencies).map { |fn| [normalize_filename_base(fn[0]), fn[1]] }.sort_by { |d| d[0] }
      end
    end

    # The npm packages this asset imports, as lockfile keys (e.g.
    # "node_modules/dolla"). Rollup resolves and reads these itself, and bare
    # imports like `import x from 'dolla'` don't resolve to an asset at all,
    # so they're not tracked as export dependencies.
    def npm_package_keys
      return @npm_package_keys if @npm_package_keys
      return @npm_package_keys = [] if @environment.npm_path.nil?

      root = File.join(@environment.npm_path, '')
      keys = Set.new
      export_dependency_names.each do |name, accept|
        next if name.start_with?('!', '/') || name.include?('*')

        assets = @environment.resolve(name, File.dirname(@source_file), accept: accept, npm: true)
        if assets.empty?
          key = @environment.build_cache.resolve_npm_package(@environment.npm_path, '', name[%r{\A(?:@[^/]+/)?[^/]+}])
          keys << key if key
        else
          assets.each do |asset|
            next if !asset.source_file.start_with?(root)
            key = asset.source_file.delete_prefix(root)[%r{\A(?:node_modules/(?:@[^/]+/)?[^/]+/)*node_modules/(?:@[^/]+/)?[^/]+}]
            keys << key if key
          end
        end
      end
      @npm_package_keys = keys.to_a
    end

    # A digest of the lockfile entries for the npm packages this asset and its
    # dependencies import, and everything those packages depend on. It's part
    # of the export cache key and etag so upgrading a package rebuilds the
    # bundles that use it. It only needs the lockfile, so it's known before
    # exporting.
    def npm_digest
      return @npm_digest if @npm_digest_computed

      keys = Set.new(npm_package_keys)
      all_dependenies(export_dependencies, Set.new, :export_dependencies) do |dep|
        keys.merge(dep.npm_package_keys)
      end
      @npm_digest_computed = true
      @npm_digest = @environment.build_cache.npm_packages_digest(@environment.npm_path, keys)
    end
    
    def linked_asset_names(refresh: false)
      load_pipeline_processors
      @environment.cache.fetch "linked-assets/#{cache_key}", force: refresh do
        process
        @linked_assets.map { |fn| [normalize_filename_base(fn[0]), fn[1]] }
      end
    end

    def linked_assets
      linked_asset_names.inject([]) do |memo, i|
        i[0] = File.join(@environment.base, i[0].delete_prefix('!')) if i[0].start_with?('!') && @environment.base
        @environment.resolve(i[0], File.dirname(@source_file), accept: i[1]).each do |asset|
          memo << asset
        end
        memo
      end
    end
    
    def has_default_export?
      process
      @default_export
    end
    
    def has_exports?
      process
      @exports
    end
    alias exports has_exports?

    def type
      process
      @type
    end

    def all_dependenies(deps, visited, meth, &block)
      deps.each do |dep|
        if !visited.include?(dep.source_file)
          visited << dep.source_file
          block.call(dep)
          all_dependenies(dep.send(meth), visited, meth, &block)
        end
      end
    end
    
    def all_export_dependencies(visited = Set.new)
      f = Set.new
      if !visited.include?(@source_file)
        f << @source_file
        visited << self.source_file
      end
      
      all_dependenies(export_dependencies, visited, :export_dependencies) do |dep|
        f << dep.source_file
      end
      f
    end
    
    # The processors #process runs on this asset, in order, as [role, mime
    # type, processor] (plus the type it transforms to for transformers).
    # They follow from the asset's mime types: a template for each trailing
    # template type, the preprocessors of the resulting type, the transformers
    # from it if that isn't the requested type, then the postprocessors of
    # the final type.
    def processing_steps
      mime_types = @environment.decompose_path(@source_file)[3].dup
      steps = []

      while @environment.templates.has_key?(mime_types.last)
        steps << [:template, mime_types.last, @environment.templates[mime_types.pop]]
      end

      @environment.preprocessors[mime_types.last]&.each do |processor|
        steps << [:preprocessor, mime_types.last, processor]
      end

      if mime_types.last != @content_types.last && @environment.transformers.has_key?(mime_types.last)
        from_mime_type = mime_types.pop
        @environment.transformers[from_mime_type].each do |to_mime_type, processor|
          steps << [:transformer, from_mime_type, processor, to_mime_type]
          mime_types << to_mime_type
        end
      end

      @environment.postprocessors[mime_types.last]&.each do |processor|
        steps << [:postprocessor, mime_types.last, processor]
      end

      steps
    end

    # The part of the pipeline this asset depends on, as [role, mime type,
    # processor]: the #processing_steps plus the preprocessors of every other
    # type it passes through, since some processors run those themselves
    # (e.g. JstTransformer runs the JavaScript preprocessors). It's known
    # without processing the asset, so it's used to set processors up lazily
    # and in the cache key.
    def pipeline_processors
      @pipeline_processors ||= begin
        steps = processing_steps
        entries = steps.map { |role, mime_type, processor, _| [role, mime_type, processor] }
        steps.flat_map { |_, mime_type, _, to_mime_type| [mime_type, to_mime_type] }.compact.uniq.each do |mime_type|
          @environment.preprocessors[mime_type]&.each do |processor|
            entry = [:preprocessor, mime_type, processor]
            entries << entry if !entries.include?(entry)
          end
        end
        entries
      end
    end

    # Sets up the processors this asset uses. A warm build reads an asset's
    # dependencies from the cache without processing it, and some setups
    # change how those resolve (EJX adds its asset directory to the load
    # path), so this runs before cached dependencies are resolved, and before
    # processing.
    def load_pipeline_processors
      return if @pipeline_processors_loaded
      @pipeline_processors_loaded = true
      @environment.load_processors(pipeline_processors.map(&:last))
    end

    def cache_key
      @cache_key ||= Digest::SHA1.base64digest(JSON.generate([
        @environment.pipeline_digest_for(pipeline_processors),
        normalize_filename_base(@source_file),
        Digest::SHA256.file(@source_file).hexdigest,
        @content_types_digest
      ]))
    end
    
    # Remove Enviroment base if it exists. This allows two of the same repos
    # in a different location to use the same cache (like capistrano deploys)
    def normalize_filename_base(source_filename)
      if @environment.base && source_filename.start_with?(@environment.base)
        '!'+source_filename.delete_prefix(@environment.base).delete_prefix(File::SEPARATOR)
      else
        source_filename
      end
    end

    def expand_filename_base(filename)
      if filename.start_with?('!') && @environment.base
        File.join(@environment.base, filename.delete_prefix('!'))
      else
        filename
      end
    end
    
    def process_cache_version
      return @pcv if @pcv

      f = []
      f << ['files', file_dependencies_digest] if file_dependencies_digest
      f << ['env', env_dependencies_digest] if env_dependencies_digest
      all_dependenies(process_dependencies, Set.new, :process_dependencies) do |dep|
        # A dependency's cache key covers its contents and the part of the
        # pipeline that processes it
        f << [normalize_filename_base(dep.source_file), dep.cache_key, dep.file_dependencies_digest, dep.env_dependencies_digest].compact
      end
      
      @pcv = Digest::SHA1.base64digest(JSON.generate(f))
    end
    
    def export_cache_version
      return @ecv if @ecv

      f = []
      f << ['files', file_dependencies_digest] if file_dependencies_digest
      f << ['env', env_dependencies_digest] if env_dependencies_digest
      all_dependenies(export_dependencies, Set.new, :export_dependencies) do |dep|
        # A dependency's cache key covers its contents and the part of the
        # pipeline that processes it
        f << [normalize_filename_base(dep.source_file), dep.cache_key, dep.file_dependencies_digest, dep.env_dependencies_digest].compact
      end
      f << ["npm", npm_digest] if npm_digest

      @ecv = Digest::SHA1.hexdigest(JSON.generate(f))
    end
    
    def needs_reprocessing!
      @processed = false
      @pcv = nil
      @fdd_computed = false
      @cache_key = nil
      @etag = nil
      needs_reexporting!
    end
    
    def needs_reexporting!
      restat!
      @export = nil
      @npm_package_keys = nil
      @npm_digest_computed = false
      @ecv = nil
      @etag = nil
    end
    
    def process
      return if @processed
      load_pipeline_processors

      result = @environment.build do
        @environment.cache.fetch_if(Proc.new {"process/#{cache_key}/#{process_cache_version}"}, "process-deps/#{cache_key}") do
          @source = File.binread(@source_file)
          dirname, basename, extensions, mime_types = @environment.decompose_path(@source_file)
          
          data = {
            source: @source,
            source_file: @source_file,
        
            filename: @filename.dup,
            content_type: mime_types,

            # true when the sourcemap setting is on: the source is the file
            # as written, so a processor that makes maps can start one (see
            # #call_processor)
            sourcemap: !!@environment.sourcemap,
            linked_assets: Set.new,
            process_dependencies: Set.new,
            export_dependencies: Set.new,
            file_dependencies: Set.new,
            directory_dependencies: Set.new,
            
            depends_on: Set.new
          }
        
          steps = processing_steps

          steps.each do |role, _, templator|
            next if role != :template
            data[:content_type].pop
            call_processor(templator, data)
            data[:filename] = data[:filename].gsub(/\.#{extensions.last}$/, '')
          end

          # The detectors can return a new String (e.g. without a BOM)
          data[:source] = case @environment.mime_types[data[:content_type].last][:charset]
          when :unicode
            detect_unicode(data[:source])
          when :css
            detect_css(data[:source])
          when :html
            detect_html(data[:source])
          else
            mime_types.last.start_with?('text/') ? detect(data[:source]) : data[:source]
          end
          
          transformed = false
          steps.each do |role, from_mime_type, processor, to_mime_type|
            next if role == :template

            case role
            when :preprocessor
              @environment.logger.debug { "Pre Processing #{self.filename} with #{processor.name}" }
              call_processor(processor, data)
            when :transformer
              data[:content_type].pop if !transformed
              transformed = true
              @environment.logger.debug { "Transforming #{self.filename} from #{from_mime_type} to #{to_mime_type} with #{processor.name}" }
              call_processor(processor, data)
              data[:content_type] << to_mime_type
            when :postprocessor
              @environment.logger.debug { "Post Processing #{self.filename} with #{processor.name}" }
              call_processor(processor, data)
            end
          end
      
          if mime_types != @content_types
            raise ContentTypeMismatch, "mime type(s) \"#{@content_types.join(', ')}\" does not match requested mime type(s) \"#{data[:mime_types].join(', ')}\""
          end
      
          depends_on_directives(data)
          data[:digest] = @environment.digestor.digest(data[:source])
          data[:digest_name] = @environment.digestor.name.sub(/^.*::/, '').downcase
          env, data[:process_dependencies] = data[:process_dependencies].partition { |d| d.is_a?(String) && d.start_with?('env:') }
          data[:env_dependencies] = env.map { |d| d.delete_prefix('env:') }.uniq.sort
          data[:process_dependencies] = normialize_dependency_names(data[:process_dependencies])
          data[:export_dependencies] = normialize_dependency_names(data[:export_dependencies])
          data[:linked_assets] = normialize_dependency_names(data[:linked_assets])
          data[:file_dependencies] = data[:file_dependencies].map { |f| dependency_name(f) }.uniq
          data[:directory_dependencies] = normalize_directory_dependencies(data[:directory_dependencies])

          # Do this here and at the end so cache_key can be calculated if we
          # run this block
          @source = data[:source]
          @sourcemap = data[:sourcemap]
          @filename = data[:filename]
          @content_types = data[:content_type]
          @digest = data[:digest]
          @digest_name = data[:digest_name]
          @linked_assets = Set.new(data[:linked_assets])
          @process_dependencies = Set.new(data[:process_dependencies])
          @export_dependencies = Set.new(data[:export_dependencies])
          @file_dependencies = Set.new(data[:file_dependencies])
          @directory_dependencies = Set.new(data[:directory_dependencies])
          @env_dependencies = data[:env_dependencies]
          @default_export = data[:default_export]
          @exports = data[:exports]
          @processed = true
          @type = data[:type]

          # The dependencies can change without the source changing (e.g. a
          # file dependency that lists other files), so store the new ones
          direct_dependency_names(refresh: true)
          export_dependency_names(refresh: true)
          linked_asset_names(refresh: true)
          @pcv = nil
          @fdd_computed = false
          needs_reexporting!
          data
        end
      end
      
      @source = result[:source]
      @sourcemap = result[:sourcemap]
      @filename = result[:filename]
      @content_types = result[:content_type]
      @digest = result[:digest]
      @digest_name = result[:digest_name]
      @linked_assets = Set.new(result[:linked_assets])
      @process_dependencies = Set.new(result[:process_dependencies])
      @export_dependencies  = Set.new(result[:export_dependencies])
      @file_dependencies = Set.new(result[:file_dependencies])
      @directory_dependencies = Set.new(result[:directory_dependencies])
      @env_dependencies = result[:env_dependencies] || []
      @default_export = result[:default_export]
      @exports = result[:exports]
      @type = result[:type]

      @processed = true
    end
    
    def normialize_dependency_names(deps)
      deps.map do |fn|
        if fn.is_a?(String)
          dirname, basename, extensions, mime_types = @environment.decompose_path(fn, source_file)
          [dirname ? File.join(dirname, basename) : basename, mime_types.empty? ? @content_types : mime_types]
        else
          fn
        end
      end
    end
    
    # Records the `// depends_on` directives. A `!` path is a file relative
    # to the environment's base, recorded as a file dependency so it's only a
    # rebuild trigger. Any other path is a process dependency, looked up like
    # an import; if it isn't a glob and no asset matches, a ./, ../ or
    # absolute path is recorded as a file dependency too. Raises FileNotFound
    # if nothing is found.
    def depends_on_directives(data)
      data.delete(:depends_on).each do |name|
        if name.start_with?('!')
          path = File.expand_path(name.delete_prefix('!'), @environment.base) if @environment.base
          raise FileNotFound, "#{@filename}: couldn't find '#{name}' for // depends_on" if !path || !File.file?(path)
          data[:file_dependencies] << path
          next
        end

        data[:process_dependencies] << name
        next if name.match?(Context::GLOB)

        dep_name, accept = normialize_dependency_names([name]).first
        next if !resolve_process_dependency(dep_name, accept: accept).empty?

        path = if File.absolute_path?(name)
          name
        elsif name.match?(Resolve::SOURCE_RELATIVE)
          File.expand_path(name, File.dirname(@source_file))
        end
        if !path || !File.file?(path)
          hint = " (use '!#{name}' for a file relative to the app root)" if !path
          raise FileNotFound, "#{@filename}: couldn't find '#{name}' for // depends_on#{hint}"
        end
        data[:file_dependencies] << path
      end
    end

    # Directory dependencies are a path, or a Hash with a :path, the :glob
    # (or globs) that the names of the files to watch match (default "*")
    # and whether it's :recursive. They're stored as [path, globs, recursive].
    # A recursive dependency covers a non-recursive one on the same directory.
    def normalize_directory_dependencies(deps)
      deps = deps.map do |dep|
        dep = { path: dep } if dep.is_a?(String)
        [dependency_name(dep[:path], directory: true), Array(dep[:glob] || '*').map(&:to_s).sort, !!dep[:recursive]]
      end.uniq
      deps.reject { |d, globs, recursive| !recursive && deps.include?([d, globs, true]) }
    end

    # The name recorded for a dependency: an absolute path, or a bare path
    # that's looked up in the load paths again, like an import. Raises
    # FileNotFound if it doesn't exist.
    def dependency_name(filename, directory: false)
      filename = filename.to_s
      expanded = @environment.expand_dependency_path(filename, source_file: @source_file, directory: directory)
      if File.absolute_path?(filename) || filename.match?(Resolve::SOURCE_RELATIVE)
        expanded
      else
        @environment.expand_path(filename)
      end
    end

    # The path a recorded dependency name is at now, or nil.
    def resolve_dependency_path(name, directory: false)
      @environment.expand_dependency_path(name, directory: directory)
    rescue FileNotFound
      nil
    end
    private :depends_on_directives, :dependency_name, :resolve_dependency_path

    # Calls the processor with +data+. data[:sourcemap] is:
    #
    # true::          the sourcemap setting is on and the source is still the
    #                 file as written, so a processor that makes maps (Sass,
    #                 Rolldown, Lightning CSS, Terser) starts one;
    # a String::      a map, which a processor updates, or clears if it
    #                 can't take one;
    # false or nil::  no map: the setting is off or a map was cleared, and
    #                 a processor can't start one.
    #
    # If the processor changed the source but not the map, the map no longer
    # matches the source, so it's cleared: a missing map is fine, a wrong one
    # isn't. Once cleared it stays cleared, since a map made later would be of
    # the source partway through the pipeline, which isn't a file anyone
    # wrote. Only a String is exported.
    def call_processor(processor, data)
      unless data[:sourcemap]
        processor.call(@environment, data)
        if data[:sourcemap]
          @environment.logger.debug { "#{processor.name} made a source map of #{self.filename}, which has none to start from, so it's dropped" }
        end
        data[:sourcemap] = false
        return
      end

      source = data[:source].dup
      sourcemap = data[:sourcemap].dup
      processor.call(@environment, data)
      if data[:sourcemap] == sourcemap && data[:source] != source
        sourcemap_cleared(sourcemap, "#{processor.name} changed #{self.filename} without updating its source map")
        data[:sourcemap] = false
      elsif !data[:sourcemap]
        sourcemap_cleared(sourcemap, "#{processor.name} cleared the source map of #{self.filename}")
        data[:sourcemap] = false
      end
    end
    private :call_processor

    # Losing a map is worth a warning; losing the chance to start one (a
    # template, or a transformer that makes no map) is expected.
    def sourcemap_cleared(sourcemap, message)
      if sourcemap.is_a?(String)
        @environment.logger.warn { "#{message}, so it has none" }
      else
        @environment.logger.debug { "#{message}, so it can't have one" }
      end
    end
    private :sourcemap_cleared

    def export(&on_build)
      return @export if @export
      @environment.load_processors(@environment.exporters[content_type], @environment.minifier_for(content_type))

      @export = @environment.build do
        data = @environment.cache.fetch_if(Proc.new {"export/#{cache_key}/#{export_cache_version}/#{@environment.export_pipeline_digest(content_type)}"}, "export-deps/#{cache_key}") do
          on_build&.call
          process
          dirname, basename, extensions, mime_types = @environment.decompose_path(@filename)
          data = {
            etag: etag,
            type: @type,
            
            source: @source.dup,
            source_file: @source_file,
        
            filename: @filename.dup,
            content_types: @content_types,

            # The map processing made (e.g. SassTransformer's), for the
            # exporters and minifier to update or clear, or true or false
            # (see #call_processor). The process cache key includes the
            # sourcemap setting, so it's false when the setting is off.
            sourcemap: @sourcemap,
            linked_assets: [],
            process_dependencies: [],
            export_dependencies: []
          }
        
          if @environment.exporters.has_key?(content_type)
            @environment.exporters[content_type].each do |exporter|
              @environment.logger.debug { "Exporting #{self.filename} with #{exporter.name}" }
              call_processor(exporter, data)
            end
          end

          if minifier = @environment.minifier_for(content_type)
            @environment.logger.debug { "Minifying #{self.filename} with #{minifier.name}" }
            call_processor(minifier, data)
          end

          # Only a String is a map; true means nothing made one
          data[:sourcemap] = nil unless data[:sourcemap].is_a?(String)

          # The map is named after the export's path, whose etag doesn't
          # depend on the output, so the comment doesn't change the name.
          if data[:sourcemap] && [true, :linked].include?(@environment.sourcemap)
            map_name = File.basename(@environment.path_with_etag(data[:filename], data[:etag]))
            comment = content_type == 'text/css' ? "/*# sourceMappingURL=#{map_name}.map */" : "//# sourceMappingURL=#{map_name}.map"
            data[:source] = data[:source] + "#{"\n" unless data[:source].end_with?("\n")}#{comment}\n"
          end
        
          data[:digest] = @environment.digestor.digest(data[:source])
          data[:digest_name] = @environment.digestor.name.sub(/^.*::/, '').downcase
          data
        end

        Export.new(@environment, data)
      end
    end

    def to_s
      process
      @source
    end
    
    def source
      process
      @source
    end
    
    # The map processing made, or nil
    def sourcemap
      process
      @sourcemap if @sourcemap.is_a?(String)
    end
    
    def length
      process
      @source.bytesize
    end
    alias size length
    
    def digest
      process
      @digest
    end
    
    def charset
      @source.encoding.name.downcase
    end

    # Public: Returns String hexdigest of source.
    def hexdigest
      process
      @digest.unpack('H*'.freeze).first
    end
    
    def etag
      return @etag if @etag

      process
      digestor = @environment.digestor.new
      digestor << @source
      # The map can change when the source doesn't, e.g. when Sass drops the
      # comments an edit added, and it's at the export's URL plus ".map"
      digestor << @sourcemap if @sourcemap.is_a?(String)
      all_dependenies(export_dependencies, Set.new, :export_dependencies) do |dep|
        digestor << dep.source
      end
      digestor << npm_digest if npm_digest
      # Exporting and minifying change the output, so they change the URL too
      if export_digest = @environment.export_pipeline_digest(content_type)
        digestor << export_digest
      end
      @etag = digestor.digest.unpack('H*'.freeze).first
    end
    
    def integrity
      process
      "#{@digest_name}-#{[@digest].pack('m0')}"
    end
    
    def to_json
      {
        path: path,
        etag: etag,
        type: type,
        size: size,
        digest: hexdigest,
        integrity: integrity
      }
    end
    
    def ext
      File.extname(filename)
    end
      
    # Public: Compare assets.
    #
    # Assets are equal if they share the same path and digest.
    #
    # Returns true or false.
    def eql?(other)
      self.class == other.class && self.filename == other.filename && self.content_types == other.content_types
    end
    alias_method :==, :eql?
    
  end
end