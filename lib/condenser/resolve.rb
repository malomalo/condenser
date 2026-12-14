# frozen_string_literal: true

class Condenser
  module Resolve
    
    def initialize(*args, **kws, &block)
      @reverse_mapping = nil
      @dependency_paths = nil
      @build_cache_lock = Mutex.new
      super
    end
    
    # Created under a lock so concurrent first requests share one BuildCache
    # (and one semaphore).
    def build_cache
      return @build_cache if instance_variable_defined?(:@build_cache)
      @build_cache_lock.synchronize do
        return @build_cache if instance_variable_defined?(:@build_cache)
        cache = BuildCache.new(path, logger: logger, listen: @listen)
        @watched_paths.each { |p, ignore| cache.watch(p, ignore: ignore) }
        @build_cache = cache
      end
    end
    
    def resolve(filename, base=nil, accept: nil, npm: false)
      search_path = if npm && npm_path
        path + [File.join(npm_path, 'node_modules')]
      else
        path
      end
      
      filename = filename.delete_prefix("/") if search_path.none? { |p| filename.start_with?(p) }
      dirname, basename, extensions, mime_types = decompose_path(filename, base)
      accept ||= mime_types.empty? ? ['*/*'] : mime_types
      accept = Array(accept)
      
      cache_key = [dirname, basename].flatten.join('/')
      cache_key = "/#{cache_key}" if !cache_key.start_with?('/')
      cache_key << extensions.join if extensions
      cache_key << "@#{accept.join(',')}" if accept
      cache_key << "@npm" if npm
      build_cache.fetch(cache_key) do
        build do
          results = []

          paths = if dirname&.start_with?('/')
            if pat = search_path.find { |pa| dirname.start_with?(pa) }
              dirname.delete_prefix!(pat)
              dirname.delete_prefix!('/')
              [pat]
            else
              []
            end
          else
            search_path
          end
        
          paths.each do |path|
            glob = File.join(*[path, dirname, basename].compact)
            glob << '.*' unless glob.end_with?('*')
          
            Dir.glob(glob).sort.each do |f|
              next if !File.file?(f)
          
              f_dirname, f_basename, f_extensions, f_mime_types = decompose_path(f)
              # An explicit extension ("logo.png") must be the file's own
              # ("logo.png", "logo.png.erb") or the type it's converted to
              # ("logo.js" from "logo.svg"), even if +accept+ is given.
              next if !mime_types.empty? && f_mime_types.first(mime_types.length) != mime_types &&
                reverse_mapping[f_mime_types]&.include?(mime_types) != true
              if (basename == '*' || basename == f_basename)
                if accept == ['*/*'] || mime_type_match_accept?(f_mime_types, accept)
                  asset_dir = f_dirname.delete_prefix(path).delete_prefix('/')
                  asset_basename = f_basename + f_extensions&.join('').to_s
                  asset_filename = asset_dir.empty? ? asset_basename : File.join(asset_dir, asset_basename)
                  results << build_cache.map("#{asset_filename}@#{f_mime_types.join('')}") do
                    Asset.new(self, {
                      filename: asset_filename,
                      content_types: f_mime_types,
                      source_file: f,
                      source_path: path
                    })
                  end
                else
                  reverse_mapping[f_mime_types]&.each do |derivative_mime_types|
                    if accept == ['*/*'] || mime_type_match_accept?(derivative_mime_types, accept)
                      asset_dir = f_dirname.delete_prefix(path).delete_prefix('/')
                      asset_basename = f_basename + derivative_mime_types.map { |t| @mime_types[t][:extensions].first }.join('')
                      asset_filename = asset_dir.empty? ? asset_basename : File.join(asset_dir, asset_basename)
                      results << build_cache.map("#{asset_filename}@#{derivative_mime_types.join('')}") do
                        Asset.new(self, {
                          filename: asset_filename,
                          content_types: derivative_mime_types,
                          source_file: f,
                          source_path: path
                        })
                      end
                    end
                  end
                end

              end
            end
          end
        
          results = results.group_by do |a|
            accept.find_index { |m| match_mime_types?(a.content_types, m) }
          end
        
          results = results.keys.sort.reduce([]) do |c, key|
            c += results[key].sort_by(&:filename).uniq { |f| f.filename }
          end

          results.sort_by!(&:filename)
          results
        end
      end
    end

    def resolve!(filename, base=nil, **kargs)
      build do
        assets = resolve(filename, base, **kargs)
        if assets.empty?
          raise FileNotFound, "couldn't find file '#{filename}'"
        else
          assets
        end
      end
    end

    def find(filename, base=nil, **kargs)
      build do
        resolve(filename, base, **kargs).first
      end
    end
    
    def find!(filename, base=nil, **kargs)
      build do
        resolve!(filename, base, **kargs).first
      end
    end
    
    def [](filename)
      build do
        find!(filename).export
      end
    end
    
    # Dependency paths relative to the asset's source file.
    SOURCE_RELATIVE = /\A\.\.?(\/|\z)/

    # The path a processor reads for a file (or +directory+) dependency.
    # Absolute paths are used as they are, "./" and "../" are relative to the
    # directory of +source_file+, and other relative paths are looked up in
    # the load paths, like imports. Raises FileNotFound if it doesn't exist,
    # and ArgumentError for a "./" or "../" path without a +source_file+.
    # During a build each path is only looked up once.
    def expand_dependency_path(filename, source_file: nil, directory: false)
      filename = filename.to_s
      key = [filename, directory, (File.dirname(source_file) if source_file && filename.match?(SOURCE_RELATIVE))]
      return @dependency_paths[key] if @dependency_paths&.key?(key)

      expanded = find_dependency_path(filename, source_file: source_file, directory: directory)
      @dependency_paths[key] = expanded if @dependency_paths
      expanded
    end

    def find_dependency_path(filename, source_file:, directory:)
      exists = directory ? File.method(:directory?) : File.method(:file?)
      expanded = if File.absolute_path?(filename)
        File.expand_path(filename)
      elsif filename.match?(SOURCE_RELATIVE)
        raise ArgumentError, "the dependency path '#{filename}' is relative to a source file, it needs source_file:" if !source_file
        File.expand_path(filename, File.dirname(source_file))
      elsif (name = expand_path(filename))
        path.map { |p| File.join(p, name) }.find(&exists)
      end

      if !expanded || !exists.call(expanded)
        raise FileNotFound, "couldn't find #{directory ? 'directory' : 'file'} '#{filename}'#{" from #{source_file}" if source_file}"
      end
      expanded
    end
    private :find_dependency_path

    def find_export(filename, base=nil, **kargs)
      build do
        asset = resolve(filename, base, **kargs).first
        asset&.export
      end
    end
    
    # When listening, the outermost build on a thread takes the semaphore
    # before touching @build_cc, so only one thread builds at a time and the
    # count is per environment. Without a listener there's no lock; that's
    # only used single-threaded (e.g. precompiling).
    def build
      if build_cache.listening && !build_cache.semaphore.owned?
        semaphore = build_cache.semaphore
        semaphore.lock
        logger.debug { "build cache semaphore locked by #{Thread.current.object_id}" }
      end

      @build_cc += 1
      counted = true
      if @build_cc == 1
        build_cache.start_build
        build_cache.clear_if_npm_changed(npm_path)
        @dependency_paths = {}
      end
      yield
    ensure
      begin
        if counted
          @build_cc -= 1
          if @build_cc == 0
            @dependency_paths = nil
            build_cache.finish_build
          end
        end
      ensure
        if semaphore&.owned?
          logger.debug { "build cache semaphore unlocked by #{Thread.current.object_id}" }
          semaphore.unlock
        end
      end
    end
    
    def has_dir?(path)
      path.count('/') > (path.start_with?('/') ? 1 : 0)
    end
    
    def expand_path(path)
      dir = if path.start_with?('/')
        File.expand_path(path)
      else
        File.expand_path("/#{path}").delete_prefix('/')
      end
      dir.empty? ? nil : dir
    end

    # The path an asset is served and written at, with +etag+ before its
    # last registered extension, which can be compound:
    #
    #     path_with_etag('vendor.js.map', 'ab12')  # => "vendor-ab12.js.map"
    #     path_with_etag('jquery.min.js', 'ab12')  # => "jquery.min-ab12.js"
    #
    # Without a registered extension it goes before the last one.
    def path_with_etag(filename, etag)
      extension = decompose_path(filename)[2]&.last
      if extension && filename.end_with?(extension)
        "#{filename.delete_suffix(extension)}-#{etag}#{extension}"
      else
        filename.sub(/\.(\w+)$/) { |ext| "-#{etag}#{ext}" }
      end
    end

    def decompose_path(path, base=nil)
      dirname = if base && path.start_with?('.')
        if has_dir?(base)
          if has_dir?(path)
            expand_path(File.join(File.dirname(base), File.dirname(path)))
          else
            expand_path(File.dirname(base))
          end
        else
          expand_path(File.dirname(path))
        end
      else
        path.index('/') ? File.dirname(path) : nil
      end

      
      _, star, basename, extensions = path.match(/(([^\.\/]+)(\.[^\/]+)|\*|[^\/]+)$/).to_a
      if extensions == '.*'
        extensions = nil
      end
      if basename.nil? && extensions.nil?
        basename = star
      end
        
      if extensions.nil? && basename == '*'
        extensions = nil
        mime_types = []
      elsif extensions.nil?
        mime_types = []
      else
        exts = []
        while !extensions.empty?
          matching_extensions = @extensions.keys.select { |e| extensions.end_with?(e) }
          if matching_extensions.empty?
            basename << extensions
            break
            # raise 'unkown mime'
          else
            matching_extensions.sort_by! { |e| -e.length }
            exts.unshift(matching_extensions.first)
            extensions.delete_suffix!(matching_extensions.first)
          end
        end
        extensions = exts
        mime_types = extensions.map { |k| @extensions[k] }
      end
      
      
      [ dirname, basename, extensions, mime_types ]
    end
    
    def reverse_mapping
      return @reverse_mapping if @reverse_mapping
      map = {}
      @mime_types.each_key do |source_mime_type|
        to_mime_type = source_mime_type

        ([nil] + (@transformers[source_mime_type]&.keys || [])).each do |transform_mime_type|
          to_mime_type = transform_mime_type if transform_mime_type
          
          ([nil] + @templates.keys).each do |template_mime_type|
            from_mimes = [source_mime_type, template_mime_type].compact
            to_mime_types = [to_mime_type].compact
            if from_mimes != to_mime_types
              map[from_mimes] ||= Set.new
              map[from_mimes] << to_mime_types
            end
          end

        end
      end
      @reverse_mapping = map
    end

    def writers_for_mime_type(mime_type)
      @writers.select { |m, e| match_mime_type?(mime_type, m) }.values.reduce([], &:+)
    end
    
    def match_mime_types?(value, matcher)
      matcher = Array(matcher)
      value = Array(value)
      
      if matcher.length == 1 && matcher.last == '*/*'
        true
      else
        value.length == matcher.length && value.zip(matcher).all? { |v, m| match_mime_type?(v, m) }
      end
    end
    
    def mime_type_match_accept?(value, accept)
      accept.any? do |a|
        match_mime_types?(value, Array(a))
      end
    end
        
    # Public: Test mime type against mime range.
    #
    #    match_mime_type?('text/html', 'text/*') => true
    #    match_mime_type?('text/plain', '*') => true
    #    match_mime_type?('text/html', 'application/json') => false
    #
    # Returns true if the given value is a mime match for the given mime match
    # specification, false otherwise.
    def match_mime_type?(value, matcher)
      v1, v2 = value.split('/'.freeze, 2)
      m1, m2 = matcher.split('/'.freeze, 2)
      (m1 == '*'.freeze || v1 == m1) && (m2.nil? || m2 == '*'.freeze || m2 == v2)
    end
    
  end
end


