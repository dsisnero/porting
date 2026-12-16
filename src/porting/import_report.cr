require "json"

module Porting::App::LedgerImport
  record RowReport, row : Int32, source_id : String, source_status : String?,
    target_id : String?, match_basis : String?, outcome : String,
    reason : String?, candidates : Array(String), notes : String?,
    references : Array(Hash(String, String)), legacy_values : Array(String) do
    include JSON::Serializable
  end

  record Summary, output : String, rows : Int32, matched : Int32, updated : Int32,
    unmatched : Array(String), outside_scope : Array(String), id_drift : Array(String),
    suggested_includes : Array(String), status_map : Hash(String, Int32),
    invalid_status : Array(String), invalid_rows : Array(String),
    mapping_report : Array(RowReport), unused_mappings : Array(String),
    legacy_columns : Array(String), provenance : JSON::Any do
    def migration_complete? : Bool
      mapping_report.all? { |entry| entry.outcome == "updated" }
    end

    def result : JSON::Any
      JSON.parse({
        baseline: output, rows: rows, matched: matched, updated: updated,
        unmatched: unmatched, unmatched_outside_scope: outside_scope,
        unmatched_id_drift: id_drift, suggested_includes: suggested_includes,
        status_map: status_map, invalid_status: invalid_status, invalid_rows: invalid_rows,
        legacy_rows: mapping_report.size, migration_complete: migration_complete?,
        unmatched_by_status: status_counts(mapping_report.select { |entry| entry.outcome == "unmatched" }),
        untransferred_by_status: status_counts(mapping_report.reject { |entry| entry.outcome == "updated" }),
        conflicts: mapping_report.select { |entry| entry.outcome == "conflict" }.map(&.source_id),
        mapping_report: mapping_report, unused_mappings: unused_mappings,
        legacy_columns: legacy_columns, provenance: provenance,
      }.to_json)
    end

    # Reports are written even for strict failures; manifests are not.
    def write_report(path : String, config_sha256 : String?) : Nil
      content = {version: Porting::CLI::VERSION, command: "import",
                 config_sha256: config_sha256, result: result}.to_json + "\n"
      Dir.mkdir_p(File.dirname(path))
      temporary = File.tempname(".porting-import-report", ".tmp", dir: File.dirname(path))
      begin
        File.write(temporary, content)
        File.rename(temporary, path)
      ensure
        File.delete(temporary) if File.exists?(temporary)
      end
    end

    private def status_counts(entries : Array(RowReport)) : Hash(String, Int32)
      entries.tally_by { |entry| entry.source_status || "(missing)" }
    end
  end
end
