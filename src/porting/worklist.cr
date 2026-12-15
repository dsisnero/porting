require "json"

require "./catalog"

# Turns a reconciliation report into a porting worklist. Unlike `plan`, it does
# not need completion assessments; it prioritizes the structural gaps.
module Porting::App::Worklist
  extend self

  record Unit, id : String, priority : Int32, mapping_status : String,
    target_id : String?, recorded_status : String?, reasons : Array(String)

  private record Mapping, source_id : String, status : String, target_id : String?

  # Structural gaps, code first. Test and namespace rows are inventory work,
  # not port units, so they are only listed when explicitly requested.
  CODE_EXCLUDED_KINDS = Set{"test", "namespace"}

  def units(report : JSON::Any, inventory : JSON::Any, include_ported : Bool = false,
            include_tests : Bool = false, include_untracked : Bool = false) : Array(Unit)
    recorded = recorded_statuses(inventory)
    result = [] of Unit
    mappings(report).each do |mapping|
      id = mapping.source_id
      unless include_tests
        kind = id.split("::", 3)[1]?
        next if kind && CODE_EXCLUDED_KINDS.includes?(kind)
      end
      # The ledger is the curated set; a symbol the store does not track is a
      # discovery detail, not a port unit.
      next unless include_untracked || recorded.has_key?(id)
      state = recorded[id]?
      outcome = priority_for(mapping.status, state, include_ported) || next
      result << Unit.new(id, outcome[0], mapping.status, mapping.target_id, state, outcome[1])
    end
    result.sort_by! { |unit| {unit.priority, unit.id} }
  end

  private def self.mappings(report : JSON::Any) : Array(Mapping)
    fields = report.as_h? || invalid_report("Expected a reconciliation report object")
    if fields.has_key?("command") || fields.has_key?("result")
      fields = reconciliation_result(fields)
    end
    status = fields["status"]?.try(&.as_s?)
    invalid_report("Expected an analyzed or partial reconciliation report") unless status.in?("analyzed", "partial")

    rows = fields["mappings"]?.try(&.as_a?) || invalid_report("Reconciliation report is missing its mappings array")
    rows.map_with_index { |row, index| mapping(row, index) }
  end

  private def self.reconciliation_result(fields : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
    unless fields["command"]?.try(&.as_s?) == "reconcile" && fields["version"]?.try(&.as_i?) == Porting::CLI::VERSION
      invalid_report("Expected a version #{Porting::CLI::VERSION} reconcile result envelope")
    end
    fields["result"]?.try(&.as_h?) || invalid_report("Reconcile envelope is missing its result object")
  end

  private def self.mapping(row : JSON::Any, index : Int32) : Mapping
    entry = row.as_h? || invalid_report("mappings[#{index}] must be an object")
    source = entry["source_id"]?.try(&.as_s?)
    invalid_report("mappings[#{index}].source_id must be a nonempty string") if source.nil? || source.blank?
    status = entry["status"]?.try(&.as_s?)
    unless status && Porting::Reconciliation::STATUSES.includes?(status)
      invalid_report("mappings[#{index}].status is not a known mapping status")
    end
    Mapping.new(source, status, target_id(entry["target_id"]?, status, index))
  end

  private def self.target_id(raw : JSON::Any?, status : String, index : Int32) : String?
    if raw.nil? || raw.raw.nil?
      invalid_report("mappings[#{index}].target_id is required for a match") if status == "matched"
      return nil
    end

    target = raw.as_s?
    invalid_report("mappings[#{index}].target_id must be a nonempty string or null") if target.nil? || target.blank?
    target
  end

  private def self.invalid_report(message : String) : NoReturn
    raise Porting::CLI::CommandError.new("invalid_report", message, 2)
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
    return nil if state && Catalog::NON_WORK_STATUSES.includes?(state)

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
