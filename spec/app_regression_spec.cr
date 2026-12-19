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

{% if flag?(:porting_native) && flag?(:porting_sqlite) %}
  describe "Ruby source inventory CLI integration" do
    it "preserves setters, method receivers, repeated branches and nested literal eval declarations" do
      AppRegression.fixture do |root|
        File.delete(File.join(root, "source", "good.go"))
        File.write(File.join(root, "source", "coverage.rb"), <<-'RUBY')
          module InventoryProbe
            class Example
              def value=(value)
                @value = value
              end
              def self.render
                :class_method
              end
              def render
                :instance_method
              end
              class << self
                def call
                  :class_method
                end
              end
              def call
                :instance_method
              end
              if RUBY_ENGINE == "ruby"
                def branch
                  :first
                end
              else
                def branch
                  :second
                end
              end
              module_eval <<~'SOURCE'
                def embedded
                  :literal
                end
                class_eval <<~'INNER'
                  def nested
                    :nested_literal
                  end
                INNER
              SOURCE
            end
          end
          RUBY
        status, _stdout, stderr = AppRegression.run(root, "baseline", "--language", "ruby", "--out", "baseline.json")
        status.should eq(0), stderr
        rows = JSON.parse(File.read(File.join(root, "baseline.json")))["rows"].as_a
        methods = rows.select { |row| row["subject"]["kind"].as_s == "method" }
        names = methods.map { |row| row["subject"]["name"].as_s }
        methods.size.should eq(9)
        names.count(&.includes?("#value=")).should eq(1)
        names.count(&.includes?("render")).should eq(2)
        names.count(&.includes?("call")).should eq(2)
        names.count(&.includes?("branch")).should eq(2)
        names.count(&.includes?("#embedded")).should eq(1)
        names.count(&.includes?("#nested")).should eq(1)
        ids = methods.map { |row| row["id"].as_s }
        ids.uniq.size.should eq(ids.size)

        selected = ["#value=", ".render", "#render"].map do |suffix|
          methods.find { |row| row["subject"]["name"].as_s.ends_with?(suffix) } || raise "Missing #{suffix}"
        end
        legacy_ids = ["coverage.rb::method::legacy_setter", "coverage.rb::method::legacy_singleton", "coverage.rb::method::legacy_instance"]
        File.write(File.join(root, "legacy.tsv"), "source_id\tstatus\tcrystal_refs\tnotes\n" +
                                                  legacy_ids.map { |id| "#{id}\tpartial\tmain.cr\tRuby identity regression\n" }.join)
        mappings = legacy_ids.zip(selected).to_h { |id, row| {id, row["id"].as_s} }
        File.write(File.join(root, "import-map.json"), {version: 1, mappings: mappings}.to_json)
        status, stdout, stderr = AppRegression.run(root, "import", "--baseline", "baseline.json", "--tsv", "legacy.tsv",
          "--import-map", "import-map.json", "--out", "merged.json", "--report", "import-review.json", "--require-complete")
        status.should eq(0), stderr
        result = JSON.parse(stdout)["result"]
        result["migration_complete"].as_bool.should be_true
        result["updated"].as_i.should eq(3)
      end
    end
  end
{% end %}
