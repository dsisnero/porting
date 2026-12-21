require "json"

require "./catalog"
require "./import_map"
require "./import_report"

# Import decisions from an existing curated ledger into a generated baseline.
#
# This is a one-time adoption step: the baseline supplies the canonical IDs and
# kinds, and the TSV supplies status, references and notes. It intentionally
# does not validate references; `audit` owns that and will surface stale paths.
#
# Legacy ledgers disagree with the current vocabulary in ways that used to
# require hand editing: unknown legacy status names, repo-root relative
# references, directory references, and comment preambles before the header.
# `--status-map`, `--ref-prefix`, `--expand-dir-refs` and header detection
# after comments cover those without touching the old file.
module Porting::App::LedgerImport
  extend self

  private record Resolution, target : JSON::Any? = nil, basis : String? = nil,
    reason : String? = nil, candidates : Array(String) = [] of String do
    def target_id : String?
      target.try(&.["id"].as_s)
    end
  end

  private record PlannedRow, position : Int32, fields : Array(String), source_id : String,
    source_status : String?, status : String?, resolution : Resolution,
    error : String? = nil

  private record Columns, status : Int32, notes : Int32?, refs : Int32?, test_refs : Int32?,
    doc_refs : Int32?, path : Int32?, symbol : Int32?, id : Int32?, kind : Int32?, owner : Int32?,
    headers : Array(String)

  private record Candidate, row : JSON::Any, kind : String, owner : String?
  private alias NameIndex = Hash(Tuple(String, String), Array(Candidate))
  private alias SuffixIndex = Hash(Tuple(String, String), Array(Candidate))

  def run(baseline_path : String, tsv_path : String, out_path : String, dry_run : Bool,
          source_map : Hash(String, String) = {} of String => String,
          status_map : Hash(String, String) = {} of String => String,
          ref_prefix : String? = nil,
          expand_dir_refs : Bool = false,
          target_root : String? = nil,
          import_map : Hash(String, String) = {} of String => String,
          require_complete : Bool = false,
          report_path : String? = nil, config_sha256 : String? = nil) : Summary
    baseline_content = File.read(baseline_path)
    ledger_content = File.read(tsv_path)
    document, rows = read_baseline(baseline_content)
    by_id, by_name, by_suffix = index_rows(rows)
    includes, excludes = scope_paths(document)
    import_map.each_value do |target|
      ImportMap.invalid("Destination is not an exact baseline ID: #{target.inspect}") unless by_id.has_key?(target)
    end
    columns, data = parse_tsv(tsv_path, ledger_content)
    plans = data.map_with_index(1) do |fields, position|
      plan_row(fields, position, columns, by_id, by_name, by_suffix, status_map, import_map)
    end
    target_counts = plans.compact_map(&.resolution.target_id).tally
    reports = plans.map { |plan| row_report(plan, target_counts, columns) }
    reports.zip(plans).each do |report, plan|
      next unless report.outcome == "updated"
      target = plan.resolution.target || raise "Updated import row has no destination"
      status = plan.status || raise "Updated import row has no status"
      target.as_h["decision"] = JSON.parse(decision_for(plan.fields, columns, status).to_json)
      references = references_for(plan.fields, columns, target, status, source_map,
        ref_prefix, expand_dir_refs, target_root)
      target.as_h["references"] = JSON.parse(references.to_json)
    end
    provenance = JSON.parse({
      baseline: {path: baseline_path, sha256: Digest::SHA256.hexdigest(baseline_content)},
      ledger: {path: tsv_path, sha256: Digest::SHA256.hexdigest(ledger_content)},
      import_map: import_map, status_map: status_map, source_map: source_map,
      ref_prefix: ref_prefix, expand_dir_refs: expand_dir_refs, target_root: target_root,
    }.to_json)
    summary = summarize(out_path, rows.size, plans, reports, import_map, includes, excludes,
      columns.headers, provenance)
    summary.write_report(report_path, config_sha256) if report_path
    if require_complete && !summary.migration_complete?
      raise Porting::CLI::CommandError.new("import_incomplete",
        "Not every legacy row could be transferred; inspect mapping_report before publishing", 1,
        details: summary.result)
    end
    unless dry_run
      Dir.mkdir_p(File.dirname(out_path))
      File.write(out_path, document.to_pretty_json + "\n")
    end
    summary
  end

  private def self.plan_row(fields : Array(String), position : Int32, columns : Columns,
                            by_id : Hash(String, JSON::Any), by_name : NameIndex, by_suffix : SuffixIndex,
                            status_map : Hash(String, String), import_map : Hash(String, String)) : PlannedRow
    identifier = value_at(fields, columns.id) || "row #{position}"
    if fields.size <= columns.status
      return PlannedRow.new(position, fields, identifier, nil, nil, Resolution.new, "invalid_row")
    end
    source_status = fields[columns.status].strip
    status = status_map[source_status]? || source_status
    resolution = if destination = import_map[identifier]?
                   Resolution.new(by_id[destination], "import_map")
                 else
                   match_row(fields, position, columns, by_id, by_name, by_suffix)
                 end
    error = Catalog::STATUSES.includes?(status) ? nil : "invalid_status"
    PlannedRow.new(position, fields, identifier, source_status, status, resolution, error)
  end

  private def self.row_report(plan : PlannedRow, target_counts : Hash(String, Int32), columns : Columns) : RowReport
    target = plan.resolution.target_id
    outcome, reason = if error = plan.error
                        {error, error == "invalid_row" ? "missing_status_column" : "unsupported_status"}
                      elsif target.nil?
                        {"unmatched", plan.resolution.reason}
                      elsif target_counts[target] > 1
                        {"conflict", "multiple_legacy_rows"}
                      else
                        {"updated", nil}
                      end
    RowReport.new(plan.position, plan.source_id, plan.source_status, target,
      plan.resolution.basis, outcome, reason, plan.resolution.candidates,
      value_at(plan.fields, columns.notes), parse_references(plan.fields, columns), plan.fields)
  end

  private def self.summarize(output : String, count : Int32, plans : Array(PlannedRow),
                             reports : Array(RowReport), import_map : Hash(String, String),
                             includes : Array(String), excludes : Array(String),
                             headers : Array(String), provenance : JSON::Any) : Summary
    unmatched = reports.select { |entry| entry.outcome == "unmatched" }.map(&.source_id)
    outside, drift = unmatched.partition { |id| !in_scope?(ledger_path(id), includes, excludes) }
    suggested = outside.map { |id| suggest_include(ledger_path(id)) }.uniq!.sort!
    statuses = Hash(String, Int32).new(0)
    plans.zip(reports).each do |plan, report|
      if report.outcome == "updated" && plan.source_status != plan.status
        statuses["#{plan.source_status}->#{plan.status}"] += 1
      end
    end
    invalid_status = reports.select { |entry| entry.outcome == "invalid_status" }.map do |entry|
      "#{entry.target_id || entry.source_id}: #{entry.source_status}"
    end
    invalid_rows = reports.select { |entry| entry.outcome == "invalid_row" }
      .map { |entry| "row #{entry.row}: fewer columns than the status column" }
    used = reports.select { |entry| entry.match_basis == "import_map" }.map(&.source_id).to_set
    Summary.new(output, count, plans.count { |plan| !plan.resolution.target.nil? },
      reports.count { |entry| entry.outcome == "updated" }, unmatched, outside, drift, suggested,
      statuses, invalid_status, invalid_rows, reports, import_map.keys.reject { |key| used.includes?(key) }.sort!,
      headers, provenance)
  end

  private def self.decision_for(fields : Array(String), columns : Columns, status : String) : Hash(String, String)
    decision = {"recorded_status" => status}
    if notes_column = columns.notes
      notes = fields[notes_column]?.try(&.strip)
      decision["notes"] = notes if notes && !notes.empty? && notes != "-"
    end
    decision
  end

  private def self.references_for(fields : Array(String), columns : Columns, row : JSON::Any,
                                  status : String, source_map : Hash(String, String),
                                  ref_prefix : String?, expand_dir_refs : Bool,
                                  target_root : String?) : Array(Hash(String, String))
    references = parse_references(fields, columns)
      .flat_map { |reference| split_id_reference(reference) }
      .map { |reference| rewrite_locator(reference, ref_prefix) }
      .flat_map { |reference| expand_reference(reference, expand_dir_refs, target_root) }
    references.uniq!
    return references unless references.empty? && status.in?("ported", "partial")
    source_file = row["id"].as_s.split("::", 2).first
    if target = source_map[source_file]?
      references << {"role" => "implementation", "locator" => target, "scheme" => "path"}
    end
    references
  end

  # Legacy ledgers may record a declaration ID (`src/style.cr::method::Style.x`)
  # instead of a file. Keep the file as the implementation evidence and carry
  # the exact declaration as a target symbol, which audit accepts without a
  # path check.
  private def self.split_id_reference(reference : Hash(String, String)) : Array(Hash(String, String))
    locator = reference["locator"]
    parts = locator.split("::", 3)
    return [reference] unless parts.size == 3
    path = parts[0]
    return [reference] if path.empty? || parts[1].empty? || parts[2].empty? || !path.includes?('.')
    [
      {"role" => reference["role"], "locator" => path, "scheme" => "path"},
      {"role" => "target_symbol", "locator" => locator, "scheme" => "symbol"},
    ]
  end

  private def self.parse_tsv(path : String, content : String) : Tuple(Columns, Array(Array(String)))
    lines = content.lines
    # A ledger may carry provenance comments (`# baseline=...`, `# kinds=...`)
    # before the column header, so accept the first line that names a status.
    header_position = lines.index do |line|
      stripped = line.strip
      next false if stripped.empty? || stripped.starts_with?("# kinds=")
      !stripped.starts_with?('#') || stripped.lchop('#').split('\t').map(&.strip).includes?("status")
    end
    raise Porting::CLI::CommandError.new("invalid_ledger", "Ledger is empty: #{path}", 2) unless header_position
    header = lines[header_position].lchop('#').strip
    headers = header.split('\t').map(&.strip)
    status = headers.index("status") ||
             raise Porting::CLI::CommandError.new("invalid_ledger", "Ledger has no status column", 2)
    columns = Columns.new(
      status: status,
      notes: column(headers, "notes"),
      refs: column(headers, "crystal_refs"),
      test_refs: column(headers, "test_refs"),
      doc_refs: column(headers, "documentation_refs", "notes_refs"),
      path: column(headers, "path"),
      symbol: column(headers, "symbol"),
      id: column(headers, "source_id", "id", "source_api_id", "source_test_id"),
      kind: column(headers, "kind", "source_kind"),
      owner: column(headers, "owner", "source_owner"),
      headers: headers,
    )
    identity_columns = headers.count { |name| name.in?("source_id", "id", "source_api_id", "source_test_id") }
    if identity_columns > 1 || (columns.id.nil? && (columns.path.nil? || columns.symbol.nil?))
      raise Porting::CLI::CommandError.new("invalid_ledger",
        "Expected one ID column (source_id, id, source_api_id, source_test_id), or path and symbol", 2)
    end
    data = lines[(header_position + 1)..]
      .select { |line| !line.strip.empty? && !line.starts_with?('#') }
      .map { |line| line.rstrip('\n').split('\t', remove_empty: false) }
    {columns, data}
  end

  private def self.column(headers : Array(String), *names : String) : Int32?
    names.each { |name| (index = headers.index(name)) && (return index) }
    nil
  end

  private def self.read_baseline(content : String) : Tuple(JSON::Any, Array(JSON::Any))
    document = JSON.parse(content)
    fields = document.as_h? || invalid_baseline("Baseline must be a JSON object")
    unless fields["schema_version"]?.try(&.as_i64?) == 1
      invalid_baseline("Baseline schema_version must be 1")
    end
    rows = fields["rows"]?.try(&.as_a?) || invalid_baseline("Baseline has no rows array")
    {document, rows}
  rescue ex : JSON::ParseException
    invalid_baseline("Malformed baseline JSON: #{ex.message}")
  end

  private def self.scope_paths(document : JSON::Any) : Tuple(Array(String), Array(String))
    scope = document.as_h["scope"]?
    includes = scope.try { |value| value.as_h["include_paths"]? }.try(&.as_a?)
      .try(&.compact_map(&.as_s?)) || [] of String
    excludes = scope.try { |value| value.as_h["exclude_patterns"]? }.try(&.as_a?)
      .try(&.compact_map(&.as_s?)) || [] of String
    {includes, excludes}
  end

  private def self.ledger_path(identifier : String) : String
    identifier.split("::", 2).first
  end

  # Whether a ledger path falls under the baseline's recorded scan scope.
  private def self.in_scope?(path : String, includes : Array(String), excludes : Array(String)) : Bool
    return false if path.empty?
    included = includes.empty? || includes.any? do |entry|
      entry == "." || path == entry || path.starts_with?(entry.rchop('/') + "/")
    end
    return false unless included
    excludes.none? { |pattern| path == pattern || File.match?(pattern, path) }
  end

  private def self.suggest_include(path : String) : String
    segments = path.split('/')
    segments.size > 1 ? segments.first : "."
  end

  private def self.index_rows(rows : Array(JSON::Any)) : Tuple(Hash(String, JSON::Any), NameIndex, SuffixIndex)
    by_id = {} of String => JSON::Any
    by_name = NameIndex.new { |index, key| index[key] = [] of Candidate }
    by_suffix = SuffixIndex.new { |index, key| index[key] = [] of Candidate }
    rows.each_with_index(1) do |row, position|
      fields = row.as_h? || invalid_baseline("Baseline row #{position} must be an object")
      id = fields["id"]?.try(&.as_s?) || invalid_baseline("Baseline row #{position} has no string ID")
      path, kind, qualified = canonical_parts(id) || invalid_baseline("Malformed baseline ID: #{id.inspect}")
      invalid_baseline("Duplicate baseline ID: #{id.inspect}") if by_id.has_key?(id)
      by_id[id] = row

      subject = fields["subject"]?.try(&.as_h?)
      name = subject.try { |value| value["name"]? }.try(&.as_s?) || qualified
      owner = subject.try { |value| value["owner"]? }.try(&.as_s?) || qualified_owner(qualified, name)
      candidate = Candidate.new(row, kind, owner)
      by_name[{path, qualified}] << candidate
      by_name[{path, name}] << candidate unless name == qualified
      [qualified, name].uniq.each { |alias_name| index_suffixes(by_suffix, path, alias_name, candidate) }
    end
    {by_id, by_name, by_suffix}
  end

  private def self.index_suffixes(index : SuffixIndex, path : String, name : String, candidate : Candidate) : Nil
    segments = name.split(/\.|::|#/)
    segments.each_index do |start|
      suffix = segments[start..].join(".")
      next if suffix.empty?

      index[{path, suffix}] << candidate
    end
  end

  private def self.invalid_baseline(message : String) : NoReturn
    raise Porting::CLI::CommandError.new("invalid_baseline", message, 2)
  end

  private def self.canonical_parts(id : String) : Tuple(String, String, String)?
    parts = Porting::Identity::LegacyID.new(id).legacy_parts?
    parts unless parts.try(&.any?(&.blank?))
  end

  private def self.qualified_owner(qualified : String, name : String) : String?
    {"::", ".", "#"}.each do |separator|
      suffix = "#{separator}#{name}"
      return qualified.rchop(suffix) if qualified.ends_with?(suffix)
    end
    nil
  end

  private def self.value_at(fields : Array(String), column : Int32?) : String?
    value = column.try { |index| fields[index]?.try(&.strip) }
    value unless value.in?(nil, "", "-")
  end

  private def self.match_row(fields : Array(String), position : Int32, columns : Columns,
                             by_id : Hash(String, JSON::Any), by_name : NameIndex,
                             by_suffix : SuffixIndex) : Resolution
    path = value_at(fields, columns.path)
    name = value_at(fields, columns.symbol)
    raw_kind = value_at(fields, columns.kind)
    owner = value_at(fields, columns.owner)

    if id = value_at(fields, columns.id)
      id_path, id_kind, id_name = ledger_id_parts(id, position)
      if id_kind
        return Resolution.new(by_id[id], "exact_id") if by_id.has_key?(id)
        return Resolution.new(reason: "kind_or_owner_mismatch") if raw_kind && Catalog.canonical_kind(raw_kind) != Catalog.canonical_kind(id_kind)
        raw_kind = id_kind
        path = id_path
        name = id_name
      else
        name = id_name if !name || id_name.includes?("::") || id_name.includes?('.') || id_name.includes?('#')
      end
      path ||= id_path
    end

    find_unique(by_name, by_suffix, path, name, raw_kind, owner)
  end

  private def self.find_unique(by_name : NameIndex, by_suffix : SuffixIndex, path : String?, name : String?,
                               raw_kind : String?, owner : String?) : Resolution
    return Resolution.new(reason: "identity_not_found") unless path && name
    kind = raw_kind.try { |value| Catalog.canonical_kind(value) }
    named = by_name[{path, name}]? || [] of Candidate
    candidates = filter_candidates(named, kind, owner)
    if candidates.size == 1
      return Resolution.new(candidates.first.row, "path_symbol")
    end

    reason = if candidates.size > 1
               "ambiguous_identity"
             elsif named.empty?
               "identity_not_found"
             else
               "kind_or_owner_mismatch"
             end
    if candidates.empty? && kind
      suffixed = by_suffix[{path, name}]? || [] of Candidate
      suffix_candidates = dedupe_candidates(filter_candidates(suffixed, kind, owner))
      if suffix_candidates.size == 1
        return Resolution.new(suffix_candidates.first.row, "path_symbol_suffix")
      elsif suffix_candidates.size > 1
        return Resolution.new(reason: "ambiguous_identity",
          candidates: suffix_candidates.map(&.row.["id"].as_s).uniq!.sort!)
      end
    end
    Resolution.new(reason: reason, candidates: named.map(&.row.["id"].as_s).uniq!.sort!)
  end

  private def self.filter_candidates(candidates : Array(Candidate), kind : String?, owner : String?) : Array(Candidate)
    candidates.select do |candidate|
      (!kind || candidate.kind == kind) && (!owner || candidate.owner == owner)
    end
  end

  private def self.dedupe_candidates(candidates : Array(Candidate)) : Array(Candidate)
    seen = Set(String).new
    candidates.reject { |candidate| !seen.add?(candidate.row["id"].as_s) }
  end

  private def self.ledger_id_parts(id : String, position : Int32) : Tuple(String, String?, String)
    # A single colon separates the legacy path and symbol. A Windows drive
    # prefix and the separators within a qualified symbol belong to the fields.
    if match = id.match(/\A(.+?)(::|:(?![\/\\]))(.+)\z/)
      if match[2] == "::"
        if parts = Porting::Identity::LegacyID.new(id).normalized_parts?
          return parts
        end
      elsif !match[1].blank? && !match[3].blank? && !match[3].starts_with?(':')
        return {match[1], nil, match[3]}
      end
    end
    raise Porting::CLI::CommandError.new("invalid_ledger", "Row #{position}: malformed ID #{id.inspect}", 2)
  end

  private def self.parse_references(fields : Array(String), columns : Columns) : Array(Hash(String, String))
    references = [] of Hash(String, String)
    append_references(references, fields, columns.refs, "implementation")
    append_references(references, fields, columns.test_refs, "test")
    append_references(references, fields, columns.doc_refs, "documentation")
    references
  end

  private def self.append_references(references : Array(Hash(String, String)), fields : Array(String),
                                     column : Int32?, role : String) : Nil
    return unless column
    value = fields[column]?.try(&.strip)
    return if value.nil? || value.empty? || value == "-"
    value.split(/[,;]/).each do |part|
      locator = part.strip.sub(/:\d+(-\d+)?$/, "")
      next if locator.empty? || locator == "-"
      reference = {"role" => role, "locator" => locator, "scheme" => "path"}
      references << reference unless references.includes?(reference)
    end
  end

  private def self.rewrite_locator(reference : Hash(String, String), prefix : String?) : Hash(String, String)
    return reference if prefix.nil? || prefix.empty?
    return reference unless reference["scheme"]? == "path"
    locator = reference["locator"]
    rewritten = locator.starts_with?(prefix) ? locator[prefix.size..] : locator
    rewritten = rewritten.lchop("./")
    rewritten.empty? ? reference : reference.merge({"locator" => rewritten})
  end

  # Replace a directory reference with the files it contains, relative to the
  # target root. Adoption ledgers often point at a directory instead of files.
  private def self.expand_reference(reference : Hash(String, String), enabled : Bool,
                                    target_root : String?) : Array(Hash(String, String))
    return [reference] unless enabled && target_root
    root = File.expand_path(target_root).gsub("\\", "/")
    directory = File.expand_path(reference["locator"], root).gsub("\\", "/")
    return [reference] unless Dir.exists?(directory)
    root_prefix = root.ends_with?("/") ? root : root + "/"
    pattern = File.join(directory, "**", "*").gsub("\\", "/")
    expanded = Dir.glob(pattern).sort.compact_map do |path|
      next unless File.file?(path)
      normalized = path.gsub("\\", "/")
      relative = normalized.starts_with?(root_prefix) ? normalized[root_prefix.size..] : File.basename(normalized)
      next if relative.split("/").any? { |part| part.starts_with?("._") || part == ".DS_Store" }
      {"role" => reference["role"], "locator" => relative, "scheme" => "path"}
    end
    expanded.empty? ? [reference] : expanded
  end
end
