require "json"

require "./catalog"

# Compares two source-declaration snapshots and joins the result with the
# ledger, so a vendor bump reports the concrete work it creates:
#
# - `changed`: a tracked declaration's signature changed; a `ported`/`partial`
#   row needs the change ported and re-verified.
# - `retired`: the declaration is gone upstream; the ledger row should be
#   retired through migration.
# - `added`: discovery found a declaration the ledger does not track; the scope
#   owner decides whether it becomes a row.
#
# The report is read-only. Apply ledger changes with `refresh`/`migrate` or
# `update`/`complete`; port behavior in `src/`.
module Porting::App::VendorReport
  extend self

  record Unit, id : String, change : String, priority : Int32,
    recorded_status : String?, kind : String?,
    old_signature : String?, new_signature : String?, reasons : Array(String)

  private record Entity, id : String, kind : String, name : String, signature : String

  CODE_EXCLUDED_KINDS = Set{"test", "namespace"}

  def report(old_snapshot : JSON::Any, new_snapshot : JSON::Any, inventory : JSON::Any,
             include_tests : Bool = false) : JSON::Any
    old_entities = entities(old_snapshot, "old")
    new_entities = entities(new_snapshot, "new")
    recorded = recorded_statuses(inventory)

    units = [] of Unit
    unchanged = 0
    changed = 0
    retired = 0
    added = 0

    old_entities.each do |id, previous|
      current = new_entities[id]?
      unless state = recorded[id]?
        next
      end

      if current.nil?
        retired += 1
        units << Unit.new(id, "retired", priority_for("retired", state), state, previous.kind,
          previous.signature, nil, ["upstream declaration removed"])
      elsif current == previous
        unchanged += 1
      else
        changed += 1
        reasons = [] of String
        reasons << "signature changed" unless current.signature == previous.signature
        reasons << "kind changed" unless current.kind == previous.kind
        reasons << "name changed" unless current.name == previous.name
        units << Unit.new(id, "changed", priority_for("changed", state), state, current.kind,
          previous.signature, current.signature, reasons)
      end
    end

    new_entities.each do |id, current|
      next if old_entities.has_key?(id)
      next if !include_tests && CODE_EXCLUDED_KINDS.includes?(current.kind)

      added += 1
      units << Unit.new(id, "added", 3, recorded[id]?, current.kind, nil, current.signature,
        ["new upstream declaration outside the ledger"])
    end

    units.sort_by! { |unit| {unit.priority, unit.id} }
    summary = {
      "tracked"   => recorded.size,
      "compared"  => old_entities.size,
      "unchanged" => unchanged,
      "changed"   => changed,
      "retired"   => retired,
      "added"     => added,
    }
    JSON.parse(JSON.build do |json|
      json.object do
        summary.each { |key, value| json.field(key, value) }
        json.field "units" do
          json.array do
            units.each do |unit|
              json.object do
                json.field "id", unit.id
                json.field "change", unit.change
                json.field "priority", unit.priority
                json.field "recorded_status", unit.recorded_status
                json.field "kind", unit.kind
                json.field "old_signature", unit.old_signature
                json.field "new_signature", unit.new_signature
                json.field "reasons", unit.reasons
              end
            end
          end
        end
      end
    end)
  end

  private def self.priority_for(change : String, state : String) : Int32
    case change
    when "changed"
      case state
      when "ported"  then 0
      when "partial" then 1
      else                2
      end
    else # retired
      state == "ported" ? 2 : 4
    end
  end

  private def self.entities(snapshot : JSON::Any, label : String) : Hash(String, Entity)
    fields = snapshot.as_h? || invalid_snapshot("#{label} snapshot must be an object")
    if fields.has_key?("result")
      fields = fields["result"]?.try(&.as_h?) || invalid_snapshot("#{label} snapshot envelope has no result")
    end
    rows = fields["entities"]?.try(&.as_a?) ||
           invalid_snapshot("#{label} snapshot is missing its entities array")
    result = {} of String => Entity
    rows.each_with_index do |row, index|
      entry = row.as_h? || invalid_snapshot("#{label} entities[#{index}] must be an object")
      id = entry["id"]?.try(&.as_s?)
      invalid_snapshot("#{label} entities[#{index}].id must be a nonempty string") if id.nil? || id.blank?
      result[id] = Entity.new(
        id,
        entry["kind"]?.try(&.as_s?) || "",
        entry["name"]?.try(&.as_s?) || "",
        entry["signature"]?.try(&.as_s?) || "",
      )
    end
    result
  end

  private def self.recorded_statuses(inventory : JSON::Any) : Hash(String, String)
    result = {} of String => String
    (inventory["rows"]?.try(&.as_a?) || [] of JSON::Any).each do |row|
      id = row["id"]?.try(&.as_s?) || next
      status = row["decision"]?.try(&.as_h?).try { |decision| decision["recorded_status"]? }.try(&.as_s?)
      result[id] = status || "missing"
    end
    result
  end

  private def self.invalid_snapshot(message : String) : NoReturn
    raise Porting::CLI::CommandError.new("invalid_snapshot", message, 2)
  end
end
