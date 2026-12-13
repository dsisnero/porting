require "json"

require "./catalog"

# Turns a reconciliation report into a porting worklist. Unlike `plan`, it does
# not need completion assessments; it prioritizes the structural gaps.
module Porting::App::Worklist
  extend self

  record Unit, id : String, priority : Int32, mapping_status : String,
    target_id : String?, recorded_status : String?, reasons : Array(String)

  # Structural gaps, code first. Test and namespace rows are inventory work,
  # not port units, so they are only listed when explicitly requested.
  CODE_EXCLUDED_KINDS = Set{"test", "namespace"}

  def units(report : JSON::Any, inventory : JSON::Any, include_ported : Bool = false,
            include_tests : Bool = false, include_untracked : Bool = false) : Array(Unit)
    recorded = recorded_statuses(inventory)
    result = [] of Unit
    mappings(report).each do |mapping|
      id = mapping["source_id"]?.try(&.as_s?) || next
      unless include_tests
        kind = id.split("::", 3)[1]?
        next if kind && CODE_EXCLUDED_KINDS.includes?(kind)
      end
      # The ledger is the curated set; a symbol the store does not track is a
      # discovery detail, not a port unit.
      next unless include_untracked || recorded.has_key?(id)
      status = mapping["status"]?.try(&.as_s?) || "unknown"
      target = mapping["target_id"]?.try(&.as_s?)
      state = recorded[id]?
      outcome = priority_for(status, state, include_ported) || next
      result << Unit.new(id, outcome[0], status, target, state, outcome[1])
    end
    result.sort_by! { |unit| {unit.priority, unit.id} }
  end

  private def self.mappings(report : JSON::Any) : Array(JSON::Any)
    report["mappings"]?.try(&.as_a?) || [] of JSON::Any
  end

  private def self.recorded_statuses(inventory : JSON::Any) : Hash(String, String)
    result = {} of String => String
    (inventory["rows"]?.try(&.as_a?) || [] of JSON::Any).each do |row|
      id = row["id"]?.try(&.as_s?) || next
      status = row["decision"]?.try(&.as_h?).try { |decision| decision["recorded_status"]? }.try(&.as_s?)
      result[id] = status if status
    end
    result
  end

  private def self.priority_for(status : String, state : String?, include_ported : Bool) : Tuple(Int32, Array(String))?
    case status
    when "unmapped_source" then unmapped_priority(state)
    when "ambiguous"       then ambiguous_priority(state)
    when "matched"         then matched_priority(state, include_ported)
    else                        {5, ["mapping #{status}"]}
    end
  end

  private def self.unmapped_priority(state : String?) : Tuple(Int32, Array(String))
    case state
    when "ported"  then {6, ["unmapped but recorded ported; verify or rename"]}
    when "partial" then {3, ["unmapped and recorded partial"]}
    else                {0, ["no target match"]}
    end
  end

  private def self.ambiguous_priority(state : String?) : Tuple(Int32, Array(String))
    state == "ported" ? {7, ["ambiguous but recorded ported"]} : {1, ["ambiguous target match"]}
  end

  private def self.matched_priority(state : String?, include_ported : Bool) : Tuple(Int32, Array(String))?
    case state
    when "missing"     then {2, ["matched target is still missing"]}
    when "in_progress" then {2, ["recorded in progress"]}
    when "partial"     then {3, ["recorded partial"]}
    when "ported"
      include_ported ? {9, ["recorded ported"]} : nil
    else
      {2, ["no recorded status"]}
    end
  end
end
