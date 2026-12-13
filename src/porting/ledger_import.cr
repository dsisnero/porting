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
    doc_refs : Int32?, path : Int32?, symbol : Int32?, id : Int32?

  def run(baseline_path : String, tsv_path : String, out_path : String, dry_run : Bool,
          source_map : Hash(String, String) = {} of String => String) : Summary
    document = JSON.parse(File.read(baseline_path))
    rows = document["rows"]?.try(&.as_a?) ||
           raise Porting::CLI::CommandError.new("invalid_baseline", "Baseline has no rows array", 2)
    by_id = {} of String => JSON::Any
    by_name = {} of Tuple(String, String) => JSON::Any
    rows.each do |row|
      id = row["id"]?.try(&.as_s?) || next
      by_id[id] = row
      file = id.split("::", 2).first
      name = row["subject"]?.try(&.as_h?).try { |subject| subject["name"]? }.try(&.as_s?)
      by_name[{file, name}] = row if name
    end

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
                              by_name : Hash(Tuple(String, String), JSON::Any),
                              source_map : Hash(String, String)) : RowOutcome
    if fields.size <= columns.status
      return RowOutcome.new(invalid_row: "row #{position}: fewer columns than the status column")
    end
    row = match_row(fields, columns, by_id, by_name)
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
      id: column(headers, "source_id") || column(headers, "id"),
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

  private def self.match_row(fields : Array(String), columns : Columns,
                             by_id : Hash(String, JSON::Any),
                             by_name : Hash(Tuple(String, String), JSON::Any)) : JSON::Any?
    if id = columns.id.try { |column| fields[column]?.try(&.strip) }
      return by_id[id]? if by_id.has_key?(id)
    end
    path = columns.path.try { |column| fields[column]?.try(&.strip) }
    symbol = columns.symbol.try { |column| fields[column]?.try(&.strip) }
    if path && symbol
      return by_name[{path, symbol}]?
    end

    if id
      if id.includes?("::")
        parts = id.split("::", 3)
        return by_id[id]? if parts.size == 3
        return by_name[{parts[0], parts[2]}]?
      elsif separator = id.rindex(':')
        return by_name[{id[0...separator], id[(separator + 1)..]}]?
      end
    end
    nil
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
