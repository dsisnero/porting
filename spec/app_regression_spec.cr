require "./spec_helper"
require "../src/porting/app"
require "file_utils"

module AppRegression
  def self.run(root : String, *arguments : String)
    name = {% if flag?(:win32) %} "porting.exe" {% else %} "porting" {% end %}
    stdout = IO::Memory.new
    stderr = IO::Memory.new
    status = Process.run(File.expand_path("../bin/#{name}", __DIR__),
      arguments.to_a + ["--config", File.join(root, "porting.json")], chdir: root, output: stdout, error: stderr)
    {status.exit_code, stdout.to_s, stderr.to_s}
  end

  def self.fixture(& : String ->)
    root = File.tempname("app-regression")
    begin
      Dir.mkdir_p(File.join(root, "source"))
      Dir.mkdir_p(File.join(root, "target"))
      File.write(File.join(root, "source", "good.go"), "package demo\nfunc Good() {}\n")
      File.write(File.join(root, "target", "main.cr"), "def good\nend\n")
      File.write(File.join(root, "porting.json"), {
        version: 1, source_root: "source", target_root: "target",
        inventory: {format: "json", path: "baseline.json"},
      }.to_json)
      yield root
    ensure
      FileUtils.rm_rf(root)
    end
  end
end

describe "app validation regressions" do
  it "rejects invalid worklist limits with JSON usage errors" do
    AppRegression.fixture do |root|
      File.write(File.join(root, "baseline.json"), {schema_version: 1, kinds: ["function"], rows: [] of String}.to_json)
      File.write(File.join(root, "report.json"), {status: "partial", mappings: [] of String}.to_json)
      ["oops", "0", "-1"].each do |limit|
        status, stdout, stderr = AppRegression.run(root, "worklist", "--report", "report.json", "--limit", limit)
        status.should eq(2)
        stdout.should be_empty
        JSON.parse(stderr)["error"]["code"].as_s.should eq("usage_error")
      end
    end
  end

  it "does not overwrite extensionless import input by default" do
    AppRegression.fixture do |root|
      original = {schema_version: 1, kinds: ["function"], rows: [] of String}.to_json
      File.write(File.join(root, "baseline"), original)
      File.write(File.join(root, "ledger.tsv"), "id\tstatus\n")
      status, _, stderr = AppRegression.run(root, "import", "--baseline", "baseline", "--tsv", "ledger.tsv")
      status.should eq(0), stderr
      File.read(File.join(root, "baseline")).should eq(original)
      File.file?(File.join(root, "baseline.merged.json")).should be_true
    end
  end
end

describe "porting stale completion runner" do
  it "joins stale rows with the ledger, policies and verification configuration" do
    directory = File.tempname("porting-stale-spec")
    begin
      project = File.join(directory, "project")
      Dir.mkdir_p(File.join(project, "plans", "inventory"))
      ledger = File.join(project, "plans", "inventory", "ledger.json")
      a = "src/a.rs::function::changed"
      b = "src/b.rs::function::partial"
      c = "src/c.rs::function::skipped"
      File.write(ledger, {
        schema_version: 1,
        kinds:          ["function"],
        rows:           [
          {id: a, subject: {kind: "function", name: "changed"}, decision: {recorded_status: "ported"},
           references: [{role: "implementation", locator: "src/a.cr", scheme: "path"}]},
          {id: b, subject: {kind: "function", name: "partial"}, decision: {recorded_status: "partial"},
           references: [] of String},
          {id: c, subject: {kind: "function", name: "skipped"},
           decision: {recorded_status: "skipped", notes: "not needed"}, references: [] of String},
        ],
      }.to_json)
      config = File.join(project, "porting.json")
      File.write(config, {
        version:     1,
        source_root: ".",
        target_root: ".",
        inventory:   {format: "json", path: "plans/inventory/ledger.json"},
        workflow:    {
          verification: {receipts: "receipts", work_directory: "work", profile: {id: "suite"}},
          policies:     [{id: a}],
        },
      }.to_json)
      stale = File.join(project, "stale-completion.json")
      File.write(stale, {
        count: 3,
        rows:  [
          {id: c, recorded_status: "skipped"},
          {id: b, recorded_status: "partial", old_signature: "(a: i32)", new_signature: "(a: i64)"},
          {id: a, recorded_status: "ported", old_signature: "(a: i32)", new_signature: "(a: i64)",
           reasons: ["signature changed"]},
        ],
      }.to_json)

      status, stdout, stderr = AppRegression.run(project, "stale", "--file", stale)
      status.should eq(0), stderr
      stderr.should be_empty
      result = JSON.parse(stdout)["result"]
      result["count"].as_i.should eq(3)
      result["pending"].as_i.should eq(2)
      result["verification_configured"].as_bool.should be_true
      result["verification_profile"].as_s.should eq("suite")
      result["policies_configured"].as_i.should eq(1)
      result["by_priority"].as_h["0"].as_i.should eq(1)
      result["by_priority"].as_h["1"].as_i.should eq(1)
      result["by_kind"].as_h["function"].as_i.should eq(3)
      rows = result["rows"].as_a
      rows.map(&.["id"].as_s).should eq([a, b, c])
      rows[0]["state"].as_s.should eq("pending")
      rows[0]["in_ledger"].as_bool.should be_true
      rows[0]["policy_configured"].as_bool.should be_true
      rows[0]["verification_configured"].as_bool.should be_true
      rows[0]["old_signature"].as_s.should eq("(a: i32)")
      rows[0]["new_signature"].as_s.should eq("(a: i64)")
      rows[0]["reasons"].as_a.map(&.as_s).should eq(["signature changed"])
      rows[0]["references"].as_a.first["locator"].as_s.should eq("src/a.cr")
      rows[0]["actions"].as_a.map(&.as_s).should eq(["port-and-reverify"])
      rows[1]["policy_configured"].as_bool.should be_false
      rows[1]["actions"].as_a.map(&.as_s).should eq(["port-and-reverify", "configure-policy"])
      rows[2]["state"].as_s.should eq("non_work")
      rows[2]["actions"].as_a.should be_empty

      status, stdout, _stderr = AppRegression.run(project, "stale", "--file", stale, "--limit", "1")
      status.should eq(0)
      limited = JSON.parse(stdout)["result"]
      limited["count"].as_i.should eq(3)
      limited["rows"].as_a.size.should eq(1)

      File.write(stale, "{}")
      status, stdout, stderr = AppRegression.run(project, "stale", "--file", stale)
      status.should eq(2)
      stdout.should be_empty
      JSON.parse(stderr)["error"]["code"].as_s.should eq("invalid_stale")
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  it "marks stale rows with a current completion certificate as certified" do
    document = JSON.parse({
      count: 2,
      rows:  [
        {id: "src/a.rs::function::changed", recorded_status: "ported"},
        {id: "src/b.rs::function::pending", recorded_status: "ported"},
      ],
    }.to_json)
    inventory = JSON.parse({
      rows: [
        {id: "src/a.rs::function::changed", subject: {kind: "function", name: "changed"},
         decision: {recorded_status: "ported"}, references: [] of String},
        {id: "src/b.rs::function::pending", subject: {kind: "function", name: "pending"},
         decision: {recorded_status: "ported"}, references: [] of String},
      ],
    }.to_json)
    evidence = "e" * 64
    result = Porting::App::StaleReport.report(document, inventory, nil, {"src/a.rs::function::changed" => evidence})
    result["count"].as_i.should eq(2)
    result["pending"].as_i.should eq(1)
    result["certified"].as_i.should eq(1)
    result["missing_policies"].as_i.should eq(1)
    row = result["rows"].as_a.find { |entry| entry["id"].as_s == "src/a.rs::function::changed" }
    row.should_not be_nil
    row.not_nil!["state"].as_s.should eq("certified")
    row.not_nil!["certified"].as_bool.should be_true
    row.not_nil!["evidence_sha256"].as_s.should eq(evidence)
    row.not_nil!["actions"].as_a.should be_empty
  end
end

describe "porting scope update" do
  it "updates workflow planning scope and refresh from emitted artifacts" do
    directory = File.tempname("porting-scope-update-spec")
    begin
      project = File.join(directory, "project")
      Dir.mkdir_p(File.join(project, "refresh"))
      config = File.join(project, "porting.json")
      File.write(config, {
        version:     1,
        source_root: ".",
        target_root: ".",
        inventory:   {format: "json", path: "ledger.json"},
        workflow:    {planning: {scope: ["old::function::Old"]}},
      }.to_json)
      scope = File.join(project, "refresh", "scope.json")
      File.write(scope, ["b::function::B", "a::function::A", "a::function::A"].to_json)
      refresh = File.join(project, "refresh", "refresh.json")
      refresh_doc = {
        workflow: {
          refresh: {
            old_manifest: {path: "old.json", sha256: "a" * 64},
            new_manifest: {path: "new.json", sha256: "b" * 64},
          },
        },
      }
      File.write(refresh, refresh_doc.to_json)
      original = File.read(config)

      status, stdout, stderr = AppRegression.run(project, "scope", "--from", File.dirname(scope), "--dry-run")
      status.should eq(0), stderr
      dry = JSON.parse(stdout)["result"]
      dry["dry_run"].as_bool.should be_true
      dry["changed"].as_bool.should be_true
      dry["scope_count"].as_i.should eq(2)
      dry["refresh_updated"].as_bool.should be_true
      File.read(config).should eq(original)

      status, stdout, stderr = AppRegression.run(project, "scope", "--from", File.dirname(scope))
      status.should eq(0), stderr
      result = JSON.parse(stdout)["result"]
      result["changed"].as_bool.should be_true
      result["dry_run"].as_bool.should be_false
      updated = JSON.parse(File.read(config))
      updated["source_root"].as_s.should eq(".")
      updated["inventory"]["path"].as_s.should eq("ledger.json")
      updated["workflow"]["planning"]["scope"].as_a.map(&.as_s).should eq(["a::function::A", "b::function::B"])
      updated["workflow"]["refresh"].should eq(JSON.parse(refresh_doc.to_json)["workflow"]["refresh"])

      status, stdout, stderr = AppRegression.run(project, "scope", "--from", File.dirname(scope))
      status.should eq(0), stderr
      JSON.parse(stdout)["result"]["changed"].as_bool.should be_false

      File.write(scope, "[]")
      status, stdout, stderr = AppRegression.run(project, "scope", "--scope", scope)
      status.should eq(2)
      stdout.should be_empty
      JSON.parse(stderr)["error"]["code"].as_s.should eq("invalid_scope")
    ensure
      FileUtils.rm_rf(directory)
    end
  end
end

describe "manifest discovery fingerprints" do
  it "records per-declaration content hashes when requested for vendor snapshots" do
    directory = File.tempname("porting-discovery-fingerprint-spec")
    begin
      Dir.mkdir_p(directory)
      File.write(File.join(directory, "sample.cs"), "public void Run() {}\n")
      data = JSON.parse({
        items: [{
          id:    "sample.cs::method::Run",
          kind:  "method",
          scope: "source",
          name:  "Run",
          file:  "sample.cs",
          span:  {start_byte: 0, end_byte: 20},
        }],
      }.to_json)
      kinds = Set{"method"}
      plain = Porting::App::Manifest.items(data, "source", false, kinds)
      plain.first.content_sha256.should be_nil
      fingerprinted = Porting::App::Manifest.items(data, "source", false, kinds, directory)
      expected = Digest::SHA256.hexdigest("public void Run() {}")
      fingerprinted.first.content_sha256.should eq(expected)
      snapshot = Porting::App::Manifest.discovery_snapshot(fingerprinted)
      snapshot["entities"].as_a.first["content_sha256"].as_s.should eq(expected)
      unprefixed = Porting::App::Manifest.discovery_snapshot(plain)
      unprefixed["entities"].as_a.first.as_h.has_key?("content_sha256").should be_false
    ensure
      FileUtils.rm_rf(directory)
    end
  end
end

{% if flag?(:porting_native) && flag?(:porting_sqlite) %}
  describe "native audit and reconciliation regressions" do
    it "fails closed on source syntax errors without publishing a partial baseline" do
      AppRegression.fixture do |root|
        File.write(File.join(root, "source", "bad.go"), "package demo\nfunc Lost( {\n")
        status, stdout, stderr = AppRegression.run(root, "baseline", "--language", "go", "--out", "baseline.json")
        status.should eq(1)
        stdout.should be_empty
        JSON.parse(stderr)["error"]["code"].as_s.should eq("discovery_incomplete")
        File.exists?(File.join(root, "baseline.json")).should be_false
      end
    end

    it "validates skipped and intentional divergence disposition requirements" do
      AppRegression.fixture do |root|
        status, _, stderr = AppRegression.run(root, "baseline", "--language", "go", "--out", "baseline.json")
        status.should eq(0), stderr
        path = File.join(root, "baseline.json")
        original = JSON.parse(File.read(path))
        row = original["rows"].as_a.first
        id = row["id"].as_s

        invalid = JSON.parse(original.to_json)
        invalid["rows"].as_a.first["decision"].as_h["recorded_status"] = JSON::Any.new("skipped")
        File.write(path, invalid.to_json)
        status, _, stderr = AppRegression.run(root, "audit", "--language", "go")
        status.should eq(1)
        errors = JSON.parse(stderr)["error"]["details"]["errors"].as_a.map(&.as_s)
        errors.should contain("#{id}: notes required when status=skipped")

        invalid = JSON.parse(original.to_json)
        decision = invalid["rows"].as_a.first["decision"].as_h
        decision["recorded_status"] = JSON::Any.new("intentional_divergence")
        decision["notes"] = JSON::Any.new("deliberate API difference")
        invalid["rows"].as_a.first.as_h["references"] = JSON.parse("[]")
        File.write(path, invalid.to_json)
        status, _, stderr = AppRegression.run(root, "audit", "--language", "go")
        status.should eq(1)
        errors = JSON.parse(stderr)["error"]["details"]["errors"].as_a.map(&.as_s)
        errors.should contain("#{id}: documentation reference required when status=intentional_divergence")

        File.write(File.join(root, "target", "divergences.md"), "# Divergences\n")
        invalid["rows"].as_a.first.as_h["references"] =
          JSON.parse([{role: "documentation", scheme: "path", locator: "divergences.md"}].to_json)
        File.write(path, invalid.to_json)
        status, stdout, stderr = AppRegression.run(root, "audit", "--language", "go")
        status.should eq(0), stderr
        JSON.parse(stdout)["result"]["ok"].as_bool.should be_true

        File.write(File.join(root, "divergences.md"), "# Outside target\n")
        invalid["rows"].as_a.first.as_h["references"] =
          JSON.parse([{role: "documentation", scheme: "path", locator: "../divergences.md"}].to_json)
        File.write(path, invalid.to_json)
        status, _, stderr = AppRegression.run(root, "audit", "--language", "go")
        status.should eq(1)
        errors = JSON.parse(stderr)["error"]["details"]["errors"].as_a.map(&.as_s)
        errors.should contain("#{id}: reference escapes target root: ../divergences.md")

        valid_skip = JSON.parse(original.to_json)
        skip_decision = valid_skip["rows"].as_a.first["decision"].as_h
        skip_decision["recorded_status"] = JSON::Any.new("skipped")
        skip_decision["notes"] = JSON::Any.new("not in the Crystal API")
        File.write(path, valid_skip.to_json)
        status, _, stderr = AppRegression.run(root, "audit", "--language", "go")
        status.should eq(0), stderr
      end
    end

    it "rejects placeholder references and malformed scopes" do
      AppRegression.fixture do |root|
        status, _, stderr = AppRegression.run(root, "baseline", "--language", "go", "--out", "baseline.json")
        status.should eq(0), stderr
        path = File.join(root, "baseline.json")
        baseline = JSON.parse(File.read(path))
        row = baseline["rows"].as_a.first
        row["decision"].as_h["recorded_status"] = JSON::Any.new("ported")
        row.as_h["references"] = JSON.parse([{role: "implementation", scheme: "path", locator: "-"}].to_json)
        File.write(path, baseline.to_json)
        status, stdout, stderr = AppRegression.run(root, "audit", "--language", "go")
        status.should eq(1)
        stdout.should be_empty
        JSON.parse(stderr)["error"]["code"].as_s.should eq("audit_failed")
        config_path = File.join(root, "porting.json")
        config = JSON.parse(File.read(config_path))
        config.as_h["workflow"] = JSON.parse({planning: {scope: [123]}}.to_json)
        File.write(config_path, config.to_json)
        status, _, stderr = AppRegression.run(root, "audit", "--language", "go")
        status.should eq(2)
        JSON.parse(stderr)["error"]["code"].as_s.should eq("invalid_scope")
      end
    end

    it "preserves configured scope and leaves config and outputs unchanged on failed reconciliation" do
      AppRegression.fixture do |root|
        status, _, stderr = AppRegression.run(root, "baseline", "--language", "go", "--out", "baseline.json")
        status.should eq(0), stderr
        id = JSON.parse(File.read(File.join(root, "baseline.json")))["rows"].as_a.first["id"].as_s
        File.write(File.join(root, "scope.json"), [id].to_json)
        config_path = File.join(root, "porting.json")
        config = JSON.parse(File.read(config_path))
        config.as_h["workflow"] = JSON.parse({planning: {scope: "scope.json"}}.to_json)
        File.write(config_path, config.to_json)
        original = File.read(config_path)
        File.write(File.join(root, "rules.yml"), "invalid: [\n")
        status, stdout, stderr = AppRegression.run(root, "reconcile", "--typed", "--source-language", "go", "--rules", "rules.yml", "--out", "generated")
        status.should eq(2)
        stdout.should be_empty
        JSON.parse(stderr)["error"]["code"].as_s.should eq("invalid_workflow_input")
        File.read(config_path).should eq(original)
        File.exists?(File.join(root, "generated")).should be_false
        File.write(File.join(root, "rules.yml"), "version: 1\n")
        status, _, stderr = AppRegression.run(root, "reconcile", "--typed", "--source-language", "go", "--rules", "rules.yml", "--out", "generated")
        status.should eq(0), stderr
        JSON.parse(File.read(config_path))["workflow"]["planning"]["scope"].as_a.map(&.as_s).should eq([id])
        File.file?(File.join(root, "generated", "report.json")).should be_true
        status, _, stderr = AppRegression.run(root, "worklist")
        status.should eq(0), stderr
      end
    end

    it "restores existing generated files when publication fails" do
      AppRegression.fixture do |root|
        status, _, stderr = AppRegression.run(root, "baseline", "--language", "go", "--out", "baseline.json")
        status.should eq(0), stderr
        File.write(File.join(root, "rules.yml"), "version: 1\n")
        config = File.join(root, "porting.json")
        original = File.read(config)
        generated = File.join(root, "generated")
        Dir.mkdir_p(File.join(generated, "target.entities.json"))
        File.write(File.join(generated, "source.entities.json"), "original source")
        File.write(File.join(generated, "report.json"), "original report")
        status, stdout, stderr = AppRegression.run(root, "reconcile", "--typed", "--source-language", "go", "--rules", "rules.yml", "--out", "generated")
        status.should eq(1)
        stdout.should be_empty
        JSON.parse(stderr)["error"]["code"].as_s.should eq("io_error")
        File.read(config).should eq(original)
        File.read(File.join(generated, "source.entities.json")).should eq("original source")
        File.read(File.join(generated, "report.json")).should eq("original report")
      end
    end

    it "normalizes file-backed planning scope without changing config or input fingerprint" do
      AppRegression.fixture do |root|
        status, _, stderr = AppRegression.run(root, "baseline", "--language", "go", "--out", "baseline.json")
        status.should eq(0), stderr
        File.write(File.join(root, "rules.yml"), "version: 1\n")
        status, _, stderr = AppRegression.run(root, "reconcile", "--typed", "--source-language", "go", "--rules", "rules.yml", "--out", "generated")
        status.should eq(0), stderr
        config_path = File.join(root, "porting.json")
        document = JSON.parse(File.read(config_path))
        scope = document["workflow"]["planning"]["scope"]
        File.write(File.join(root, "scope.json"), scope.to_json)
        inline_status, inline_stdout, inline_stderr = AppRegression.run(root, "plan")
        document["workflow"]["planning"].as_h["scope"] = JSON::Any.new("scope.json")
        File.write(config_path, document.to_json)
        original = File.read(config_path)
        file_status, file_stdout, file_stderr = AppRegression.run(root, "plan")
        file_status.should eq(inline_status)
        if file_status == 0
          JSON.parse(file_stdout)["result"].should eq(JSON.parse(inline_stdout)["result"])
          JSON.parse(file_stdout)["config_sha256"].as_s.should eq(Digest::SHA256.hexdigest(original))
        else
          JSON.parse(file_stderr)["error"]["code"].should eq(JSON.parse(inline_stderr)["error"]["code"])
          file_stderr.should_not contain("String to Array")
        end
        File.read(config_path).should eq(original)
      end
    end

    it "reuses the source include and exclude paths saved by baseline" do
      AppRegression.fixture do |root|
        File.write(File.join(root, "source", "other.go"), "package demo\nfunc Other() {}\n")
        status, _, stderr = AppRegression.run(root, "baseline", "--language", "go", "--include", "good.go", "--out", "baseline.json")
        status.should eq(0), stderr
        status, _, stderr = AppRegression.run(root, "audit", "--language", "go")
        status.should eq(0), stderr
      end
    end
  end
{% end %}

describe "manifest snapshots" do
  it "projects Crystal enum members as constants" do
    Porting::App::Catalog.canonical_kind("enum_member").should eq("constant")
  end

  it "includes Rust test declarations only when tests are requested" do
    data = JSON.parse({
      "files" => [
        {
          "path"         => "vendor/lib.rs",
          "language"     => "rust",
          "status"       => "ok",
          "declarations" => [
            {"kind" => "function", "name" => "run", "qualified_name" => "run", "file" => "vendor/lib.rs"},
            {"kind" => "function", "name" => "it_runs", "qualified_name" => "it_runs", "file" => "vendor/lib.rs"},
          ],
          "discovery_items" => [
            {"name" => "it_runs", "scope" => "test"},
          ],
        },
      ],
    }.to_json)

    compact = Porting::App::Manifest.snapshot(data)["entities"].as_a.map { |entry| entry["id"].as_s }
    full = Porting::App::Manifest.snapshot(data, include_tests: true)["entities"].as_a.map { |entry| entry["id"].as_s }

    compact.should eq(["vendor/lib.rs::function::run"])
    full.should eq(["vendor/lib.rs::function::run", "vendor/lib.rs::function::it_runs"])
  end
end
