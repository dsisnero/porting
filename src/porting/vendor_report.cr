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
    old_signature : String?, new_signature : String?, reasons : Array(String),
    old_id : String? = nil, in_scope : Bool = true,
    old_content_sha256 : String? = nil, new_content_sha256 : String? = nil

  private record Entity, id : String, kind : String, name : String, signature : String,
    content_sha256 : String? = nil

  CODE_EXCLUDED_KINDS = Set{"test", "namespace"}

  def report(old_snapshot : JSON::Any, new_snapshot : JSON::Any, inventory : JSON::Any,
             include_tests : Bool = false, include_untracked : Bool = false) : JSON::Any
    old_entities = entities(old_snapshot, "old")
    new_entities = entities(new_snapshot, "new")
    recorded = recorded_statuses(inventory)
    tracked_roots = tracked_path_roots(inventory)

    units, unchanged, missing = classify_existing(old_entities, new_entities, recorded)
    additions = new_entities.reject { |id, _| old_entities.has_key?(id) }.to_a
    pairs = pair_moves(missing, additions)
    paired_old = pairs.map(&.[0]).to_set
    paired_new = pairs.map(&.[2]).to_set

    pairs.each do |old_id, old_entity, new_id, new_entity|
      units << moved_unit(old_id, old_entity, new_id, new_entity, recorded[old_id])
    end
    missing.each do |id, previous|
      units << retired_unit(id, previous, recorded[id]) unless paired_old.includes?(id)
    end
    outside_scope = 0
    additions.each do |id, current|
      next if paired_new.includes?(id)
      next if !include_tests && CODE_EXCLUDED_KINDS.includes?(current.kind)

      in_scope = tracked_roots.empty? || tracked_roots.includes?(id.split("::", 2).first.split("/").first)
      unless in_scope || include_untracked
        outside_scope += 1
        next
      end
      units << added_unit(id, current, recorded[id]?, in_scope)
    end

    units.sort_by! { |unit| {unit.priority, unit.id} }
    summary = {
      "tracked"             => recorded.size,
      "compared"            => old_entities.size,
      "unchanged"           => unchanged,
      "changed"             => units.count { |unit| unit.change == "changed" },
      "moved"               => pairs.size,
      "retired"             => units.count { |unit| unit.change == "retired" },
      "added"               => units.count { |unit| unit.change == "added" },
      "added_outside_scope" => outside_scope,
      "tracked_path_roots"  => tracked_roots.to_a.sort,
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
                json.field "old_id", unit.old_id
                json.field "in_scope", unit.in_scope
                json.field "old_content_sha256", unit.old_content_sha256
                json.field "new_content_sha256", unit.new_content_sha256
                json.field "reasons", unit.reasons
              end
            end
          end
        end
      end
    end)
  end

  private def self.classify_existing(old_entities : Hash(String, Entity), new_entities : Hash(String, Entity),
                                     recorded : Hash(String, String)) : {Array(Unit), Int32, Array({String, Entity})}
    units = [] of Unit
    unchanged = 0
    missing = [] of {String, Entity}
    old_entities.each do |id, previous|
      current = new_entities[id]?
      unless state = recorded[id]?
        next
      end
      if current.nil?
        missing << {id, previous}
      elsif current == previous
        unchanged += 1
      else
        units << changed_unit(id, previous, current, state)
      end
    end
    {units, unchanged, missing}
  end

  private def self.changed_unit(id : String, previous : Entity, current : Entity, state : String) : Unit
    reasons = [] of String
    reasons << "signature changed" unless current.signature == previous.signature
    reasons << "content changed" if content_changed?(previous, current)
    reasons << "kind changed" unless current.kind == previous.kind
    reasons << "name changed" unless current.name == previous.name
    Unit.new(id, "changed", priority_for("changed", state), state, current.kind,
      previous.signature, current.signature, reasons, nil, true,
      previous.content_sha256, current.content_sha256)
  end

  private def self.moved_unit(old_id : String, previous : Entity, new_id : String, current : Entity,
                              state : String?) : Unit
    reasons = [] of String
    reasons << "signature changed" unless previous.signature == current.signature
    reasons << "content changed" if content_changed?(previous, current)
    reasons << "declaration moved upstream"
    Unit.new(new_id, "moved", priority_for("moved", state), state, current.kind,
      previous.signature, current.signature, reasons, old_id, true,
      previous.content_sha256, current.content_sha256)
  end

  private def self.retired_unit(id : String, previous : Entity, state : String?) : Unit
    Unit.new(id, "retired", priority_for("retired", state), state, previous.kind,
      previous.signature, nil, ["upstream declaration removed"], nil, true, previous.content_sha256)
  end

  private def self.added_unit(id : String, current : Entity, state : String?, in_scope : Bool) : Unit
    Unit.new(id, "added", 3, state, current.kind, nil, current.signature,
      ["new upstream declaration outside the ledger"], nil, in_scope, nil, current.content_sha256)
  end

  private def self.content_changed?(previous : Entity, current : Entity) : Bool
    old_sha = previous.content_sha256
    new_sha = current.content_sha256
    !old_sha.nil? && !new_sha.nil? && old_sha != new_sha
  end

  private def self.tracked_path_roots(inventory : JSON::Any) : Set(String)
    roots = Set(String).new
    (inventory["rows"]?.try(&.as_a?) || [] of JSON::Any).each do |row|
      id = row["id"]?.try(&.as_s?) || next
      root = id.split("::", 2).first.split("/").first
      roots << root unless root.blank?
    end
    roots
  end

  private def self.priority_for(change : String, state : String?) : Int32
    case change
    when "changed"
      case state
      when "ported"  then 0
      when "partial" then 1
      else                2
      end
    when "moved"
      state == "ported" ? 1 : 2
    else # retired
      state == "ported" ? 2 : 4
    end
  end

  # Pair a retirement with an addition of the same kind and name when the
  # pairing is unambiguous in both directions.
  private def self.pair_moves(missing : Array({String, Entity}),
                              added : Array({String, Entity})) : Array({String, Entity, String, Entity})
    old_by_name = {} of {String, String} => Array({String, Entity})
    missing.each { |id, entity| (old_by_name[{entity.kind, entity.name}] ||= [] of {String, Entity}) << {id, entity} }
    new_by_name = {} of {String, String} => Array({String, Entity})
    added.each { |id, entity| (new_by_name[{entity.kind, entity.name}] ||= [] of {String, Entity}) << {id, entity} }

    pairs = [] of {String, Entity, String, Entity}
    old_by_name.each do |key, previous|
      targets = new_by_name[key]?
      next unless targets && previous.size == 1 && targets.size == 1

      old_id, old_entity = previous.first
      new_id, new_entity = targets.first
      pairs << {old_id, old_entity, new_id, new_entity}
    end
    pairs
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
        entry["content_sha256"]?.try(&.as_s?),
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
