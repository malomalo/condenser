# Changelog

## Unreleased

### Added

- CSS source maps. With `Condenser.new(sourcemap: true | :linked | :headers)`, `SassTransformer` compiles with Dart Sass's source map, whose `sources` are the stylesheets' logical paths (`app.scss`, `partials/colors.scss`, `node_modules/<package>/_index.scss`, through the importer's `source_map_url`) with `sourcesContent`, the stylesheets as written (not with the relative imports the importer rewrites to `condenser-relative:` URLs). The map is made when the stylesheet is processed, so it's cached with it, and `Asset#export` starts from it; `true` and `:linked` end the CSS with a `/*# sourceMappingURL= */` comment, and `Condenser::Server` serves `<name>-<etag>.css.map` and sends the `SourceMap` header for `true` and `:headers`, as for JavaScript. Precompiling writes the `.css.map` and lists it as `sourcemap` in the manifest. `sass_config` can't set `source_map` or `source_map_include_sources`.
- `LightningCSSExporter` and `LightningCSSMinifier` (the default `text/css` minifier) make a map of their output when the `sourcemap` setting is on, chained through the incoming map, so minified CSS maps back to its `.scss` sources and a plain `.css` stylesheet gets a map of its own. Sources nothing maps to, such as the CSS Sass output, which Lightning CSS keeps, are dropped. They can't be given `source_map`, `input_source_map` or `project_root`.
- If a processor (preprocessor, transformer, postprocessor, exporter or minifier) changes `input[:source]` but leaves `input[:sourcemap]` as it was, Condenser clears the map after it, since it no longer matches the source. A processor written before source maps that rewrites CSS, like the README's banner example, no longer ships a wrong map. Losing a map logs a warning naming the processor.
- Processors that rewrite CSS without updating `input[:sourcemap]` clear it, since their output no longer matches it: `CSSMediaCombinerProcessor`, `PurgeCSSProcessor`, `TailwindProcessor`, `SassMinifier` and `RollupProcessor`.
- `input[:sourcemap]` starts as `true` when the `sourcemap` setting is on (`false` when it's off), meaning the source is still the file as written. A processor that makes maps starts one only from `true`, chains through a String, and doesn't start one from `false` or `nil`; `SassTransformer`, `RolldownProcessor`, `LightningCSSExporter`, `LightningCSSMinifier` and `TerserMinifier` read it instead of the setting. So once a map is cleared it stays cleared: `LightningCSSMinifier` no longer maps CSS a postprocessor rewrote as `app.css` in place of the `.scss` sources, and a map a custom processor makes from nothing is dropped. A file a template or transformer rewrote first (`.scss.erb`, `.js.erb`, SVG as JavaScript) has no map, where Sass and Rolldown used to map the rewritten source. `TerserMinifier` maps a script it minifies without an exporter to itself. Only a String is exported, and `Asset#sourcemap` is a String or `nil`.

### Breaking changes / upgrade notes

- `LightningCSSExporter` and `LightningCSSMinifier` need `gem 'lightningcss', '>= 1.33.0.3'`, the first version with source maps. It also raises an `OptionError` for an unknown browser in `targets:`.

### Fixed / improved

- The `sourcemap` setting is part of every asset's cache key, so a stylesheet processed without a map is reprocessed with one when the setting changes (cache keys change once on upgrade), and of the etag of an asset without exporters or a minifier when it's on, since the `sourceMappingURL` comment changes the output. With `sourcemap: false` (the default) etags are unchanged.
- With the `sourcemap` setting on, an asset's etag includes its processed map, so an edit that only moves rules (e.g. comments Sass drops) gives the map a new URL. Before, the etag stayed the same: precompiling kept the old `.map` file, and the server sent the old map as immutable.
- `TerserMinifier` keeps the original sources' `sourcesContent` in the map it chains through the exporter's. Since terser 5.51.3, an input map's `sourcesContent` is only kept with `includeSources`, which it now sets, so maps had lost it.
- A `.js.map` or `.css.map` file, such as a vendored library's map, is an `application/sourcemap` asset. `.js.map` and `.css.map` are registered as extensions of `application/sourcemap`, as `.css.scss` is of `text/scss`, so `find('vendor.js.map')` finds it; it was read as JavaScript or CSS with a `.map` extension, which `find` and `Condenser::Server` couldn't resolve, and `find('vendor')` returned it as JavaScript. `Condenser::Server` serves such a file before the map of `vendor.js`, unless the URL's fingerprint is the etag of `vendor.js`. It serves an export's map at its URL plus `.map` for any type, not only JavaScript and CSS, when the part before `.map` has a registered extension, so `jquery.min.map` and `main.map` aren't the maps of `jquery.min.js` and `main.js`.
- An asset's path has the etag before its whole registered extension, so `vendor.js.map` is at `vendor-<etag>.js.map`, as the map Condenser makes for `vendor.js` is, rather than `vendor.js-<etag>.map`. A name whose extension isn't registered, or isn't compound, is unchanged (`jquery.min-<etag>.js`, `app.js-<etag>.erb`). `Condenser#path_with_etag(filename, etag)` builds it, for `Asset#path`, `Export#path` and the `sourceMappingURL` comment.

## 2.0.0.rc3

Changes since 2.0.0.rc2.

### Breaking changes / upgrade notes

- `Condenser::Manifest.new` takes keywords: `Manifest.new(environment = nil, dir:, filename: nil, logger: nil)`. `dir:` is required and `filename:` defaults to `manifest.json` in it. A positional dir or filename raises an `ArgumentError`, and the filename is no longer guessed from an argument with an extension, so `Manifest.new(env, 'public/assets/manifest.json')` becomes `Manifest.new(env, dir: 'public/assets')`. Without `logger:`, the manifest logs to the environment's `logger`, read on each use, or to `$stdout` at info without an environment.
- A writer's `exist?` takes the output directory, and `exist?` and `call` take the asset first: `exist?(asset, output_directory)` and `call(asset, output_directory)`. `exist?` checks for the file in the output directory. It was given only the asset and checked its path relative to the working directory, so `Export#write` almost never skipped a file already written, or skipped one because the working directory had a file at that path. A custom writer has to take the new arguments; subclassing `Condenser::FileWriter` gives it `exist?`, `path` and `call`, with a private `write(asset, file)` writing to the open file, which `ZlibWriter` and `BrotliWriter` now do. Writers are configured on the class: `extension '.gz', content_type: 'application/gzip'` sets the extension and the content type of what it adds (required; one per extension, e.g. `extension '.tar.xz', content_type: ['application/x-tar', 'application/x-xz']`), read with the class's `content_type`, and `accepts 'text/css', …` sets the asset mime types it writes (default every type); `register_writer` reads a writer's `accepts`, which replaces `mime_types`, and `Export#write` logs the writer's `path(asset)`, so a writer that doesn't subclass `FileWriter` needs `accepts`, `path`, `exist?` and `call`. The `COMPRESSALBE_*` constants on `ZlibWriter` and `BrotliWriter` are renamed `COMPRESSIBLE_*`. `BrotliWriter` streams to the file with `Brotli::Writer`, as `ZlibWriter` does with `Zlib::GzipWriter`. `FileWriter.new`, `ZlibWriter.new` and `BrotliWriter.new` take no arguments: a different set of mime types is a subclass, and `added_mime_types` (unused) is removed. `Asset#write`, which nothing called and which didn't skip existing files, is removed; `Export#write` writes an asset.
- `digestor`, `base` and `sourcemap` are set only through `Condenser.new(digestor:, base:, sourcemap:)` and are read-only afterwards: `digestor=`, `base=` and `sourcemap=` are removed (calling them raises `NoMethodError`). Changing them after creation didn't invalidate exports or etags already built.
- `BabelProcessor`'s default plugins are `@babel/plugin-transform-runtime` and `babel-plugin-polyfill-corejs3` (`method: 'usage-pure'`) instead of transform-runtime's `corejs: 3, useESModules: true`, which Babel 8 removed. Polyfills are imported from `core-js-pure` only for what preset-env's targets need, rather than for everything, and helpers from `@babel/runtime-corejs3`. Plugins and presets are resolved from the npm path by node instead of passed to Babel as paths. `.at()` isn't polyfilled, because babel-plugin-polyfill-corejs3 lists it as a proposal under `usage-pure`; the old default didn't polyfill it either. `plugins:` passed to `BabelProcessor.new` replace the defaults, so they don't include the polyfill plugin or get its targets and core-js version. Babel 8 needs Node `^22.18.0 || >=24.11.0` (`@babel/core`'s `engines`), and `JstTransformer`, in the default pipeline, installs it too.

### Added

- `RolldownProcessor`'s `keep_names:` option (Rolldown's `keepNames`, default `false`), which keeps the `name` of functions and classes when minifying or renaming one to avoid a collision, for code that reads `.name` at runtime. It's in the options, so assets are rebuilt once.

### Fixed / improved

- `NodeProcessor#npm_install` raises a `Condenser::Error` with npm's output when npm fails, instead of carrying on so the failure showed up later as a missing file. When the npm path has a `package.json` but no `node_modules`, it runs `npm install` first, so the saved versions are installed.
- `NodeProcessor#check_engines(package)` raises a `Condenser::Error` when Node doesn't satisfy the installed package's `engines.node`. `BabelProcessor` and `JstTransformer` check `@babel/core`, so Babel 8 on an older Node fails with a clear message instead of `ERR_REQUIRE_ESM`.
- `BabelProcessor` raises a `Condenser::Error` listing the installed `@babel/*` packages whose major doesn't match `@babel/core`'s, instead of failing inside Babel.
- `Rake::CondenserTask`'s `clean_assets` task no longer raises `ArgumentError`: it passed `keep` to `Manifest#clean`, which takes no arguments since `clean` removes every file not in the manifest. `keep` is removed from the task.
- The Tailwind and Rolldown worker scripts are `.cjs`, as are the scripts `NodeProcessor` writes to a temp file, so Node runs them as CommonJS when the gem is installed under a `package.json` with `"type": "module"` (e.g. `vendor/bundle` in an app). They failed with `require is not defined in ES module scope`.
- `Condenser::Manifest#clean` keeps any file named after a current asset or source map plus extra extensions (e.g. `.xz`, `.zst`, `.map.gz`), so files from custom writers aren't removed. It kept only `.gz` and `.br` before.
- `RollupProcessor` loads `magic-string` and `estree-walker` from `@rollup/plugin-commonjs`, which depends on them, instead of the top of `node_modules`. Another package in the same npm path (e.g. Tailwind's, which use the ESM-only `magic-string` 1) could hoist an incompatible version there and break Rollup with `Cannot find module …/magic-string`.
- `unregister_writer` removed nothing: with no `for_mime_types:` it now removes the writer from every mime type, and it matches a writer instance, or a class's own instances (so `unregister_writer(Condenser::FileWriter)` leaves `ZlibWriter` and `BrotliWriter`, which subclass it). Tests now run without the gzip and brotli writers, and register them where they check compressed files.
- `Manifest#add` and `#compile` return the files written, as paths relative to the output directory with the etag (e.g. `application-<etag>.js.gz`, what a writer's `call` returns), instead of the names passed in. A file that's skipped because it's already in the output directory isn't included.
- Quieter build logs. The per-file lines ("Pre Processing", "Transforming", "Post Processing", "Exporting", "Minifying", previously misspelled "Minifing", and "Writing") are logged at debug instead of info, and `Manifest#compile` logs one line at info, e.g. "Processed 120 assets (15 built, 105 cached; 158 files written) in 12.3s". An asset is built if its export was built (the exporters and minifier ran) and cached if it came from the cache or was already exported by the environment. `TailwindProcessor` logs the scanned directories that aren't watched in one warning instead of one per directory. A Node worker's stderr (e.g. Node's deprecation warnings) is logged at debug instead of being written to the terminal, and the end of it is in the `WorkerDied` error when the worker exits during a build. `NodeProcessor#exec_runtime` requires a `logger:` for a successful run's stderr (`exec_runtime(script, logger: environment.logger)`), which Babel, PurgeCSS and Terser pass; a `NodeProcessor` subclass calling it must pass one too.
- `JstTransformer` and `BabelProcessor` work with Babel 8, which npm now installs: they no longer pass `moduleId` (Babel 8 fails with "Unknown option: .moduleId"; it only named AMD/UMD/SystemJS modules, and the output is ES modules) and use `transformSync`. A missing `@babel/core` is installed at `^8`, the other `@babel/` packages at the major of the `@babel/core` installed, so an npm path with Babel 7 keeps working. `npm_install` takes a version range (e.g. `@babel/core@^8`), used only when the package is missing. `JstTransformer` no longer installs `@babel/preset-env`, which it didn't use.

## 2.0.0.rc2

Changes since 2.0.0.rc1.

### Breaking changes / upgrade notes

- Processors (templates, preprocessors, transformers, postprocessors, exporters and minifiers) are instances of a `Condenser::Processor` subclass. Registering anything else, including a processor class like `register_minifier 'text/css', Condenser::SassMinifier`, raises an `ArgumentError`; register an instance, e.g. `Condenser::SassMinifier.new`. The built-in processors' class-level `call`, `setup`, `instance` and `options` are removed, and the default pipeline registers instances. Writers are unchanged.
- `setup(environment)` is an instance method, called once per environment before the processor is first used and before the cached dependencies of an asset it processes are read. It's now called for exporters and minifiers too. `Condenser::Processor` defines `setup` (does nothing), `options` (`{}`), `name` and `call` (raises `NotImplementedError`). A processor class's `self.setup` is no longer called.
- Optional gems and npm packages are loaded in `setup`, so they're only needed if an asset uses the processor: `LightningCSSExporter.new` and `LightningCSSMinifier.new` no longer raise without the `lightningcss` gem (setting up does, and so does `options`, which has its version). `JstTransformer` installs Babel into its npm path, or the environment's if it has none.
- `RollupProcessor`, `PurgeCSSProcessor` and `TerserMinifier` are registered with their npm path, e.g. `RollupProcessor.new(npm_path)`; `PurgeCSSProcessor.new(npm_path, content: [...])` no longer defaults `content` to the HTML and JavaScript files under `base`.
- The pipeline digests include each processor's `options` (`{}` by default), so cache keys and etags change and assets are rebuilt once.
- `TailwindProcessor`'s `sources:` replaces `base:`, which is removed (passing it raises `ArgumentError`). Without `sources:`, automatic source detection scans the environment's `base`, the app's root, like the Tailwind CLI from its working directory, and it isn't watched; it raised "needs the TailwindProcessor's base:" before. With `sources:`, only those directories are scanned, as with `source(none)` and an `@source` for each. For a Rails app, `sources: ['app']` scans what `base: Rails.root.join('app')` did. A `source(...)` on the stylesheet's import replaces the environment's `base`, and the `sources:` are still scanned with it and with `source(none)`.
- `Condenser::Manifest#clean` takes no `age` and removes every file in the output directory that isn't in the manifest, however recent, so assets from the previous build are removed too. `clean_dir` is private.

### Added

- `Condenser::Processor`, the base class for processors (see "Writing a processor" in the README).
- `TailwindProcessor`'s `sources:` option: the directories to scan, for templates in `app/`, `lib/` or a gem's `app/views`. They're relative to the environment's `base` or absolute, have to be existing directories, are recorded as dependencies and are part of the options, relative to the environment's `base` in the cache keys. They're watched, so a change there rebuilds the CSS in a running process, including one that got the CSS from a persistent cache.
- `RolldownProcessor`'s `module_types:` option maps file extensions to Rolldown module types, e.g. `module_types: { png: :dataurl, ttf: :base64 }`, to import images, fonts and other files into a bundle. The files are found through the load paths, relative to the importer, by absolute path or through `aliases:`, and loaded by Rolldown. A module type is used instead of a transformer for its extension (e.g. `svg: :text`). The option is part of the export cache key and etag.
- Source maps are an environment setting: `Condenser.new(sourcemap: true | :linked | :headers)` or `env.sourcemap =` (default `false`, no map; anything else raises an `ArgumentError`). `RolldownProcessor` then exports a JavaScript source map with the bundle. Its `sources` are relative to `base`, the load paths or the npm path, with `sourcesContent`. `Export#sourcemap` returns the map's JSON, and `Asset#export` now carries it (it was set under a key `Export` never read). `true` and `:linked` end the bundle with a `//# sourceMappingURL=` comment; `true` and `:headers` have `Condenser::Server` send a `SourceMap` header. The setting is part of the export cache key and etag, so JavaScript and CSS etags change once. Precompiling writes `<name>-<etag>.js.map` next to the bundle through the writers registered for `application/json` (so also `.map.gz`/`.map.br` with the default writers) and lists it as `sourcemap` in the manifest (`null` for assets without one), and `Condenser::Server` serves it. A minifier that changes the source updates `input[:sourcemap]` to match or clears it; `TerserMinifier` maps its output back through the exporter's map, and Condenser no longer drops the map after a minifier.

### Fixed / improved

- Concurrent builds on a listening environment no longer deadlock. A build takes the build cache's lock before counting itself, so a second thread waiting on the lock can't stop the first from releasing it. The build cache is created under a lock, so concurrent first requests share one cache and lock.
- `SVGTransformer` decodes SVGs as UTF-8, so non-ASCII text no longer reaches `JSON.generate` as BINARY (a warning in json 2, an error in json 3), and raises `Condenser::EncodingError` for an SVG that isn't valid UTF-8. Templates still get the source as read; a template that needs an encoding sets it itself (EJX does from malomalo/ejx#14).
- `Condenser::Server` sends the same `content-length` for a HEAD request as for a GET (the asset's size, or the error message's), instead of `0`.
- A byte order mark is now removed from text sources: the charset detection's result was being discarded.
- `Condenser::Server`, `Condenser`, `Condenser::BuildCache` and `Condenser::Export` have a short `#inspect`. The default one dumped the whole environment, so the Rails routing error page, which prints mounted apps, could fail with Nokogiri's "Document tree depth limit exceeded".
- `RolldownProcessor` resolves npm packages like Node, from the importing file up, so a package gets the dependency in its own nested `node_modules` instead of the top-level version of it.
- An import with an explicit extension only resolves to a file with that extension, or one converted to it: `import logo from 'images/logo.png'` no longer bundles `images/logo.svg`'s JavaScript module when both exist. Rolldown is only given the file it asked to load.
- The attributes passed to an SVG's JavaScript module follow DOM conventions: `null`, `undefined` and `false` remove the attribute and `true` sets it to `""`, instead of setting the strings `"null"`, `"undefined"`, `"false"` and `"true"`.
- `NodeProcessor#npm_install` holds an exclusive lock on `.condenser-npm.lock` in the npm path while it checks what's missing and runs `npm install`, so processes installing into the same npm path at once (e.g. parallel tests) no longer overwrite each other's `node_modules` and `package.json`. It creates the npm path and a `package.json` there if they're missing, so npm doesn't install into a parent directory's `package.json`.
- `Cache::FileStore` accounts for the replaced file when a key is overwritten, so its tracked size no longer drifts from what's on disk and garbage collection runs when it should.
- `Cache::MemoryStore` keeps its entries in least recently used order, so pruning evicts from the front instead of sorting every key by access time each time the store goes over its size.
- `Condenser::Manifest#clean` (`assets:clean`) compared absolute file paths with the manifest's relative ones, so it removed current assets and the manifest itself, and it recursed into the output directory again for each subdirectory until the stack overflowed. It now keeps each manifest entry's file and source map and their `.gz`/`.br` versions, never removes the manifest or follows symlinks out of the output directory, removes directories left empty, and reads each directory once (#94).

### Removed

- Unused internals: `Asset#all_process_dependencies`, `Condenser::Utils.module_include`, and `ParseHelpers#next_word`, `#current_line` and `#gobble`.
- The gemspec no longer sets `test_files`, so the gem no longer packages `test/`.

## 2.0.0.rc1

Changes since 1.5.1.

### Breaking changes / upgrade notes

- Ruby 3.3 or later is required (#29).
- `Condenser::RolldownProcessor` is the default JavaScript exporter, so bundling needs Node; `rolldown` is npm-installed into the npm path when the processor is created. Bundle output, digests and etags change (#38, #62, #63).
- `RolldownProcessor` is instance-only: register `Condenser::RolldownProcessor.new(npm_path)`, not the class. If the npm path is set after `Condenser.new`, register your own instance once it's set (#63).
- `Condenser::RollupProcessor` is deprecated, logs a warning on first use, and will be removed in 3.0 (#62).
- `RollupProcessor`'s `dynamic_imports:` only accepts `:inline` and `:keep`; `false` and `:local` raise (#50).
- sassc is replaced by Dart Sass through `sass-embedded`. Add `gem 'sass-embedded'` in place of `sassc`. Dart Sass is stricter, compiled CSS changes, errors are `Sass::CompileError`, custom functions use the `sass-embedded` API, and `SassTransformer`/`SassMinifier` take keyword options. `DartSassTransformer`/`DartScssTransformer` are removed (#39).
- `UglifyMinifier` is removed. The default pipeline minifies with Rolldown's built-in minifier (`RolldownProcessor.new(npm_path, minify: true)`) and registers no separate JS minifier. To use `TerserMinifier`, register a `RolldownProcessor` without `minify: true` (#76).
- `Condenser::LightningCSSMinifier` is the default CSS minifier, in place of `SassMinifier`. It needs `gem 'lightningcss', '>= 1.33.0.2'`; without it, minifying CSS raises a `LoadError` (#75).
- An import that resolves nowhere fails the Rolldown build instead of being left in the bundle with a warning (#78).
- A bare `// depends_on` path that matches no asset raises `Condenser::FileNotFound`. Use `!path` for a file relative to `base` (e.g. `// depends_on !config/credentials.yml`). Globs never raise (#81).
- ERB `depend_on` on a missing, non-glob path raises; pass `required: false` for the old behaviour (#60).
- Relative file and directory dependencies resolve against the source file (`./`, `../`) or the load paths (bare), not `Dir.pwd`, and missing ones raise `FileNotFound` (#66).
- New processors are instance-only where noted: `RolldownProcessor` (#63), `TailwindProcessor` (#68) and `LightningCSSExporter` (#49).
- ActiveSupport is no longer loaded at runtime. Code that relied on condenser loading it must require it itself (#83).
- `listen` is pinned to `~> 3.10` (#65), and `logger` is a runtime dependency.
- Cache keys and etags change: they are scoped to the processors each file uses and include Condenser's version, the Rolldown version and file dependencies (#36, #53, #63). Clear asset caches when upgrading.

### Added

- `Condenser::TailwindProcessor`, a Tailwind CSS v4 preprocessor running in a persistent Node worker (#68).
- `Condenser::LightningCSSExporter`, which lowers modern CSS and adds prefixes for browser `targets:` through the `lightningcss` gem (#49).
- `Condenser::LightningCSSMinifier`, with optional `targets:` (#75).
- `Condenser::RolldownProcessor`, with `prefix:`, `dynamic_imports:`, `aliases:`, `platform:`, `minify:` and `max_memory:` options (#38, #76).
- JSON imports with the Rolldown exporter, from the load paths or relative to the importer, including `.json.erb` (#78).
- `Condenser.new(listen: false)` to start no file listener; the Rake task's default environment no longer listens (#83).
- File and directory dependencies that aren't processed as assets (`input[:file_dependencies]`, `input[:directory_dependencies]`, `depend_on_file`, `depend_on_directory`), and `env.watch` to listen to paths outside the load paths (#53, #59).
- `// depends_on !path` for a file relative to `base` (#81).
- Sass imports of npm packages read the `exports` conditions and the `sass` and `style` fields, and resolve the package's relative imports (#79).
- `./` and `../` glob imports resolve against the importing file (#69).
- Optional chaining (`?.`) in JST templates.

### Fixed / improved

- Cold builds are about twice as fast: a direct-edge dependency index and a persistent JST Node worker (#29).
- Lookups that find nothing are cached while listening, and the build cache is cleared after npm installs (#30).
- The npm packages a bundle imports are part of its cache key and etag (#34).
- Cache keys are per file, from the part of the pipeline it uses, so the first warm build after a cold one no longer rebuilds everything (#36).
- The Rolldown version and `Condenser::VERSION` are in the cache keys and etags (#63).
- Linux: a file written to a new directory before inotify watches it is noticed (#58).
- A path that's already watched doesn't get a second listener (#59).
- Changed files are matched to load paths on a directory boundary, including nested load paths (#61).
- ERB assets keep the dependencies and links recorded by helpers such as `asset_path`, `depend_on` and `link_asset`; `asset_data_uri` works (#60).
- `JSAnalyzer` only matches `import`/`export` as whole tokens, and handles `import.meta` (#52).
- `Cache::NullStore` implements `fetch_if` and the rest of the cache interface (#77).
- Each cache store has its own `delete`; `FileStore#delete` removes the file (#80).
- Resolving with `npm: true` and no npm path no longer raises a `TypeError` (#64).
- `FileStore`, `Manifest` and `FileWriter` work without Rails (`zlib` and `condenser/utils` are required where used) (#31).
- `TerserMinifier` has an `options` reader, so registering an instance works (#76).
