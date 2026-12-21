require "digest/sha256"
require "json"

require "chiasmus/porting"

# App-level catalog shared by the parity commands. It names the canonical kind
# vocabulary and the parser registrations; discovery and matching stay in the
# engine.
module Porting::App::Catalog
  extend self

  KINDS = {
    "class"        => "type",
    "struct"       => "type",
    "record"       => "type",
    "enum"         => "type",
    "type"         => "type",
    "type_alias"   => "type",
    "defined_type" => "type",
    "type_def"     => "type",
    "c_struct"     => "type",
    "annotation"   => "type",
    "union"        => "type",
    "lib"          => "type",
    "interface"    => "interface",
    "trait"        => "interface",
    "protocol"     => "interface",
    "func"         => "function",
    "function"     => "function",
    "method"       => "method",
    "ctor"         => "constructor",
    "constructor"  => "constructor",
    "const"        => "constant",
    "constant"     => "constant",
    "enum_member"  => "constant",
    "module"       => "namespace",
    "mod"          => "namespace",
    "namespace"    => "namespace",
    "macro"        => "macro",
    "test"         => "test",
  }

  DEFAULT_KINDS = Set{
    "type", "interface", "function", "method", "constructor",
    "constant", "namespace", "macro", "test",
  }

  STATUSES = Set{
    "missing", "in_progress", "partial", "ported",
    "skipped", "intentional_divergence",
  }

  NON_WORK_STATUSES = Set{"skipped", "intentional_divergence"}

  REGISTRATIONS = {
    "go"         => [{"go", "go", "go"}],
    "rust"       => [{"rs", "rust", "rust"}],
    "crystal"    => [{"cr", "crystal", "crystal"}],
    "java"       => [{"java", "java", "java"}],
    "ruby"       => [{"rb", "ruby", "ruby"}],
    "python"     => [{"py", "python", "python"}],
    "typescript" => [{"ts", "typescript", "typescript"}, {"tsx", "typescript", "tsx"}],
    "javascript" => [{"js", "javascript", "javascript"}],
    "csharp"     => [{"cs", "csharp", "csharp"}],
    "sml"        => [{"sml", "sml", "sml"}, {"sig", "sml", "sml"}, {"fun", "sml", "sml"}],
  }

  TYPED_LANGUAGES = Set{"java", "crystal", "go", "rust"}

  def canonical_kind(native : String) : String?
    KINDS[native]? || (native.starts_with?("definition.") ? KINDS[native.lchop("definition.")]? : nil)
  end

  def id(file : String, kind : String, name : String) : String
    "#{file}::#{kind}::#{name}"
  end

  def registrations(language : String) : Array(Hash(String, String))
    rows = REGISTRATIONS[language]? ||
           raise Porting::CLI::CommandError.new("unsupported_language", "No parser registration for #{language.inspect}", 3)
    rows.map do |extension, logical, grammar|
      {
        "extension"        => extension,
        "logical_language" => logical,
        "grammar_language" => grammar,
      }
    end
  end

  def grammar_directory(explicit : String?) : String
    candidates = [explicit, ENV["PORTING_GRAMMAR_DIR"]?, ENV["CHIASMUS_GRAMMAR_DIR"]?].compact
    candidates.each do |candidate|
      path = File.expand_path(candidate)
      return path if Dir.exists?(path)
      raise Porting::CLI::CommandError.new("grammar_unavailable", "Grammar directory does not exist: #{path}", 3)
    end
    if executable = Process.executable_path
      directory = File.dirname(executable)
      [File.join(directory, "grammars"), File.join(directory, "..", "grammars")].each do |candidate|
        path = File.expand_path(candidate)
        return path if Dir.exists?(path)
      end
    end
    local = File.expand_path("grammars")
    return local if Dir.exists?(local)

    raise Porting::CLI::CommandError.new(
      "grammar_unavailable",
      "No grammar directory. Install the release bundle, set PORTING_GRAMMAR_DIR, or run `make grammars`.",
      3,
    )
  end

  def validate_grammars!(directory : String, language : String) : Nil
    registrations(language).map { |row| row["grammar_language"] }.uniq!.each do |grammar|
      names = [
        "libtree-sitter-#{grammar}.dylib",
        "libtree-sitter-#{grammar}.so",
        "libtree-sitter-#{grammar}.dll",
      ]
      next if names.any? { |name| File.file?(File.join(directory, name)) }

      raise Porting::CLI::CommandError.new(
        "grammar_unavailable",
        "No prebuilt grammar for #{grammar.inspect} in #{directory}",
        3,
      )
    end
  end

  def kinds(names : String?) : Set(String)
    return Set.new(DEFAULT_KINDS) if names.nil? || names.blank?

    requested = names.split(',').map(&.strip).reject(&.empty?).to_set
    unknown = requested - DEFAULT_KINDS
    unless unknown.empty?
      raise Porting::CLI::CommandError.new(
        "invalid_configuration",
        "Unknown canonical kinds: #{unknown.to_a.sort.join(", ")}",
        2,
      )
    end
    raise Porting::CLI::CommandError.new("invalid_configuration", "Tracked kinds cannot be empty", 2) if requested.empty?
    requested
  end

  def digest(items : Enumerable(String)) : String
    Digest::SHA256.hexdigest(items.to_a.sort.join('\n'))
  end
end
