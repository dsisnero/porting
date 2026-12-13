require "./spec_helper"
require "file_utils"

private def with_import_fixture(baseline_json : String, tsv : String, &)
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
    target = {% if flag?(:win32) %} "porting.exe" {% else %} "porting" {% end %}
    executable = File.expand_path("../bin/#{target}", __DIR__)
    stdout = IO::Memory.new
    stderr = IO::Memory.new
    status = Process.run(executable, ["import", "--config", config, "--baseline", baseline,
                                      "--tsv", ledger, "--out", merged], output: stdout, error: stderr)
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
