require "json"

require "./catalog"

# Import decisions from an existing curated ledger into a generated baseline.
#
# This is a one-time adoption step: the baseline supplies the canonical IDs and
# kinds, and the TSV supplies status, references and notes. It intentionally
# does not validate references; `audit` owns that and will surface stale paths.
module Porting::App::LedgerImport
  extend self

  record Summary, output : String, rows : Int32, matched : Int32, updated : Int32,
    unmatched : Array(String), invalid_status : Array(String), invalid_rows : Array(String)

  private record RowOutcome, matched : Bool = false, updated : Bool = false,
    unmatched : String? = nil, invalid_status : String? = nil, invalid_row : String? = nil

  private record Columns, status : Int32, notes : Int32?, refs : Int32?, test_refs : Int32?,
    doc_refs : Int32?, path : Int32?, symbol : Int32?, id : Int32?, kind : Int32?, owner : Int32?

  private record Candidate, row : JSON::Any, kind : String, owner : String?
  private alias NameIndex = Hash(Tuple(String, String), Array(Candidate))

  def run(baseline_path : String, tsv_path : String, out_path : String, dry_run : Bool,
          source_map : Hash(String, String) = {} of String => String) : Summary
    document, rows = read_baseline(baseline_path)
    by_id, by_name = index_rows(rows)

    columns, data = parse_tsv(tsv_path)
    matched = 0
    updated = 0
    unmatched = [] of String
    invalid_status = [] of String
    invalid_rows = [] of String

    data.each_with_index(1) do |fields, position|
      outcome = import_row(fields, position, columns, by_id, by_name, source_map)
      matched += 1 if outcome.matched
      updated += 1 if outcome.updated
      if value = outcome.unmatched
        unmatched << value
      end
      if value = outcome.invalid_status
        invalid_status << value
      end
      if value = outcome.invalid_row
        invalid_rows << value
      end
    end

    unless dry_run
      Dir.mkdir_p(File.dirname(out_path))
      File.write(out_path, document.to_pretty_json + "\n")
    end
    Summary.new(out_path, rows.size, matched, updated, unmatched, invalid_status, invalid_rows)
  end

  private def self.import_row(fields : Array(String), position : Int32, columns : Columns,
                              by_id : Hash(String, JSON::Any),
                              by_name : NameIndex,
                              source_map : Hash(String, String)) : RowOutcome
    if fields.size <= columns.status
      return RowOutcome.new(invalid_row: "row #{position}: fewer columns than the status column")
    end
    row = match_row(fields, position, columns, by_id, by_name)
    unless row
      identifier = columns.id.try { |column| fields[column]? } || "row #{position}"
      return RowOutcome.new(unmatched: identifier)
    end

    status = fields[columns.status].strip
    unless Catalog::STATUSES.includes?(status)
      return RowOutcome.new(matched: true, invalid_status: "#{row["id"].as_s}: #{status}")
    end

    decision = {} of String => String
    decision["recorded_status"] = status
    if notes_column = columns.notes
      notes = fields[notes_column]?.try(&.strip)
      decision["notes"] = notes if notes && !notes.empty? && notes != "-"
    end
    references = parse_references(fields, columns)
    if references.empty? && status.in?("ported", "partial")
      source_file = row["id"].as_s.split("::", 2).first
      if target = source_map[source_file]?
        references << {"role" => "implementation", "locator" => target, "scheme" => "path"}
      end
    end
    row_hash = row.as_h
    row_hash["decision"] = JSON.parse(decision.to_json)
    row_hash["references"] = JSON.parse(references.to_json)
    RowOutcome.new(matched: true, updated: true)
  end

  private def self.parse_tsv(path : String) : Tuple(Columns, Array(Array(String)))
    lines = File.read(path).lines
    header_position = lines.index do |line|
      stripped = line.strip
      !stripped.empty? && !stripped.starts_with?("# kinds=")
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
      id: column(headers, "source_id", "id"),
      kind: column(headers, "kind", "source_kind"),
      owner: column(headers, "owner", "source_owner"),
    )
    data = lines[(header_position + 1)..]
      .select { |line| !line.strip.empty? && !line.starts_with?('#') }
      .map { |line| line.rstrip('\n').split('\t', remove_empty: false) }
    {columns, data}
  end

  private def self.column(headers : Array(String), *names : String) : Int32?
    names.each { |name| (index = headers.index(name)) && (return index) }
    nil
  end

  private def self.read_baseline(path : String) : Tuple(JSON::Any, Array(JSON::Any))
    document = JSON.parse(File.read(path))
    fields = document.as_h? || invalid_baseline("Baseline must be a JSON object")
    unless fields["schema_version"]?.try(&.as_i64?) == 1
      invalid_baseline("Baseline schema_version must be 1")
    end
    rows = fields["rows"]?.try(&.as_a?) || invalid_baseline("Baseline has no rows array")
    {document, rows}
  rescue ex : JSON::ParseException
    invalid_baseline("Malformed baseline JSON: #{ex.message}")
  end

  private def self.index_rows(rows : Array(JSON::Any)) : Tuple(Hash(String, JSON::Any), NameIndex)
    by_id = {} of String => JSON::Any
    by_name = NameIndex.new { |index, key| index[key] = [] of Candidate }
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
    end
    {by_id, by_name}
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
                             by_id : Hash(String, JSON::Any), by_name : NameIndex) : JSON::Any?
    path = value_at(fields, columns.path)
    name = value_at(fields, columns.symbol)
    raw_kind = value_at(fields, columns.kind)
    owner = value_at(fields, columns.owner)

    if id = value_at(fields, columns.id)
      id_path, id_kind, id_name = ledger_id_parts(id, position)
      if id_kind
        return by_id[id]? if by_id.has_key?(id)
        return nil if raw_kind && Catalog.canonical_kind(raw_kind) != Catalog.canonical_kind(id_kind)
        raw_kind = id_kind
        path = id_path
        name = id_name
      else
        name = id_name if !name || id_name.includes?("::") || id_name.includes?('.') || id_name.includes?('#')
      end
      path ||= id_path
    end

    find_unique(by_name, path, name, raw_kind, owner)
  end

  private def self.find_unique(by_name : NameIndex, path : String?, name : String?, raw_kind : String?,
                               owner : String?) : JSON::Any?
    return nil unless path && name

    kind = raw_kind.try { |value| Catalog.canonical_kind(value) }
    return nil if raw_kind && kind.nil?
    candidates = by_name[{path, name}]?.try(&.select do |candidate|
      (!kind || candidate.kind == kind) && (!owner || candidate.owner == owner)
    end)
    candidates.first.row if candidates && candidates.size == 1
  end

  private def self.ledger_id_parts(id : String, position : Int32) : Tuple(String, String?, String)
    # A single colon separates the legacy path and symbol. A Windows drive
    # prefix and the separators within a qualified symbol belong to the fields.
    if match = id.match(/\A(.+?)(::|:(?![\/\\]))(.+)\z/)
      if match[2] == "::"
        if parts = canonical_parts(id)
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
end
