#!/usr/bin/env crystal
# Build the pinned grammar bundle used by the porting release.
#
# Sources are cloned at exact commits from grammars/manifest.json; the compiled
# libraries are written next to the porting binary in the release archive and
# found automatically by the CLI.

require "file_utils"
require "json"
require "process"

module BuildGrammars
  extend self

  LIBRARY_EXTENSION = {% if flag?(:darwin) %} "dylib" {% elsif flag?(:win32) %} "dll" {% else %} "so" {% end %}

  record Entry, language : String, source : String, repo : String, commit : String, subdir : String

  def self.run(argv : Array(String)) : Int32
    root = File.expand_path("..", __DIR__)
    manifest_path = File.join(root, "grammars", "manifest.json")
    output_dir = File.join(root, "grammars")
    source_dir = File.join(root, "temp", "grammars-src")
    only = nil
    index = 0
    while index < argv.size
      case argv[index]
      when "--manifest"
        manifest_path = File.expand_path(argv[index + 1])
        index += 2
      when "--out"
        output_dir = File.expand_path(argv[index + 1])
        index += 2
      when "--source-dir"
        source_dir = File.expand_path(argv[index + 1])
        index += 2
      when "--languages"
        only = argv[index + 1].split(',').map(&.strip).reject(&.empty?)
        index += 2
      when "--force"
        # Kept for callers of the old CLI. Every invocation rebuilds.
        index += 1
      else
        raise "Unknown argument: #{argv[index]}"
      end
    end

    manifest = JSON.parse(File.read(manifest_path))
    raise "Unsupported grammar manifest version" unless manifest["version"]?.try(&.as_i64?) == 1
    entries = parse_entries(manifest)
    entries = entries.select { |entry| only.includes?(entry.language) } if only
    raise "No grammars selected" if entries.empty?

    FileUtils.mkdir_p(output_dir)
    FileUtils.mkdir_p(source_dir)

    sources = {} of String => Entry
    entries.each do |entry|
      if previous = sources[entry.source]?
        unless previous.repo == entry.repo && previous.commit == entry.commit
          raise "Conflicting repository or commit for grammar source #{entry.source}"
        end
      end
      sources[entry.source] = entry
    end
    sources.each_value do |entry|
      directory = File.join(source_dir, entry.source)
      checkout(directory, entry.repo, entry.commit)
    end

    entries.each do |entry|
      directory = File.join(source_dir, entry.source)
      compile_dir = entry.subdir.empty? ? directory : File.join(directory, entry.subdir)
      raise "Grammar source missing: #{compile_dir}" unless Dir.exists?(compile_dir)

      output = File.join(output_dir, "libtree-sitter-#{entry.language}.#{LIBRARY_EXTENSION}")
      build_output(entry.language, compile_dir, output)
      puts "built #{entry.language} -> #{output}"
    end

    puts "grammar bundle: #{output_dir}"
    0
  rescue error
    STDERR.puts "build_grammars: #{error.message}"
    1
  end

  private def self.parse_entries(manifest : JSON::Any) : Array(Entry)
    languages = manifest["languages"]?.try(&.as_h?) || raise "Manifest has no languages object"
    languages.map do |language, value|
      fields = value.as_h? || raise "Language #{language} is not an object"
      Entry.new(
        language,
        required(fields, "source"),
        required(fields, "repo"),
        required(fields, "commit"),
        fields["subdir"]?.try(&.as_s?) || "",
      )
    end.sort_by!(&.language)
  end

  private def self.required(fields : Hash(String, JSON::Any), key : String) : String
    value = fields[key]?.try(&.as_s?)
    raise "Missing #{key}" if value.nil? || value.blank?
    value
  end

  private def self.checkout(directory : String, repo : String, commit : String) : Nil
    strip_sidecars(directory)
    if Dir.exists?(File.join(directory, ".git"))
      run("git", ["remote", "set-url", "origin", repo], directory)
      current = capture("git", ["rev-parse", "HEAD"], directory).strip
      return if current == commit
    else
      FileUtils.mkdir_p(directory)
      run("git", ["init", "-q"], directory)
      run("git", ["remote", "add", "origin", repo], directory)
    end

    fetched = run("git", ["fetch", "--depth", "1", "origin", commit], directory, check: false)
    run("git", ["fetch", "origin"], directory) unless fetched
    run("git", ["checkout", "-q", "--detach", commit], directory)
    actual = capture("git", ["rev-parse", "HEAD"], directory).strip
    raise "Checked out #{actual}, expected #{commit} for #{repo}" unless actual == commit
  end

  private def self.strip_sidecars(directory : String) : Nil
    Dir.glob(File.join(directory, ".git", "**", "._*")).each do |path|
      File.delete(path) if File.file?(path)
    end
  end

  private def self.build_output(language : String, directory : String, output : String) : Nil
    temporary = File.tempname(".grammar-", File.extname(output), dir: File.dirname(output))
    begin
      compile(language, directory, temporary)
      raise "Grammar build did not produce #{output}" unless File.file?(temporary)
      File.rename(temporary, output)
    ensure
      File.delete(temporary) if File.exists?(temporary)
    end
  end

  private def self.compile(language : String, directory : String, output : String) : Nil
    if Process.find_executable("tree-sitter")
      Dir.cd(directory) do
        unless File.file?(File.join(directory, "src", "parser.c"))
          run("tree-sitter", ["generate"], directory)
        end
        run("tree-sitter", ["build", "--output", output], directory)
      end
    else
      compile_with_cc(language, directory, output)
    end
  end

  private def self.compile_with_cc(language : String, directory : String, output : String) : Nil
    {% if flag?(:win32) %}
      raise "Install the tree-sitter CLI to build grammars on Windows"
    {% end %}
    source = File.join(directory, "src")
    parser = File.join(source, "parser.c")
    raise "Grammar #{language} has no src/parser.c" unless File.file?(parser)

    scanner = [File.join(source, "scanner.c"), File.join(source, "scanner.cc")].find { |path| File.file?(path) }
    compiler = scanner.try(&.ends_with?(".cc")) ? "c++" : "cc"
    shared = {% if flag?(:darwin) %} "-dynamiclib" {% else %} "-shared" {% end %}
    args = [shared, "-fPIC", "-O2", "-I", source, parser]
    args << scanner.as(String) if scanner
    {% unless flag?(:darwin) %}
      args << "-lstdc++" if scanner.try(&.ends_with?(".cc"))
    {% end %}
    args += ["-o", output]
    run(compiler, args, directory)
  end

  private def self.run(command : String, args : Array(String), directory : String, check : Bool = true) : Bool
    status = Process.run(command, args, chdir: directory,
      output: Process::Redirect::Inherit, error: Process::Redirect::Inherit)
    if check && !status.success?
      raise "#{command} #{args.join(' ')} failed in #{directory}"
    end
    status.success?
  rescue error : File::NotFoundError
    raise "Command not found: #{command}"
  end

  private def self.capture(command : String, args : Array(String), directory : String) : String
    output = IO::Memory.new
    status = Process.run(command, args, chdir: directory, output: output, error: Process::Redirect::Inherit)
    raise "#{command} #{args.join(' ')} failed in #{directory}" unless status.success?
    output.to_s
  end
end

exit BuildGrammars.run(ARGV)
