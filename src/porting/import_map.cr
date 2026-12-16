require "json"
require "chiasmus/porting/cli"

module Porting::App::ImportMap
  extend self

  # A reviewed map selects exact baseline IDs; it never evaluates user code.
  def load(path : String) : Hash(String, String)
    document = Porting::CLI.versioned_json(File.read(path), "import map")
    fields = Porting::CLI.strict_object(document, "import map", {"version", "mappings"})
    mappings = fields["mappings"]?.try(&.as_h?) || invalid("Expected a mappings object")
    mappings.to_h do |source, raw|
      target = raw.as_s? || invalid("Expected one destination ID for #{source.inspect}")
      if source.blank? || target.blank? || source.includes?('\0') || target.includes?('\0')
        invalid("Import map IDs must be nonblank strings without NUL bytes")
      end
      {source, target}
    end
  rescue error : Porting::CLI::CommandError
    invalid(error.message || "Invalid import map")
  rescue error : File::Error
    invalid(error.message || "Cannot read import map")
  end

  def invalid(message : String) : NoReturn
    raise Porting::CLI::CommandError.new("invalid_import_map", message, 2)
  end
end
