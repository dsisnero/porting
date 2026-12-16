require "./spec_helper"
require "file_utils"

private def with_import_fixture(baseline_json : String, tsv : String,
                                options : Array(String) = [] of String,
                                import_map : String? = nil, existing_output : String? = nil,
                                report : String? = nil, &)
  directory = File.tempname("porting-import-regression")
  Dir.mkdir(directory)
  begin
    baseline = File.join(directory, "baseline.json")
    ledger = File.join(directory, "ledger.tsv")
    config = File.join(directory, "porting.json")
    merged = File.join(directory, "merged.json")
    File.write(baseline, baseline_json)
    File.write(ledger, tsv)
    File.write(config, {version: 1, source_root: ".", target_root: "."}.to_json)
    File.write(merged, existing_output) if existing_output
    arguments = ["import", "--config", config, "--baseline", baseline,
                 "--tsv", ledger, "--out", merged] + options
    arguments.concat(["--report", File.expand_path(report, directory)]) if report
    if import_map
      map_path = File.join(directory, "import-map.json")
      File.write(map_path, import_map)
      arguments.concat(["--import-map", map_path])
    end
    target = {% if flag?(:win32) %} "porting.exe" {% else %} "porting" {% end %}
    executable = File.expand_path("../bin/#{target}", __DIR__)
    stdout = IO::Memory.new
    stderr = IO::Memory.new
    status = Process.run(executable, arguments, output: stdout, error: stderr)
    yield status.exit_code, stdout.to_s, stderr.to_s, merged
    File.read(baseline).should eq(baseline_json)
  ensure
    FileUtils.rm_rf(directory)
  end
end

private def import_baseline(*entries : Tuple(String, String, String)) : String
  {schema_version: 1, rows: entries.to_a.map do |kind, qualified_name, name|
    {id: "a.go::#{kind}::#{qualified_name}", subject: {kind: kind, name: name},
     decision: {recorded_status: "missing"}, references: [] of String}
  end}.to_json
end

private def assert_import_error(status, stdout, stderr, merged, code)
  status.should eq(2)
  stdout.should be_empty
  error = JSON.parse(stderr)
  error["version"].as_i.should eq(1)
  error["command"].as_s.should eq("import")
  error["error"]["code"].as_s.should eq(code)
  File.exists?(merged).should be_false
end

describe "porting import identity validation" do
  it "restricts legacy fallback to the requested canonical kind" do
    baseline = import_baseline({"type", "Foo", "Foo"}, {"function", "Foo", "Foo"})
    ledger = "kind\tpath\tsymbol\tstatus\nstruct\ta.go\tFoo\tported\nmethod\ta.go\tFoo\tported\n"
    with_import_fixture(baseline, ledger) do |status, stdout, stderr, merged|
      status.should eq(0)
      stderr.should be_empty
      result = JSON.parse(stdout)["result"]
      result["updated"].as_i.should eq(1)
      result["unmatched"].as_a.map(&.as_s).should eq(["row 2"])
      rows = JSON.parse(File.read(merged))["rows"].as_a
      rows.map { |row| row["decision"]["recorded_status"].as_s }.should eq(["ported", "missing"])
    end
  end

  it "leaves ambiguous names untouched and accepts qualified or owner selectors" do
    baseline = import_baseline({"method", "First::call", "call"}, {"method", "Second::call", "call"})
    ledger = "id\tkind\tpath\tsymbol\towner\tstatus\n" \
             "a.go:call\tmethod\ta.go\tcall\t\tported\n" \
             "a.go:First::call\tmethod\ta.go\tcall\t\tported\n" \
             "a.go:call\tmethod\ta.go\tcall\tSecond\tpartial\n"
    with_import_fixture(baseline, ledger) do |status, stdout, stderr, merged|
      status.should eq(0)
      stderr.should be_empty
      result = JSON.parse(stdout)["result"]
      result["updated"].as_i.should eq(2)
      result["unmatched"].as_a.map(&.as_s).should eq(["a.go:call"])
      rows = JSON.parse(File.read(merged))["rows"].as_a
      rows.map { |row| row["decision"]["recorded_status"].as_s }.should eq(["ported", "partial"])
    end
  end

  it "reports malformed ledger IDs without producing output" do
    with_import_fixture(import_baseline({"type", "Foo", "Foo"}), "id\tstatus\nunknown::short\tported\n") do |status, stdout, stderr, merged|
      assert_import_error(status, stdout, stderr, merged, "invalid_ledger")
    end
  end

  it "reports unsupported baseline schemas and malformed baseline shapes" do
    ["[]", %({"schema_version":2,"rows":[]}), %({"schema_version":1,"rows":[null]}),
     %({"schema_version":1,"rows":[{"id":"unknown::short"}]})].each do |baseline|
      with_import_fixture(baseline, "id\tstatus\na.go::type::Foo\tported\n") do |status, stdout, stderr, merged|
        assert_import_error(status, stdout, stderr, merged, "invalid_baseline")
      end
    end
  end
end

describe "porting reviewed import maps" do
  it "accepts historical parity headers and reports the complete transfer" do
    %w(source_api_id source_test_id).each do |header|
      baseline = import_baseline({"method", "Owner.call", "call"})
      with_import_fixture(baseline, "# baseline=legacy\n# #{header}\tstatus\na.go::method::Owner.call\tpartial\n") do |status, stdout, stderr, _|
        status.should eq(0)
        stderr.should be_empty
        result = JSON.parse(stdout)["result"]
        result["legacy_rows"].as_i.should eq(1)
        result["migration_complete"].as_bool.should be_true
        result["mapping_report"][0]["target_id"].as_s.should eq("a.go::method::Owner.call")
        result["mapping_report"][0]["match_basis"].as_s.should eq("exact_id")
      end
    end
  end

  it "rejects missing or ambiguous identity columns" do
    ["legacy_name\tstatus\nFoo\tported\n", "id\tsource_id\tstatus\na.go::type::Foo\ta.go::type::Foo\tported\n",
     "id\tid\tstatus\na.go::type::Foo\ta.go::type::Foo\tported\n"].each do |ledger|
      with_import_fixture(import_baseline({"type", "Foo", "Foo"}), ledger) do |status, stdout, stderr, merged|
        assert_import_error(status, stdout, stderr, merged, "invalid_ledger")
      end
    end
  end

  it "uses an explicit map across kind and owner changes and preserves decisions" do
    baseline = import_baseline({"method", "Owner.call", "call"}, {"method", "Other.call", "call"})
    ledger = "source_id\tstatus\tcrystal_refs\tnotes\na.go::func::call\tpartial\tsrc/call.cr\treviewed migration\n"
    map = {version: 1, mappings: {"a.go::func::call" => "a.go::method::Owner.call"}}.to_json
    with_import_fixture(baseline, ledger, ["--require-complete"], map) do |status, stdout, stderr, merged|
      status.should eq(0)
      stderr.should be_empty
      result = JSON.parse(stdout)["result"]
      result["migration_complete"].as_bool.should be_true
      report = result["mapping_report"][0]
      report["source_id"].as_s.should eq("a.go::func::call")
      report["match_basis"].as_s.should eq("import_map")
      report["outcome"].as_s.should eq("updated")
      rows = JSON.parse(File.read(merged))["rows"].as_a
      rows[0]["decision"]["recorded_status"].as_s.should eq("partial")
      rows[0]["decision"]["notes"].as_s.should eq("reviewed migration")
      rows[0]["references"][0]["locator"].as_s.should eq("src/call.cr")
      rows[1]["decision"]["recorded_status"].as_s.should eq("missing")
    end
  end

  it "allows a reviewed mapping to override an existing exact identity" do
    baseline = import_baseline({"type", "Old", "Old"}, {"type", "New", "New"})
    map = {version: 1, mappings: {"a.go::type::Old" => "a.go::type::New"}}.to_json
    with_import_fixture(baseline, "id\tstatus\na.go::type::Old\tported\n", import_map: map) do |status, _, stderr, merged|
      status.should eq(0)
      stderr.should be_empty
      JSON.parse(File.read(merged))["rows"].as_a.map { |row| row["decision"]["recorded_status"].as_s }
        .should eq(["missing", "ported"])
    end
  end

  it "rejects malformed maps and destinations absent from the baseline" do
    invalid = [
      "{", %({"version":2,"mappings":{}}), %({"version":1,"mappings":{},"unknown":true}),
      %({"version":1,"mappings":[]}), %({"version":1,"mappings":{"old":null}}),
      %({"version":1,"mappings":{"old":["a.go::type::Foo"]}}),
      %({"version":1,"mappings":{"":"a.go::type::Foo"}}),
      %({"version":1,"mappings":{"old":"missing.go::type::Foo"}}),
      %({"version":1,"mappings":{"old":"a.go::type::Foo","old":"a.go::type::Foo"}}),
    ]
    invalid.each do |map|
      with_import_fixture(import_baseline({"type", "Foo", "Foo"}), "id\tstatus\na.go::type::Foo\tported\n", import_map: map) do |status, stdout, stderr, merged|
        assert_import_error(status, stdout, stderr, merged, "invalid_import_map")
      end
    end
  end

  it "reports every conflicting row without selecting a decision for the target" do
    baseline = import_baseline({"type", "Foo", "Foo"})
    ledger = "id\tstatus\na.go::class::Old\tported\na.go::class::Other\tpartial\n"
    map = {version: 1, mappings: {"a.go::class::Old" => "a.go::type::Foo", "a.go::class::Other" => "a.go::type::Foo"}}.to_json
    with_import_fixture(baseline, ledger, import_map: map) do |status, stdout, stderr, merged|
      status.should eq(0)
      stderr.should be_empty
      result = JSON.parse(stdout)["result"]
      result["matched"].as_i.should eq(2)
      result["updated"].as_i.should eq(0)
      result["migration_complete"].as_bool.should be_false
      result["conflicts"].as_a.size.should eq(2)
      result["mapping_report"].as_a.map { |row| row["outcome"].as_s }.should eq(["conflict", "conflict"])
      JSON.parse(File.read(merged))["rows"][0]["decision"]["recorded_status"].as_s.should eq("missing")
    end
  end

  it "keeps incomplete strict imports from publishing or replacing output" do
    baseline = import_baseline({"type", "Foo", "Foo"})
    ledger = "id\tstatus\na.go::type::Foo\tported\na.go::type::Missing\tpartial\n"
    with_import_fixture(baseline, ledger, ["--require-complete"], existing_output: "previous output") do |status, stdout, stderr, merged|
      status.should eq(1)
      stdout.should be_empty
      error = JSON.parse(stderr)
      error["version"].as_i.should eq(1)
      error["error"]["code"].as_s.should eq("import_incomplete")
      report = error["error"]["details"]
      report["migration_complete"].as_bool.should be_false
      report["unmatched_by_status"]["partial"].as_i.should eq(1)
      report["mapping_report"][1]["reason"].as_s.should eq("identity_not_found")
      File.read(merged).should eq("previous output")
    end
  end

  it "reports ambiguous identities and unused map entries without guessing" do
    baseline = import_baseline({"method", "First.call", "call"}, {"method", "Second.call", "call"})
    map = {version: 1, mappings: {"unused" => "a.go::method::First.call"}}.to_json
    with_import_fixture(baseline, "id\tstatus\na.go:call\tported\n", import_map: map) do |status, stdout, stderr, _|
      status.should eq(0)
      stderr.should be_empty
      result = JSON.parse(stdout)["result"]
      result["unused_mappings"].as_a.map(&.as_s).should eq(["unused"])
      result["mapping_report"][0]["reason"].as_s.should eq("ambiguous_identity")
      result["mapping_report"][0]["candidates"].as_a.map(&.as_s).should eq(["a.go::method::First.call", "a.go::method::Second.call"])
    end
  end

  it "reports invalid statuses and dry runs as incomplete without losing their reasons" do
    baseline = import_baseline({"type", "Foo", "Foo"})
    with_import_fixture(baseline, "id\tstatus\na.go::type::Foo\tunknown\n", ["--dry-run"]) do |status, stdout, stderr, merged|
      status.should eq(0)
      stderr.should be_empty
      result = JSON.parse(stdout)["result"]
      result["migration_complete"].as_bool.should be_false
      result["mapping_report"][0]["outcome"].as_s.should eq("invalid_status")
      result["untransferred_by_status"]["unknown"].as_i.should eq(1)
      File.exists?(merged).should be_false
    end
  end

  it "detects collisions between explicit and automatic matches before transferring either row" do
    baseline = import_baseline({"type", "Foo", "Foo"})
    ledger = "id\tstatus\na.go::type::Foo\tported\na.go::class::Old\tpartial\n"
    map = {version: 1, mappings: {"a.go::class::Old" => "a.go::type::Foo"}}.to_json
    with_import_fixture(baseline, ledger, ["--require-complete"], map) do |status, stdout, stderr, merged|
      status.should eq(1)
      stdout.should be_empty
      report = JSON.parse(stderr)["error"]["details"]
      report["updated"].as_i.should eq(0)
      report["conflicts"].as_a.map(&.as_s).should eq(["a.go::type::Foo", "a.go::class::Old"])
      report["untransferred_by_status"].as_h.transform_values(&.as_i).should eq({"ported" => 1, "partial" => 1})
      File.exists?(merged).should be_false
    end
  end

  it "supports strict dry runs of a complete mapped import without writing a manifest" do
    baseline = import_baseline({"method", "Owner.call", "call"})
    map = {version: 1, mappings: {"old::func::call" => "a.go::method::Owner.call"}}.to_json
    with_import_fixture(baseline, "id\tstatus\nold::func::call\tpartial\n", ["--dry-run", "--require-complete"], map) do |status, stdout, stderr, merged|
      status.should eq(0)
      stderr.should be_empty
      result = JSON.parse(stdout)["result"]
      result["migration_complete"].as_bool.should be_true
      result["updated"].as_i.should eq(1)
      File.exists?(merged).should be_false
    end
  end
end

describe "porting import repair reports" do
  it "persists all pending evidence on a strict failure without publishing a manifest" do
    baseline = import_baseline({"method", "First.call", "call"}, {"method", "Second.call", "call"})
    ledger = "id\tstatus\tcrystal_refs\tnotes\na.go:call\tported\tsrc/call.cr\tkeep original evidence\n"
    with_import_fixture(baseline, ledger, ["--require-complete"], existing_output: "previous", report: "repair.json") do |status, stdout, stderr, merged|
      status.should eq(1)
      stdout.should be_empty
      envelope = JSON.parse(File.read(File.join(File.dirname(merged), "repair.json")))
      envelope["version"].as_i.should eq(1)
      envelope["command"].as_s.should eq("import")
      envelope["config_sha256"].as_s.size.should eq(64)
      result = envelope["result"]
      result.should eq(JSON.parse(stderr)["error"]["details"])
      result["provenance"]["baseline"]["sha256"].as_s.should eq(Digest::SHA256.hexdigest(baseline))
      result["provenance"]["ledger"]["sha256"].as_s.should eq(Digest::SHA256.hexdigest(ledger))
      result["legacy_columns"].as_a.map(&.as_s).should eq(["id", "status", "crystal_refs", "notes"])
      pending = result["mapping_report"][0]
      pending["notes"].as_s.should eq("keep original evidence")
      pending["references"][0]["locator"].as_s.should eq("src/call.cr")
      pending["legacy_values"].as_a.map(&.as_s).should eq(["a.go:call", "ported", "src/call.cr", "keep original evidence"])
      File.read(merged).should eq("previous")
    end
  end

  it "replaces the repair report with a complete result after an explicit resolution" do
    baseline = import_baseline({"method", "First.call", "call"}, {"method", "Second.call", "call"})
    ledger = "id\tstatus\tcrystal_refs\tnotes\na.go:call\tported\tsrc/call.cr\treviewed\n"
    map = {version: 1, mappings: {"a.go:call" => "a.go::method::Second.call"}}.to_json
    with_import_fixture(baseline, ledger, ["--require-complete"], map, report: "repair.json") do |status, stdout, stderr, merged|
      status.should eq(0)
      stderr.should be_empty
      report = JSON.parse(File.read(File.join(File.dirname(merged), "repair.json")))
      report.should eq(JSON.parse(stdout))
      report["result"]["migration_complete"].as_bool.should be_true
      report["result"]["provenance"]["import_map"]["a.go:call"].as_s.should eq("a.go::method::Second.call")
      report["result"]["mapping_report"][0]["outcome"].as_s.should eq("updated")
      JSON.parse(File.read(merged))["rows"][1]["decision"]["recorded_status"].as_s.should eq("ported")
    end
  end

  it "writes a requested report during dry runs and protects inputs from report-path aliases" do
    baseline = import_baseline({"type", "Foo", "Foo"})
    ledger = "id\tstatus\na.go::type::Foo\tpartial\n"
    with_import_fixture(baseline, ledger, ["--dry-run", "--require-complete"], report: "repair.json") do |status, _, stderr, merged|
      status.should eq(0)
      stderr.should be_empty
      File.exists?(merged).should be_false
      JSON.parse(File.read(File.join(File.dirname(merged), "repair.json")))["result"]["migration_complete"].as_bool.should be_true
    end
    %w(baseline.json ledger.tsv porting.json merged.json).each do |path|
      with_import_fixture(baseline, ledger, report: path) do |status, stdout, stderr, merged|
        assert_import_error(status, stdout, stderr, merged, "invalid_import_report")
      end
    end
  end
end
