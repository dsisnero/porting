require "json"

require "./catalog"

# App-level projections used by `baseline`, `audit` and typed `reconcile`.
# Discovery and typed extraction still come from the engine result envelopes.
module Porting::App::Manifest
  extend self

  record Item, id : String, kind : String, name : String

  def items(data : JSON::Any, scope : String, include_tests : Bool, kinds : Set(String)) : Array(Item)
    seen = Set(String).new
    result = [] of Item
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
      result << Item.new(identifier, kind, name)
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

  def snapshot(data : JSON::Any) : JSON::Any
    seen = Set(String).new
    document = JSON.build do |json|
      json.object do
        json.field "version", 1
        json.field "entities" do
          json.array do
            files(data).each do |file|
              next unless file["status"]?.try(&.as_s?) == "ok"

              (file["declarations"]?.try(&.as_a?) || [] of JSON::Any).each do |declaration|
                native = declaration["kind"]?.try(&.as_s?) || next
                kind = Catalog.canonical_kind(native) || next
                file_name = declaration["file"]?.try(&.as_s?) || next
                name = declaration["name"]?.try(&.as_s?) || next
                qualified = declaration["qualified_name"]?.try(&.as_s?) || name
                identifier = Catalog.id(file_name, kind, qualified)
                next unless seen.add?(identifier)
                json.object do
                  json.field "id", identifier
                  json.field "name", name
                  json.field "kind", kind
                  json.field "file", file_name
                  if value = declaration["qualified_name"]?.try(&.as_s?)
                    json.field "qualified_name", value
                  else
                    json.field "qualified_name" { json.null }
                  end
                  if value = declaration["signature"]?.try(&.as_s?)
                    json.field "signature", value
                  else
                    json.field "signature" { json.null }
                  end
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
              end
            end
          end
        end
        json.field "contains", [] of String
      end
    end)
  end

  def files(data : JSON::Any) : Array(JSON::Any)
    data["files"]?.try(&.as_a?) || [] of JSON::Any
  end

  private def each_item(data : JSON::Any, & : JSON::Any ->)
    (data["items"]?.try(&.as_a?) || [] of JSON::Any).each { |item| yield item }
  end
end
