require "json"
require "tree_sitter"

require "./catalog"

# App-level projections used by `baseline`, `audit` and typed `reconcile`.
# Discovery and typed extraction still come from the engine result envelopes.
module Porting::App::Manifest
  extend self

  record Item, id : String, kind : String, name : String, content_sha256 : String? = nil

  private record TypedItem, item : Item, file : String, short_name : String,
    signature : String?, declaration_id : String?, occurrence_id : String?

  def items(data : JSON::Any, scope : String, include_tests : Bool, kinds : Set(String),
            fingerprint_root : String? = nil) : Array(Item)
    seen = Set(String).new
    result = [] of Item
    contents = {} of String => String
    each_item(data) do |raw|
      item_scope = raw["scope"]?.try(&.as_s?)
      next unless item_scope == scope || (include_tests && item_scope == "test")
      native = raw["kind"]?.try(&.as_s?) || next
      kind = Catalog.canonical_kind(native) || next
      next unless kinds.includes?(kind)
      file = raw["file"]?.try(&.as_s?) || next
      name = raw["name"]?.try(&.as_s?) || next
      identifier = Catalog.id(file, kind, name)
      next unless seen.add?(identifier)
      content_sha = fingerprint_root.try { |root| declaration_fingerprint(root, file, raw, contents) }
      result << Item.new(identifier, kind, name, content_sha)
    end
    result.sort_by!(&.id)
  end

  def baseline(items : Array(Item), scope : JSON::Any, kinds : Set(String), revision : String) : JSON::Any
    ids = items.map(&.id)
    document = JSON.build do |json|
      json.object do
        json.field "schema_version", 1
        json.field "baseline" do
          json.object do
            json.field "source_revision", revision
            json.field "source_manifest_sha256", Catalog.digest(ids)
            json.field "parser_mode", "tree-sitter"
            json.field "parser_version", TreeSitter::LANGUAGE_VERSION.to_s
            json.field "tool", "porting"
            json.field "tool_version", Porting::CLI::VERSION.to_s
          end
        end
        json.field "scope", scope
        json.field "kinds", kinds.to_a.sort
        json.field "rows" do
          json.array do
            items.each do |item|
              json.object do
                json.field "id", item.id
                json.field "subject" do
                  json.object do
                    json.field "kind", item.kind
                    json.field "name", item.name
                  end
                end
                json.field "decision" do
                  json.object { json.field "recorded_status", "missing" }
                end
                json.field "references", [] of String
              end
            end
          end
        end
      end
    end
    JSON.parse(document)
  end

  def snapshot(data : JSON::Any, include_tests : Bool = false,
               extra_items : Array(Item) = [] of Item) : JSON::Any
    document = JSON.build do |json|
      json.object do
        json.field "version", 1
        json.field "entities" do
          json.array do
            typed_declarations(data, include_tests).each do |entry|
              json.object do
                json.field "id", entry.item.id
                json.field "name", entry.short_name
                json.field "kind", entry.item.kind
                json.field "file", entry.file
                json.field "qualified_name", entry.item.name
                json.field "signature", entry.signature
              end
            end
            extra_items.each do |item|
              json.object do
                json.field "id", item.id
                json.field "name", item.name.split("::").last
                json.field "kind", item.kind
                json.field "file", item.id.split("::", 2).first
                json.field "qualified_name", item.name
                json.field "signature", nil
                if sha = item.content_sha256
                  json.field "content_sha256", sha
                end
              end
            end
          end
        end
        json.field "contains", [] of String
      end
    end
    JSON.parse(document)
  end

  def typed_items(data : JSON::Any, kinds : Set(String)) : Array(Item)
    typed_declarations(data, false).map(&.item).select { |item| kinds.includes?(item.kind) }.sort_by!(&.id)
  end

  private def typed_declarations(data : JSON::Any, include_tests : Bool) : Array(TypedItem)
    entries = files(data).flat_map do |file|
      next [] of TypedItem unless file["status"]?.try(&.as_s?) == "ok"

      # Rust native discovery classifies these functions as tests, so keep
      # them out of the source declaration projection unless the caller asked
      # for tests (baseline and reconcile both accept --include-tests).
      tests = rust_tests(file)
      (file["declarations"]?.try(&.as_a?) || [] of JSON::Any).compact_map do |declaration|
        typed_declaration(declaration, tests, include_tests)
      end
    end
    name_counts = entries.tally_by(&.item.id)
    identity_counts = entries.tally_by { |entry| {entry.item.id, entry.declaration_id} }
    seen = Set(String).new
    entries.map do |entry|
      if name_counts[entry.item.id] > 1
        entry = disambiguate(entry, identity_counts[{entry.item.id, entry.declaration_id}])
      end
      unless seen.add?(entry.item.id)
        raise Porting::CLI::CommandError.new("duplicate_declaration_identity", "Repeated typed declaration ID: #{entry.item.id}", 1)
      end
      entry
    end
  end

  private def typed_declaration(declaration : JSON::Any, tests : Set(String), include_tests : Bool) : TypedItem?
    native = declaration["kind"]?.try(&.as_s?) || return nil
    kind = Catalog.canonical_kind(native) || return nil
    path = declaration["file"]?.try(&.as_s?) || return nil
    name = declaration["name"]?.try(&.as_s?) || return nil
    qualified = declaration["qualified_name"]?.try(&.as_s?) || name
    return nil if !include_tests && kind == "function" && tests.includes?(qualified)

    item = Item.new(Catalog.id(path, kind, qualified), kind, qualified)
    TypedItem.new(item, path, name, declaration["signature"]?.try(&.as_s?),
      declaration["declaration_id"]?.try(&.as_s?), declaration["occurrence_id"]?.try(&.as_s?))
  end

  private def disambiguate(entry : TypedItem, count : Int32) : TypedItem
    item = entry.item
    # Some adapters supply the same semantic ID for distinct declarations,
    # such as Java overloads with unmodeled varargs.
    identity = count == 1 && entry.declaration_id || entry.occurrence_id
    unless identity
      raise Porting::CLI::CommandError.new("duplicate_declaration_identity", "Cannot disambiguate typed declaration: #{item.id}", 1)
    end

    TypedItem.new(Item.new("#{item.id}##{identity}", item.kind, item.name),
      entry.file, entry.short_name, entry.signature, entry.declaration_id, entry.occurrence_id)
  end

  private def rust_tests(file : JSON::Any) : Set(String)
    return Set(String).new unless file["language"]?.try(&.as_s?) == "rust"

    (file["discovery_items"]?.try(&.as_a?) || [] of JSON::Any).compact_map do |item|
      next unless item["scope"]?.try(&.as_s?) == "test"

      item["name"]?.try(&.as_s?).try(&.gsub("::", "."))
    end.to_set
  end

  # Declarations without a typed adapter. The engine can still match by
  # name/owner; surfaces are limited to what discovery provides.
  def discovery_snapshot(items : Array(Item)) : JSON::Any
    JSON.parse(JSON.build do |json|
      json.object do
        json.field "version", 1
        json.field "entities" do
          json.array do
            items.each do |item|
              json.object do
                json.field "id", item.id
                json.field "name", item.name
                json.field "kind", item.kind
                json.field "file", item.id.split("::", 2).first
                json.field "qualified_name" { json.null }
                json.field "signature" { json.null }
                if sha = item.content_sha256
                  json.field "content_sha256", sha
                end
              end
            end
          end
        end
        json.field "contains", [] of String
      end
    end)
  end

  private def self.declaration_fingerprint(root : String, file : String, raw : JSON::Any,
                                           contents : Hash(String, String)) : String?
    span = raw["span"]?.try(&.as_h?) || return
    start_byte = span["start_byte"]?.try(&.as_i64?) || return
    end_byte = span["end_byte"]?.try(&.as_i64?) || return
    content = contents.fetch(file) do
      loaded = begin
        File.read(File.join(root, file))
      rescue IO::Error
        ""
      end
      contents[file] = loaded
    end
    bytes = content.to_slice
    return if start_byte < 0 || end_byte < start_byte || end_byte > bytes.size

    Digest::SHA256.hexdigest(bytes[start_byte.to_i32, (end_byte - start_byte).to_i32])
  end

  def files(data : JSON::Any) : Array(JSON::Any)
    data["files"]?.try(&.as_a?) || [] of JSON::Any
  end

  private def each_item(data : JSON::Any, & : JSON::Any ->)
    (data["items"]?.try(&.as_a?) || [] of JSON::Any).each { |item| yield item }
  end
end
