require "./spec_helper"
require "file_utils"

private def run_identity_porting(arguments : Array(String))
  name = {% if flag?(:win32) %} "porting.exe" {% else %} "porting" {% end %}
  executable = File.expand_path("../bin/#{name}", __DIR__)
  stdout = IO::Memory.new
  stderr = IO::Memory.new
  status = Process.run(executable, arguments, output: stdout, error: stderr)
  {status.exit_code, stdout.to_s, stderr.to_s}
end

private def identity_result(arguments : Array(String)) : JSON::Any
  status, stdout, stderr = run_identity_porting(arguments)
  stderr.should be_empty
  status.should eq(0)
  JSON.parse(stdout)["result"]
end

describe "porting reconciliation report input" do
  it "reads the reconcile envelope and rejects malformed reports and mapping rows" do
    directory = File.tempname("porting-report-spec")
    begin
      Dir.mkdir_p(directory)
      config = File.join(directory, "porting.json")
      report = File.join(directory, "report.json")
      id = "main.go::function::Add"
      File.write(config, {
        version:     1,
        source_root: ".",
        target_root: ".",
        inventory:   {format: "json", path: "inventory.json"},
      }.to_json)
      File.write(File.join(directory, "inventory.json"), {
        schema_version: 1,
        kinds:          ["function"],
        rows:           [{id: id, subject: {kind: "function", name: "Add"},
                decision: {recorded_status: "missing"}, references: [] of String}],
      }.to_json)
      args = ["worklist", "--config", config, "--report", report]
      File.write(report, {
        version: 1,
        command: "reconcile",
        result:  {status: "partial", mappings: [{source_id: id, status: "unmapped_source"}]},
      }.to_json)
      identity_result(args)["units"].as_a.map { |unit| unit["id"].as_s }.should eq([id])

      [
        %q({}),
        %q({"status":"partial","mappings":{}}),
        %q({"status":"partial","mappings":[null]}),
        %q({"status":"partial","mappings":[{"source_id":"a","status":1}]}),
        %q({"status":"partial","mappings":[{"source_id":"a","status":"matched","target_id":1}]}),
        %q({"version":1,"command":"audit","result":{"status":"partial","mappings":[]}}),
      ].each do |invalid|
        File.write(report, invalid)
        status, stdout, stderr = run_identity_porting(args)
        status.should eq(2)
        stdout.should be_empty
        JSON.parse(stderr)["error"]["code"].as_s.should eq("invalid_report")
      end
    ensure
      FileUtils.rm_rf(directory)
    end
  end
end

{% if flag?(:porting_native) && flag?(:porting_sqlite) %}
  private def with_identity_project(language : String, filename : String, source : String, & : String, String, String ->)
    directory = File.tempname("porting-identity-spec")
    begin
      source_dir = File.join(directory, "source")
      target_dir = File.join(directory, "target")
      Dir.mkdir_p(source_dir)
      Dir.mkdir_p(target_dir)
      File.write(File.join(source_dir, filename), source)
      File.write(File.join(target_dir, "target.cr"), "def unrelated\nend\n")
      File.write(File.join(directory, "rules.yml"), "version: 1\n")
      config = File.join(directory, "porting.json")
      baseline = File.join(directory, "inventory.json")
      File.write(config, {
        version:     1,
        source_root: "source",
        target_root: "target",
        inventory:   {format: "json", path: "inventory.json"},
      }.to_json)
      identity_result(["baseline", "--config", config, "--language", language, "--out", baseline,
                       "--revision", "fixture"])
      yield directory, config, baseline
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  private def reconcile_identity_project(directory : String, config : String, language : String) : JSON::Any
    identity_result(["reconcile", "--typed", "--config", config, "--source-language", language,
                     "--rules", File.join(directory, "rules.yml"), "--out", File.join(directory, "generated")])
  end

  describe "porting typed declaration identity" do
    it "carries distinct Rust module functions from baseline to default worklist" do
      with_identity_project("rust", "lib.rs", "mod inner { pub fn foo() {} }\nmod second { pub fn foo() {} }\n") do |directory, config, baseline|
        expected = ["lib.rs::function::inner.foo", "lib.rs::function::second.foo"]
        rows = JSON.parse(File.read(baseline))["rows"].as_a
        rows.select { |row| row["subject"]["kind"].as_s == "function" }
          .map { |row| row["id"].as_s }.should eq(expected)
        identity_result(["audit", "--config", config, "--language", "rust"])["ok"].as_bool.should be_true
        reconcile_identity_project(directory, config, "rust")
        worklist = identity_result(["worklist", "--config", config, "--report", File.join(directory, "generated", "report.json")])
        worklist["units"].as_a.map { |unit| unit["id"].as_s }.should eq(expected)
        worklist["units"].as_a.map { |unit| unit["recorded_status"].as_s }.should eq(["missing", "missing"])
      end
    end

    it "uses separate location-independent IDs for Java overloads" do
      with_identity_project("java", "Sample.java", "class Sample { void run(int item) {} void run(String item) {} }") do |directory, config, baseline|
        rows = JSON.parse(File.read(baseline))["rows"].as_a
        ids = rows.select { |row| row["subject"]["kind"].as_s == "method" }.map { |row| row["id"].as_s }
        ids.uniq.size.should eq(2)
        ids.each { |id| id.should start_with("Sample.java::method::Sample.run#") }

        # Reorder declarations and rename parameters after creating the ledger.
        File.write(File.join(directory, "source", "Sample.java"),
          "class Sample { void run(String text) {} void run(int number) {} }")
        result = reconcile_identity_project(directory, config, "java")
        result["mappings"].as_a.select { |mapping| mapping["source_kind"].as_s == "method" }
          .map { |mapping| mapping["source_id"].as_s }.sort.should eq(ids)
      end
    end

    it "preserves Java overload occurrences when the engine cannot distinguish variadic signatures" do
      with_identity_project("java", "Sample.java", "class Sample { void run(int... item) {} void run(String... item) {} }") do |directory, config, baseline|
        rows = JSON.parse(File.read(baseline))["rows"].as_a
        ids = rows.select { |row| row["subject"]["kind"].as_s == "method" }.map { |row| row["id"].as_s }
        ids.uniq.size.should eq(2)
        ids.each { |id| id.should start_with("Sample.java::method::Sample.run#occ:") }

        result = reconcile_identity_project(directory, config, "java")
        result["mappings"].as_a.select { |mapping| mapping["source_kind"].as_s == "method" }
          .map { |mapping| mapping["source_id"].as_s }.sort.should eq(ids)
      end
    end
  end
{% end %}
