require "json"

require "./catalog"
require "./manifest"

# App-level ledger audit. It compares the configured ledger with one discovery
# pass and checks the reference paths; execution evidence stays with the
# engine's `check`/`complete` commands.
module Porting::App::Audit
  extend self

  # Reports ledger health. When `scope` is configured, only those source ids are
  # required to have rows; rows for other discovered symbols (vendored trees,
  # examples, generated code) are allowed and reported as warnings.
  def report(document : JSON::Any, items : Array(Manifest::Item), target_root : String, label : String,
             warnings : Array(String) = [] of String, scope : Array(String)? = nil) : JSON::Any
    errors = [] of String
    validate_schema(document, label, errors)
    rows = document["rows"]?.try(&.as_a?) || [] of JSON::Any
    kinds = declared_kinds(document, label, errors)

    ids = Set(String).new
    rows.each_with_index(1) do |row, position|
      validate_row(row, position, kinds, ids, target_root, errors)
    end

    scope_set = scope.try(&.to_set)
    tracked = items.select { |item| kinds.includes?(item.kind) && (scope_set.nil? || scope_set.try(&.includes?(item.id))) }
    discovered = tracked.map(&.id).to_set
    missing = (discovered - ids).to_a.sort
    scoped_ids = scope_set ? ids.select { |id| scope_set.try(&.includes?(id)) }.to_set : ids
    stale = (scoped_ids - discovered).to_a.sort
    missing.each { |id| errors << "missing row for discovered symbol: #{id}" }
    stale.each { |id| errors << "stale row; not in the tracked discovery set: #{id}" }

    if scope_set
      discovered_all = items.map(&.id).to_set
      scope_set.each do |id|
        errors << "scoped symbol not discovered: #{id}" unless discovered_all.includes?(id)
      end
      outside = (ids - scope_set).size
      warnings << "#{outside} ledger row(s) outside the configured scope" if outside > 0
    end

    JSON.parse(JSON.build do |json|
      json.object do
        json.field "ledger", label
        json.field "rows", rows.size
        json.field "discovered", discovered.size
        json.field "missing", missing
        json.field "stale", stale
        json.field "errors", errors
        json.field "warnings", warnings
        json.field "ok", errors.empty?
      end
    end)
  end

  private def self.validate_schema(document : JSON::Any, label : String, errors : Array(String)) : Nil
    unless document["schema_version"]?.try(&.as_i64?) == 1
      errors << "#{label}: schema_version must be 1"
    end
  end

  private def self.declared_kinds(document : JSON::Any, label : String, errors : Array(String)) : Set(String)
    kinds = Set(String).new
    if raw = document["kinds"]?
      if array = raw.as_a?
        array.each do |value|
          kind = value.as_s?
          next unless kind
          kinds << kind
          errors << "#{label}: unknown canonical kind #{kind.inspect}" unless Catalog::DEFAULT_KINDS.includes?(kind)
        end
      end
    end
    kinds.empty? ? Set.new(Catalog::DEFAULT_KINDS) : kinds
  end

  private def self.validate_row(row : JSON::Any, position : Int32, kinds : Set(String),
                                ids : Set(String), target_root : String, errors : Array(String)) : Nil
    id = row["id"]?.try(&.as_s?)
    if id.nil? || id.blank?
      errors << "row #{position}: missing id"
      return
    end
    errors << "duplicate source_id: #{id}" unless ids.add?(id)
    validate_subject(id, row, kinds, errors)
    status = validate_status(id, row, errors)
    validate_disposition(id, row, status, errors)
    validate_references(id, row, status, target_root, errors)
  end

  private def self.validate_subject(id : String, row : JSON::Any, kinds : Set(String), errors : Array(String)) : Nil
    subject = row["subject"]?.try(&.as_h?)
    kind = subject.try { |value| value["kind"]? }.try(&.as_s?)
    if kind.nil? || !Catalog::DEFAULT_KINDS.includes?(kind)
      errors << "#{id}: subject.kind #{kind.inspect} is not canonical"
    elsif !kinds.includes?(kind)
      errors << "#{id}: kind #{kind.inspect} is outside declared kinds"
    end
    parts = id.split("::", 3)
    if kind && parts.size >= 3 && parts[1] != kind
      errors << "#{id}: ID kind does not match subject.kind #{kind.inspect}"
    end
  end

  private def self.validate_status(id : String, row : JSON::Any, errors : Array(String)) : String?
    decision = row["decision"]?.try(&.as_h?)
    status = decision.try { |value| value["recorded_status"]? }.try(&.as_s?)
    errors << "#{id}: invalid status #{status.inspect}" unless status && Catalog::STATUSES.includes?(status)
    status
  end

  private def self.validate_disposition(id : String, row : JSON::Any, status : String?, errors : Array(String)) : Nil
    return unless status && Catalog::NON_WORK_STATUSES.includes?(status)

    decision = row["decision"]?.try(&.as_h?)
    notes = decision.try { |value| value["notes"]? }.try(&.as_s?)
    if notes.nil? || notes.blank?
      errors << "#{id}: notes required when status=#{status}"
    end
    return unless status == "intentional_divergence"

    references = row["references"]?.try(&.as_a?) || [] of JSON::Any
    documented = references.any? do |reference|
      reference["role"]?.try(&.as_s?) == "documentation" &&
        (locator = reference["locator"]?.try(&.as_s?)) && !locator.blank? && locator != "-"
    end
    errors << "#{id}: documentation reference required when status=intentional_divergence" unless documented
  end

  private def self.validate_references(id : String, row : JSON::Any, status : String?,
                                       target_root : String, errors : Array(String)) : Nil
    references = row["references"]?.try(&.as_a?) || [] of JSON::Any
    if status && status.in?("ported", "partial") && references.empty?
      errors << "#{id}: references required when status=#{status}"
    end
    references.each { |reference| validate_reference(id, reference, target_root, errors) }
  end

  private def self.validate_reference(id : String, reference : JSON::Any,
                                      target_root : String, errors : Array(String)) : Nil
    role = reference["role"]?.try(&.as_s?)
    locator = reference["locator"]?.try(&.as_s?)
    scheme = reference["scheme"]?.try(&.as_s?)
    if role.nil? || role.blank? || locator.nil? || scheme.nil? || scheme.blank?
      errors << "#{id}: reference missing role, locator or scheme"
      return
    end
    if role == "target_symbol" && usable_locator?(locator)
      return
    end
    if !role.in?("implementation", "test", "documentation") || scheme != "path" || !usable_locator?(locator)
      errors << "#{id}: reference must name an implementation, test or documentation path"
      return
    end

    validate_path(id, locator, target_root, errors)
  end

  private def self.usable_locator?(locator : String) : Bool
    !locator.blank? && locator != "-"
  end

  private def self.validate_path(id : String, locator : String, target_root : String, errors : Array(String)) : Nil
    resolved = File.expand_path(locator, target_root)
    unless within_root?(resolved, target_root)
      errors << "#{id}: reference escapes target root: #{locator}"
      return
    end
    unless File.file?(resolved)
      errors << "#{id}: reference does not exist or is not a file: #{locator}"
      return
    end
    actual = File.realpath(resolved)
    root = File.realpath(target_root)
    unless within_root?(actual, root)
      errors << "#{id}: reference escapes target root through a symlink: #{locator}"
    end
  end

  private def self.within_root?(path : String, root : String) : Bool
    relative = Path[path].relative_to?(Path[root])
    return false unless relative

    logical = relative.to_posix(mappings: false).to_s
    logical != ".." && !logical.starts_with?("../")
  end
end
