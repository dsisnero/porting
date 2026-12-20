require "json"

require "./catalog"

# Joins a vendor-bump `stale-completion.json` with the live ledger and the
# configured verification/policy data, so changed declarations become
# actionable, code-first re-verification work.
module Porting::App::StaleReport
  extend self

  private record Row, id : String, kind : String?, priority : Int32,
    recorded_status : String?, old_signature : String?, new_signature : String?,
    old_content_sha256 : String?, new_content_sha256 : String?,
    old_id : String?, reasons : Array(String), references : Array(JSON::Any),
    ledger_row : JSON::Any?, policy_configured : Bool, verification_configured : Bool,
    evidence : String?

  private record Context, ledger : Hash(String, JSON::Any), policies : Set(String),
    verification_configured : Bool, profile_id : String?, certificates : Hash(String, String)

  def report(document : JSON::Any, inventory : JSON::Any, workflow : JSON::Any?,
             certificates : Hash(String, String) = {} of String => String) : JSON::Any
    rows = parse_rows(document)
    context = context(inventory, workflow, certificates)
    units = rows.map { |entry| build_row(entry, context) }
    units.sort_by! { |unit| {unit.priority, unit.id} }
    summary(units, context)
  end

  private def self.context(inventory : JSON::Any, workflow : JSON::Any?,
                           certificates : Hash(String, String)) : Context
    verification = workflow.try(&.["verification"]?)
    profile_id = verification.try(&.as_h?).try(&.["profile"]?).try(&.as_h?).try(&.["id"]?).try(&.as_s?)
    Context.new(ledger_rows(inventory), policy_ids(workflow),
      !verification.nil? && !verification.raw.nil?, profile_id, certificates)
  end

  private def self.build_row(entry : Hash(String, JSON::Any), context : Context) : Row
    id = entry["id"].as_s
    ledger_row = context.ledger[id]?
    recorded_status = ledger_status(ledger_row) || entry["recorded_status"]?.try(&.as_s?)
    references = if ledger_row
                   ledger_row["references"]?.try(&.as_a?) || [] of JSON::Any
                 else
                   entry["references"]?.try(&.as_a?) || [] of JSON::Any
                 end
    kind = entry["kind"]?.try(&.as_s?) || subject_kind(ledger_row) || id.split("::", 3)[1]?
    priority = entry["priority"]?.try(&.as_i?) || priority_for(recorded_status)
    reasons = entry["reasons"]?.try(&.as_a?).try { |values| values.compact_map(&.as_s?) } || [] of String
    Row.new(id, kind, priority, recorded_status,
      entry["old_signature"]?.try(&.as_s?), entry["new_signature"]?.try(&.as_s?),
      entry["old_content_sha256"]?.try(&.as_s?), entry["new_content_sha256"]?.try(&.as_s?),
      entry["old_id"]?.try(&.as_s?), reasons, references,
      ledger_row, context.policies.includes?(id), context.verification_configured,
      context.certificates[id]?)
  end

  private def self.ledger_status(ledger_row : JSON::Any?) : String?
    ledger_row.try { |item| item["decision"]?.try(&.as_h?).try(&.["recorded_status"]?).try(&.as_s?) }
  end

  private def self.subject_kind(ledger_row : JSON::Any?) : String?
    ledger_row.try { |item| item["subject"]?.try(&.as_h?).try(&.["kind"]?).try(&.as_s?) }
  end

  private def self.summary(units : Array(Row), context : Context) : JSON::Any
    pending = units.count { |unit| state(unit) == "pending" }
    certified = units.count { |unit| state(unit) == "certified" }
    missing_policies = units.count { |unit| state(unit) == "pending" && !unit.policy_configured }
    JSON.parse(JSON.build do |json|
      json.object do
        json.field "count", units.size
        json.field "pending", pending
        json.field "certified", certified
        json.field "verification_configured", context.verification_configured
        json.field "verification_profile", context.profile_id
        json.field "policies_configured", context.policies.size
        json.field "missing_policies", missing_policies
        json.field "by_priority" { counts_by_priority(units, json) }
        json.field "by_kind" { counts_by_kind(units, json) }
        json.field "rows" do
          json.array { units.each { |unit| write_row(unit, json) } }
        end
      end
    end)
  end

  private def self.counts_by_priority(units : Array(Row), json : JSON::Builder) : Nil
    counts = {} of Int32 => Int32
    units.each { |unit| counts[unit.priority] = (counts[unit.priority]? || 0) + 1 }
    json.object do
      counts.to_a.sort_by(&.[0]).each { |priority, count| json.field(priority.to_s, count) }
    end
  end

  private def self.counts_by_kind(units : Array(Row), json : JSON::Builder) : Nil
    counts = {} of String => Int32
    units.each do |unit|
      kind = unit.kind || "unknown"
      counts[kind] = (counts[kind]? || 0) + 1
    end
    json.object do
      counts.to_a.sort_by(&.[0]).each { |kind, count| json.field(kind, count) }
    end
  end

  private def self.write_row(unit : Row, json : JSON::Builder) : Nil
    json.object do
      json.field "id", unit.id
      json.field "kind", unit.kind
      json.field "priority", unit.priority
      json.field "state", state(unit)
      json.field "in_ledger", !unit.ledger_row.nil?
      json.field "recorded_status", unit.recorded_status
      json.field "old_signature", unit.old_signature
      json.field "new_signature", unit.new_signature
      json.field "old_content_sha256", unit.old_content_sha256
      json.field "new_content_sha256", unit.new_content_sha256
      json.field "old_id", unit.old_id
      json.field "reasons", unit.reasons
      json.field "references", unit.references
      json.field "verification_configured", unit.verification_configured
      json.field "policy_configured", unit.policy_configured
      json.field "certified", state(unit) == "certified"
      json.field "evidence_sha256", unit.evidence
      json.field "actions", actions(unit)
    end
  end

  private def self.state(unit : Row) : String
    return "missing_from_ledger" unless unit.ledger_row

    status = unit.recorded_status
    return "non_work" if status && Catalog::NON_WORK_STATUSES.includes?(status)
    return "certified" if unit.evidence

    "pending"
  end

  private def self.actions(unit : Row) : Array(String)
    result = [] of String
    case state(unit)
    when "pending"
      result << "port-and-reverify"
      result << "configure-verification" unless unit.verification_configured
      result << "configure-policy" unless unit.policy_configured
    when "missing_from_ledger"
      result << "resolve-ledger-identity"
    end
    result
  end

  private def self.priority_for(status : String?) : Int32
    case status
    when "ported"  then 0
    when "partial" then 1
    else                2
    end
  end

  private def self.parse_rows(document : JSON::Any) : Array(Hash(String, JSON::Any))
    fields = document.as_h? || invalid_stale("Expected a stale-completion object")
    rows = fields["rows"]?.try(&.as_a?) || invalid_stale("stale-completion is missing its rows array")
    rows.map_with_index { |row, index| parse_row(row, index) }
  end

  private def self.parse_row(row : JSON::Any, index : Int32) : Hash(String, JSON::Any)
    entry = row.as_h? || invalid_stale("stale-completion rows[#{index}] must be an object")
    id = entry["id"]?.try(&.as_s?)
    invalid_stale("stale-completion rows[#{index}].id must be a nonempty string") if id.nil? || id.blank?
    validate_optional_string(entry, "recorded_status", index)
    validate_optional_string(entry, "kind", index)
    validate_optional_string(entry, "old_signature", index)
    validate_optional_string(entry, "new_signature", index)
    validate_optional_string(entry, "old_content_sha256", index)
    validate_optional_string(entry, "new_content_sha256", index)
    validate_optional_string(entry, "old_id", index)
    validate_reasons(entry, index)
    validate_references(entry, index)
    entry
  end

  private def self.validate_optional_string(entry : Hash(String, JSON::Any), key : String, index : Int32) : Nil
    value = entry[key]?
    return if value.nil? || value.raw.nil? || value.as_s?

    invalid_stale("stale-completion rows[#{index}].#{key} must be a string")
  end

  private def self.validate_reasons(entry : Hash(String, JSON::Any), index : Int32) : Nil
    value = entry["reasons"]?
    return if value.nil? || value.raw.nil?

    reasons = value.as_a? || invalid_stale("stale-completion rows[#{index}].reasons must be an array of strings")
    unless reasons.all?(&.as_s?)
      invalid_stale("stale-completion rows[#{index}].reasons must be an array of strings")
    end
  end

  private def self.validate_references(entry : Hash(String, JSON::Any), index : Int32) : Nil
    value = entry["references"]?
    return if value.nil? || value.raw.nil?

    unless value.as_a?
      invalid_stale("stale-completion rows[#{index}].references must be an array")
    end
  end

  private def self.ledger_rows(inventory : JSON::Any) : Hash(String, JSON::Any)
    result = {} of String => JSON::Any
    (inventory["rows"]?.try(&.as_a?) || [] of JSON::Any).each do |row|
      id = row["id"]?.try(&.as_s?) || next
      result[id] = row
    end
    result
  end

  private def self.policy_ids(workflow : JSON::Any?) : Set(String)
    result = Set(String).new
    if raw = workflow.try(&.["policies"]?).try(&.as_a?)
      raw.each do |entry|
        id = entry.as_h?.try(&.["id"]?).try(&.as_s?)
        result << id if id && !id.blank?
      end
    end
    result
  end

  private def self.invalid_stale(message : String) : NoReturn
    raise Porting::CLI::CommandError.new("invalid_stale", message, 2)
  end
end
