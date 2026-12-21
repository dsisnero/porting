require "./spec_helper"
require "file_utils"

private def run_porting(arguments : Array(String), chdir : String? = nil)
  target = {% if flag?(:win32) %} "porting.exe" {% else %} "porting" {% end %}
  executable = File.expand_path("../bin/#{target}", __DIR__)
  output = IO::Memory.new
  errors = IO::Memory.new
  status = Process.run(executable, arguments, output: output, error: errors, chdir: chdir)
  {status.exit_code, output.to_s, errors.to_s}
end

describe "porting" do
  it "uses its executable name in help" do
    status, stdout, stderr = run_porting(["--help"])
    status.should eq(0)
    stderr.should be_empty
    stdout.lines.first.should eq("Usage: porting capabilities")
  end

  it "reports protocol v1 and the compiled backend capabilities" do
    status, stdout, stderr = run_porting(["capabilities"])
    status.should eq(0)
    stderr.should be_empty
    response = JSON.parse(stdout)
    response["version"].as_i.should eq(1)
    response["command"].as_s.should eq("capabilities")
    result = response["result"]
    result["capability"].as_s.should eq("porting.cli-v1")
    result["commands"].as_a.map(&.as_s).should contain("inventory")
    result["native_discovery"].as_bool.should eq({{ flag?(:porting_native) }})
    result["sqlite"].as_bool.should eq({{ flag?(:porting_sqlite) }})
    result["typed_extraction"].as_bool.should eq({{ flag?(:porting_native) && flag?(:porting_sqlite) }})
    result["process_backend"].as_bool.should eq({{ flag?(:porting_process) }})
    {% if flag?(:win32) %}
      result["process_verification"].as_bool.should be_false
    {% elsif flag?(:porting_process) && (flag?(:darwin) || (flag?(:linux) && !flag?(:musl) && !flag?(:android))) %}
      result["process_verification"].as_bool.should be_true
    {% end %}
  end

  it "reads an inventory with paths relative to its versioned config" do
    directory = File.tempname("porting-spec")
    begin
      project = File.join(directory, "project")
      Dir.mkdir_p(project)
      File.write(File.join(project, "inventory.tsv"),
        "# source_id\tkind\tstatus\tcrystal_refs\ttarget_symbol\ttest_refs\tnotes\n" \
        "src/work.ts::function::work\tfunction\tmissing\t-\t-\t-\t-\n")
      path = File.join(project, "porting.json")
      config = {
        version:     1,
        source_root: ".",
        target_root: ".",
        inventory:   {format: "legacy_tsv", path: "inventory.tsv"},
      }.to_json
      File.write(path, config)

      status, stdout, stderr = run_porting(["inventory", "--config", path], chdir: directory)
      status.should eq(0)
      stderr.should be_empty
      response = JSON.parse(stdout)
      response["config_sha256"].as_s.should eq(Digest::SHA256.hexdigest(config))
      result = response["result"]
      result["row_count"].as_i.should eq(1)
      result["provenance"]["format"].as_s.should eq("legacy_tsv")
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  it "propagates the engine's versioned usage error and exit status" do
    status, stdout, stderr = run_porting(["inventory"])
    status.should eq(2)
    stdout.should be_empty
    response = JSON.parse(stderr)
    response["version"].as_i.should eq(1)
    response["command"].as_s.should eq("inventory")
    response["error"]["code"].as_s.should eq("usage_error")
  end
end

describe "porting app commands" do
  it "lists the app commands in help" do
    status, stdout, stderr = run_porting(["--help"])
    status.should eq(0)
    stderr.should be_empty
    stdout.should contain("baseline")
    stdout.should contain("audit")
    stdout.should contain("export")
  end

  it "reports export in capabilities" do
    status, stdout, stderr = run_porting(["capabilities"])
    status.should eq(0)
    stderr.should be_empty
    commands = JSON.parse(stdout)["result"]["commands"].as_a.map(&.as_s)
    commands.should contain("export")
    {% unless flag?(:porting_native) %}
      commands.should_not contain("baseline")
      commands.should_not contain("audit")
    {% end %}
  end

  it "exports the configured ledger as JSON" do
    directory = File.tempname("porting-export-spec")
    begin
      project = File.join(directory, "project")
      Dir.mkdir_p(File.join(project, "plans", "inventory"))
      inventory = File.join(project, "plans", "inventory", "go_baseline.json")
      File.write(inventory, {
        schema_version: 1,
        kinds:          ["function"],
        rows:           [{
          id:         "main.go::function::Add",
          subject:    {kind: "function", name: "Add"},
          decision:   {recorded_status: "missing"},
          references: [] of String,
        }],
      }.to_json)
      path = File.join(project, "porting.json")
      File.write(path, {
        version:     1,
        source_root: ".",
        target_root: ".",
        inventory:   {format: "json", path: "plans/inventory/go_baseline.json"},
      }.to_json)
      exported = File.join(project, "exported.json")

      status, stdout, stderr = run_porting(["export", "--config", path, "--out", exported])
      status.should eq(0)
      stderr.should be_empty
      JSON.parse(stdout)["result"]["rows"].as_i.should eq(1)
      JSON.parse(File.read(exported))["rows"].as_a.size.should eq(1)
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  {% unless flag?(:porting_native) %}
    it "requires a native build for baseline" do
      status, stdout, stderr = run_porting(["baseline"])
      status.should eq(3)
      stdout.should be_empty
      JSON.parse(stderr)["error"]["code"].as_s.should eq("capability_unavailable")
    end
  {% end %}
end

{% if flag?(:porting_native) %}
  if ENV["PORTING_GRAMMAR_DIR"]? || Dir.exists?(File.expand_path("../grammars", __DIR__))
    describe "porting parity commands" do
      it "generates a baseline, seeds the store and audits the ledger" do
        directory = File.tempname("porting-parity-spec")
        begin
          project = File.join(directory, "project")
          Dir.mkdir_p(File.join(project, "source"))
          File.write(File.join(project, "source", "main.go"),
            "package demo\n\nfunc Add(a int, b int) int { return a + b }\n")
          config = File.join(project, "porting.json")
          File.write(config, {
            version:     1,
            source_root: "source",
            target_root: ".",
            inventory:   {format: "sqlite", path: "plans/project"},
          }.to_json)
          baseline = File.join(project, "plans", "inventory", "go_baseline.json")

          status, stdout, stderr = run_porting(
            ["baseline", "--config", config, "--language", "go", "--out", baseline],
            chdir: project,
          )
          status.should eq(0)
          stderr.should be_empty
          JSON.parse(stdout)["result"]["rows"].as_i.should eq(1)
          File.file?(baseline).should be_true

          request = File.join(project, "init.json")
          File.write(request, {version: 1, store: "project",
                               seed: "plans/inventory/go_baseline.json"}.to_json)
          status, _stdout, stderr = run_porting(
            ["initialize", "--config", config, "--request", request],
            chdir: project,
          )
          status.should eq(0)
          stderr.should be_empty

          status, stdout, stderr = run_porting(["audit", "--config", config, "--language", "go"], chdir: project)
          status.should eq(0)
          stderr.should be_empty
          result = JSON.parse(stdout)["result"]
          result["rows"].as_i.should eq(1)
          result["missing"].as_a.should be_empty
          result["errors"].as_a.should be_empty
        ensure
          FileUtils.rm_rf(directory)
        end
      end
    end

    it "only requires rows for symbols in the configured planning scope" do
      directory = File.tempname("porting-scope-spec")
      begin
        project = File.join(directory, "project")
        Dir.mkdir_p(File.join(project, "source", "vendored"))
        File.write(File.join(project, "source", "main.go"),
          "package demo\n\nfunc Add(a int, b int) int { return a + b }\n")
        File.write(File.join(project, "source", "vendored", "lib.go"),
          "package demo\n\nfunc External() int { return 1 }\n")
        Dir.mkdir_p(File.join(project, "plans", "inventory"))
        baseline = File.join(project, "plans", "inventory", "go_baseline.json")
        File.write(baseline, {
          schema_version: 1,
          kinds:          ["function"],
          rows:           [
            {id:         "main.go::function::Add",
             subject:    {kind: "function", name: "Add"},
             decision:   {recorded_status: "missing"},
             references: [] of String},
          ],
        }.to_json)

        config = File.join(project, "porting.json")
        File.write(config, {
          version:     1,
          source_root: "source",
          target_root: ".",
          inventory:   {format: "sqlite", path: "plans/project"},
        }.to_json)
        request = File.join(project, "init.json")
        File.write(request, {version: 1, store: "project",
                             seed: "plans/inventory/go_baseline.json"}.to_json)
        status, _stdout, stderr = run_porting(
          ["initialize", "--config", config, "--request", request],
          chdir: project,
        )
        status.should eq(0)
        stderr.should be_empty

        status, stdout, stderr = run_porting(["audit", "--config", config, "--language", "go"], chdir: project)
        status.should eq(1)
        stdout.should be_empty
        JSON.parse(stderr)["error"]["details"]["missing"].as_a.map(&.as_s)
          .should contain("vendored/lib.go::function::External")

        scoped_config = File.join(project, "porting-scoped.json")
        File.write(scoped_config, {
          version:     1,
          source_root: "source",
          target_root: ".",
          inventory:   {format: "sqlite", path: "plans/project"},
          workflow:    {planning: {scope: ["main.go::function::Add"]}},
        }.to_json)

        status, stdout, stderr = run_porting(
          ["audit", "--config", scoped_config, "--language", "go"],
          chdir: project,
        )
        status.should eq(0)
        stderr.should be_empty
        result = JSON.parse(stdout)["result"]
        result["rows"].as_i.should eq(1)
        result["discovered"].as_i.should eq(1)
        result["missing"].as_a.should be_empty
        result["stale"].as_a.should be_empty
        result["warnings"].as_a.should be_empty

        scope_file = File.join(project, "plans", "inventory", "rust_scope.json")
        File.write(scope_file, ["main.go::function::Add"].to_json)
        file_scoped_config = File.join(project, "porting-file-scope.json")
        File.write(file_scoped_config, {
          version:     1,
          source_root: "source",
          target_root: ".",
          inventory:   {format: "sqlite", path: "plans/project"},
          workflow:    {planning: {scope: "plans/inventory/rust_scope.json"}},
        }.to_json)

        status, stdout, stderr = run_porting(
          ["audit", "--config", file_scoped_config, "--language", "go"],
          chdir: project,
        )
        status.should eq(0)
        stderr.should be_empty
        JSON.parse(stdout)["result"]["ok"].as_bool.should be_true

        unknown_scope = File.join(project, "porting-unknown-scope.json")
        File.write(unknown_scope, {
          version:     1,
          source_root: "source",
          target_root: ".",
          inventory:   {format: "sqlite", path: "plans/project"},
          workflow:    {planning: {scope: ["main.go::function::Missing"]}},
        }.to_json)
        status, stdout, stderr = run_porting(
          ["audit", "--config", unknown_scope, "--language", "go"],
          chdir: project,
        )
        status.should eq(1)
        stdout.should be_empty
        JSON.parse(stderr)["error"]["details"]["errors"].as_a.map(&.as_s)
          .should contain("scoped symbol not discovered: main.go::function::Missing")
      ensure
        FileUtils.rm_rf(directory)
      end
    end
  end
{% end %}

describe "porting import" do
  it "imports a legacy ledger by path and symbol" do
    directory = File.tempname("porting-import-spec")
    begin
      project = File.join(directory, "project")
      Dir.mkdir_p(File.join(project, "plans", "inventory"))
      baseline = File.join(project, "plans", "inventory", "go_baseline.json")
      File.write(baseline, {
        schema_version: 1,
        kinds:          ["function"],
        rows:           [
          {id:         "vendor/huh/form.go::function::NewForm",
           subject:    {kind: "function", name: "NewForm"},
           decision:   {recorded_status: "missing"},
           references: [] of String},
          {id:         "vendor/huh/form.go::function::NewGroup",
           subject:    {kind: "function", name: "NewGroup"},
           decision:   {recorded_status: "missing"},
           references: [] of String},
        ],
      }.to_json)
      legacy = File.join(project, "legacy.tsv")
      File.write(legacy, <<-TSV)
        id\tkind\tpath\tsymbol\tstatus\t-\tnotes
        vendor/huh/form.go:NewForm\tfunc\tvendor/huh/form.go\tNewForm\tported\t-\tported form
        TSV
      config = File.join(project, "porting.json")
      File.write(config, {version: 1, source_root: ".", target_root: "."}.to_json)
      merged = File.join(project, "merged.json")
      source_map = File.join(project, "source-map.json")
      File.write(source_map, {"vendor/huh/form.go" => "src/huh/form.cr"}.to_json)

      status, stdout, stderr = run_porting(
        ["import", "--config", config, "--baseline", baseline, "--tsv", legacy,
         "--out", merged, "--source-map", source_map],
      )
      status.should eq(0)
      stderr.should be_empty
      result = JSON.parse(stdout)["result"]
      result["matched"].as_i.should eq(1)
      result["unmatched"].as_a.should be_empty
      rows = JSON.parse(File.read(merged))["rows"].as_a
      form = rows.find { |row| row["id"].as_s.ends_with?("NewForm") }.not_nil!
      form["decision"]["recorded_status"].as_s.should eq("ported")
      form["decision"]["notes"].as_s.should eq("ported form")
      form["references"].as_a.size.should eq(1)
      form["references"][0]["locator"].as_s.should eq("src/huh/form.cr")
      rows.find { |row| row["id"].as_s.ends_with?("NewGroup") }.not_nil!["decision"]["recorded_status"].as_s.should eq("missing")
    ensure
      FileUtils.rm_rf(directory)
    end
  end
end

describe "porting import nested legacy names" do
  it "matches unique bare const and nested class members by path, kind and suffix" do
    directory = File.tempname("porting-import-suffix-spec")
    begin
      project = File.join(directory, "project")
      Dir.mkdir_p(File.join(project, "plans"))
      baseline = File.join(project, "baseline.json")
      File.write(baseline, {
        schema_version: 1,
        kinds:          ["constant", "type", "method"],
        rows:           [
          {id: "src/debugger/PDFDebugger.java::constant::LoadAndSave.LARGE_SIZE_TEST_FILE",
           subject: {kind: "constant", name: "LoadAndSave.LARGE_SIZE_TEST_FILE"},
           decision: {recorded_status: "missing"}, references: [] of String},
          {id: "src/debugger/PDFDebugger.java::type::PDFDebugger.DocumentOpener",
           subject: {kind: "type", name: "PDFDebugger.DocumentOpener"},
           decision: {recorded_status: "missing"}, references: [] of String},
          {id: "src/debugger/PDFDebugger.java::method::PDFDebugger.DocumentOpener.open",
           subject: {kind: "method", name: "PDFDebugger.DocumentOpener.open"},
           decision: {recorded_status: "missing"}, references: [] of String},
          {id: "src/debugger/Other.java::type::OuterA.Script",
           subject: {kind: "type", name: "OuterA.Script"},
           decision: {recorded_status: "missing"}, references: [] of String},
          {id: "src/debugger/Other.java::type::OuterB.Script",
           subject: {kind: "type", name: "OuterB.Script"},
           decision: {recorded_status: "missing"}, references: [] of String},
        ],
      }.to_json)
      legacy = File.join(project, "legacy.tsv")
      File.write(legacy, <<-TSV)
        source_id\tkind\tstatus\tcrystal_refs\tnotes
        src/debugger/PDFDebugger.java::const::LARGE_SIZE_TEST_FILE\tconst\tported\tsrc/debugger.cr\tconst ported
        src/debugger/PDFDebugger.java::class::DocumentOpener\tclass\tpartial\tsrc/document_opener.cr\tclass partial
        src/debugger/PDFDebugger.java::method::DocumentOpener.open\tmethod\tported\tsrc/document_opener.cr\tmethod ported
        src/debugger/Other.java::class::Script\tclass\tported\tsrc/other.cr\tambiguous
        TSV
      config = File.join(project, "porting.json")
      File.write(config, {version: 1, source_root: ".", target_root: "."}.to_json)
      merged = File.join(project, "merged.json")
      report_path = File.join(project, "report.json")

      status, stdout, stderr = run_porting(
        ["import", "--config", config, "--baseline", baseline, "--tsv", legacy, "--out", merged,
         "--report", report_path],
      )
      status.should eq(0), stderr
      stderr.should be_empty
      result = JSON.parse(stdout)["result"]
      result["matched"].as_i.should eq(3)
      result["updated"].as_i.should eq(3)
      result["unmatched"].as_a.map(&.as_s).should eq(["src/debugger/Other.java::class::Script"])
      rows = JSON.parse(File.read(merged))["rows"].as_a
      rows.find { |row| row["id"].as_s.ends_with?("LARGE_SIZE_TEST_FILE") }.not_nil!["decision"]["recorded_status"].as_s.should eq("ported")
      rows.find { |row| row["id"].as_s.ends_with?("PDFDebugger.DocumentOpener") }.not_nil!["decision"]["recorded_status"].as_s.should eq("partial")
      rows.find { |row| row["id"].as_s.ends_with?("PDFDebugger.DocumentOpener.open") }.not_nil!["decision"]["recorded_status"].as_s.should eq("ported")
      report = JSON.parse(File.read(report_path))["result"]
      matched = report["mapping_report"].as_a.select { |row| row["outcome"].as_s == "updated" }
      matched.map { |row| row["match_basis"].as_s }.should eq(["path_symbol_suffix", "path_symbol_suffix", "path_symbol_suffix"])
      unmatched = report["mapping_report"].as_a.find { |row| row["source_id"].as_s.ends_with?("::class::Script") }.not_nil!
      unmatched["reason"].as_s.should eq("ambiguous_identity")
      unmatched["candidates"].as_a.size.should eq(2)
    ensure
      FileUtils.rm_rf(directory)
    end
  end
end

describe "porting import generic owners" do
  it "matches legacy names that carry generic parameters" do
    directory = File.tempname("porting-import-generics-spec")
    begin
      project = File.join(directory, "project")
      Dir.mkdir_p(project)
      baseline = File.join(project, "baseline.json")
      File.write(baseline, {
        schema_version: 1,
        kinds:          ["method"],
        rows:           [
          {id:         "src/generator.rs::method::Generator.impl_fast_loop",
           subject:    {kind: "method", name: "impl_fast_loop", owner: "Generator"},
           decision:   {recorded_status: "missing"},
           references: [] of String},
        ],
      }.to_json)
      legacy = File.join(project, "legacy.tsv")
      File.write(legacy, <<-TSV)
        source_id\tkind\tstatus\tcrystal_refs
        src/generator.rs::method::Generator<'a>.impl_fast_loop\tmethod\tported\tsrc/generator.cr
        TSV
      config = File.join(project, "porting.json")
      File.write(config, {version: 1, source_root: ".", target_root: "."}.to_json)
      merged = File.join(project, "merged.json")

      status, stdout, stderr = run_porting(
        ["import", "--config", config, "--baseline", baseline, "--tsv", legacy, "--out", merged],
      )
      status.should eq(0)
      stderr.should be_empty
      result = JSON.parse(stdout)["result"]
      result["matched"].as_i.should eq(1)
      result["updated"].as_i.should eq(1)
      row = JSON.parse(File.read(merged))["rows"].as_a.first
      row["decision"]["recorded_status"].as_s.should eq("ported")
      row["references"].as_a.first["locator"].as_s.should eq("src/generator.cr")
    ensure
      FileUtils.rm_rf(directory)
    end
  end
end

describe "porting import documentation references" do
  it "records documentation refs for divergences without an implementation" do
    directory = File.tempname("porting-import-docs-spec")
    begin
      project = File.join(directory, "project")
      Dir.mkdir_p(File.join(project, "plans", "inventory"))
      File.write(File.join(project, "plans", "parity.md"), "# plan\n")
      baseline = File.join(project, "plans", "inventory", "go_baseline.json")
      File.write(baseline, {
        schema_version: 1,
        kinds:          ["function"],
        rows:           [
          {id:         "src/boxed.go::function::Boxed",
           subject:    {kind: "function", name: "Boxed"},
           decision:   {recorded_status: "missing"},
           references: [] of String},
        ],
      }.to_json)
      ledger = File.join(project, "legacy.tsv")
      File.write(ledger, <<-TSV)
        id	status	documentation_refs	notes
        src/boxed.go::function::Boxed	intentional_divergence	plans/parity.md	Crystal has no boxed type.
        TSV
      config = File.join(project, "porting.json")
      File.write(config, {version: 1, source_root: ".", target_root: "."}.to_json)
      merged = File.join(project, "merged.json")

      status, stdout, stderr = run_porting(
        ["import", "--config", config, "--baseline", baseline, "--tsv", ledger, "--out", merged],
      )
      status.should eq(0)
      stderr.should be_empty
      JSON.parse(stdout)["result"]["updated"].as_i.should eq(1)
      row = JSON.parse(File.read(merged))["rows"].as_a.first
      row["decision"]["recorded_status"].as_s.should eq("intentional_divergence")
      reference = row["references"].as_a.first
      reference["role"].as_s.should eq("documentation")
      reference["locator"].as_s.should eq("plans/parity.md")
    ensure
      FileUtils.rm_rf(directory)
    end
  end
end

describe "porting import comments and status mapping" do
  it "finds the header after a comment preamble and maps legacy statuses" do
    # `deferred` is not a canonical store status and must be mapped explicitly.
    directory = File.tempname("porting-import-preamble-spec")
    begin
      project = File.join(directory, "project")
      Dir.mkdir_p(File.join(project, "plans", "inventory"))
      baseline = File.join(project, "plans", "inventory", "go_baseline.json")
      File.write(baseline, {
        schema_version: 1,
        kinds:          ["function"],
        rows:           [
          {id:         "vendor/huh/form.go::function::NewForm",
           subject:    {kind: "function", name: "NewForm"},
           decision:   {recorded_status: "missing"},
           references: [] of String},
        ],
      }.to_json)
      legacy = File.join(project, "legacy.tsv")
      File.write(legacy, <<-TSV)
        # baseline=example@abc123 (v1.0.0)
        # source_id\tkind\tstatus\tcrystal_refs\tnotes
        vendor/huh/form.go::function::NewForm\tfunc\tdeferred\tsrc/huh/form.cr\tnot ported upstream
        TSV
      config = File.join(project, "porting.json")
      File.write(config, {version: 1, source_root: ".", target_root: "."}.to_json)
      merged = File.join(project, "merged.json")

      status, stdout, stderr = run_porting(
        ["import", "--config", config, "--baseline", baseline, "--tsv", legacy, "--out", merged],
      )
      status.should eq(0)
      stderr.should be_empty
      result = JSON.parse(stdout)["result"]
      result["matched"].as_i.should eq(1)
      result["updated"].as_i.should eq(0)
      result["invalid_status"].as_a.size.should eq(1)

      status, stdout, stderr = run_porting(
        ["import", "--config", config, "--baseline", baseline, "--tsv", legacy, "--out", merged,
         "--status-map", "deferred=ported"],
      )
      status.should eq(0)
      stderr.should be_empty
      result = JSON.parse(stdout)["result"]
      result["updated"].as_i.should eq(1)
      result["status_map"].as_h["deferred->ported"].as_i.should eq(1)
      row = JSON.parse(File.read(merged))["rows"].as_a.first
      row["decision"]["recorded_status"].as_s.should eq("ported")
      row["decision"]["notes"].as_s.should eq("not ported upstream")
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  it "rejects an unknown status mapping" do
    directory = File.tempname("porting-import-bad-map-spec")
    begin
      project = File.join(directory, "project")
      Dir.mkdir_p(project)
      baseline = File.join(project, "baseline.json")
      File.write(baseline, {schema_version: 1, kinds: [] of String, rows: [] of String}.to_json)
      legacy = File.join(project, "legacy.tsv")
      File.write(legacy, "id\tstatus\n")
      config = File.join(project, "porting.json")
      File.write(config, {version: 1, source_root: ".", target_root: "."}.to_json)

      status, stdout, stderr = run_porting(
        ["import", "--config", config, "--baseline", baseline, "--tsv", legacy,
         "--status-map", "deferred=bogus"],
      )
      status.should eq(2)
      stdout.should be_empty
      JSON.parse(stderr)["error"]["code"].as_s.should eq("invalid_status_map")
    ensure
      FileUtils.rm_rf(directory)
    end
  end
end

describe "porting import reference rewriting" do
  it "strips a reference prefix and expands directory references" do
    directory = File.tempname("porting-import-refs-spec")
    begin
      project = File.join(directory, "project")
      Dir.mkdir_p(File.join(project, "src", "foo"))
      File.write(File.join(project, "src", "foo", "a.cr"), "module A\nend\n")
      File.write(File.join(project, "src", "foo", "b.cr"), "module B\nend\n")
      File.write(File.join(project, "src", "bar.cr"), "module Bar\nend\n")
      baseline = File.join(project, "baseline.json")
      File.write(baseline, {
        schema_version: 1,
        scope:          {include_paths: ["."], exclude_patterns: [] of String},
        kinds:          ["function"],
        rows:           [
          {id:         "vendor/demo/lib.go::function::Run",
           subject:    {kind: "function", name: "Run"},
           decision:   {recorded_status: "missing"},
           references: [] of String},
        ],
      }.to_json)
      legacy = File.join(project, "legacy.tsv")
      File.write(legacy, <<-TSV)
        source_id\tstatus\tcrystal_refs
        vendor/demo/lib.go::function::Run\tported\tsrc/foo, src/bar.cr
        TSV
      config = File.join(project, "porting.json")
      File.write(config, {version: 1, source_root: ".", target_root: "src"}.to_json)
      merged = File.join(project, "merged.json")

      status, stdout, stderr = run_porting(
        ["import", "--config", config, "--baseline", baseline, "--tsv", legacy, "--out", merged,
         "--ref-prefix", "src/", "--expand-dir-refs"],
      )
      status.should eq(0)
      stderr.should be_empty
      references = JSON.parse(File.read(merged))["rows"].as_a.first["references"].as_a
      locators = references.map { |reference| reference["locator"].as_s }
      locators.should eq(["foo/a.cr", "foo/b.cr", "bar.cr"])
      references.each { |reference| reference["role"].as_s.should eq("implementation") }
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  it "splits declaration-ID references into a file and a target symbol" do
    directory = File.tempname("porting-import-id-refs-spec")
    begin
      project = File.join(directory, "project")
      Dir.mkdir_p(project)
      baseline = File.join(project, "baseline.json")
      File.write(baseline, {
        schema_version: 1,
        kinds:          ["function"],
        rows:           [
          {id:         "vendor/demo/align.go::function::Align",
           subject:    {kind: "function", name: "Align"},
           decision:   {recorded_status: "missing"},
           references: [] of String},
        ],
      }.to_json)
      legacy = File.join(project, "legacy.tsv")
      File.write(legacy, <<-TSV)
        source_id\tstatus\tcrystal_refs
        vendor/demo/align.go::function::Align\tported\tsrc/style.cr::method::Style.align_text_horizontal
        TSV
      config = File.join(project, "porting.json")
      File.write(config, {version: 1, source_root: ".", target_root: "src"}.to_json)
      merged = File.join(project, "merged.json")

      status, stdout, stderr = run_porting(
        ["import", "--config", config, "--baseline", baseline, "--tsv", legacy, "--out", merged,
         "--ref-prefix", "src/"],
      )
      status.should eq(0)
      stderr.should be_empty
      references = JSON.parse(File.read(merged))["rows"].as_a.first["references"].as_a
      references.size.should eq(2)
      references[0]["role"].as_s.should eq("implementation")
      references[0]["locator"].as_s.should eq("style.cr")
      references[0]["scheme"].as_s.should eq("path")
      references[1]["role"].as_s.should eq("target_symbol")
      references[1]["locator"].as_s.should eq("src/style.cr::method::Style.align_text_horizontal")
      references[1]["scheme"].as_s.should eq("symbol")
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  it "reports out-of-scope rows separately from ID drift" do
    directory = File.tempname("porting-import-scope-spec")
    begin
      project = File.join(directory, "project")
      Dir.mkdir_p(project)
      baseline = File.join(project, "baseline.json")
      File.write(baseline, {
        schema_version: 1,
        scope:          {include_paths: ["src"], exclude_patterns: [] of String},
        kinds:          ["function"],
        rows:           [
          {id:         "src/a.go::function::A",
           subject:    {kind: "function", name: "A"},
           decision:   {recorded_status: "missing"},
           references: [] of String},
        ],
      }.to_json)
      legacy = File.join(project, "legacy.tsv")
      File.write(legacy, <<-TSV)
        source_id\tstatus
        src/a.go::function::A\tported
        src/a.go::function::Nope\tmissing
        examples/x.go::function::X\tported
        TSV
      config = File.join(project, "porting.json")
      File.write(config, {version: 1, source_root: ".", target_root: "."}.to_json)
      merged = File.join(project, "merged.json")

      status, stdout, stderr = run_porting(
        ["import", "--config", config, "--baseline", baseline, "--tsv", legacy, "--out", merged],
      )
      status.should eq(0)
      stderr.should be_empty
      result = JSON.parse(stdout)["result"]
      result["unmatched"].as_a.map(&.as_s).should contain("examples/x.go::function::X")
      result["unmatched_outside_scope"].as_a.map(&.as_s).should eq(["examples/x.go::function::X"])
      result["unmatched_id_drift"].as_a.map(&.as_s).should eq(["src/a.go::function::Nope"])
      result["suggested_includes"].as_a.map(&.as_s).should eq(["examples"])
    ensure
      FileUtils.rm_rf(directory)
    end
  end
end

{% if flag?(:porting_native) && flag?(:porting_sqlite) %}
  if ENV["PORTING_GRAMMAR_DIR"]? || Dir.exists?(File.expand_path("../grammars", __DIR__))
    describe "porting vendor diff" do
      it "snapshots two git refs without touching the checkout" do
        directory = File.tempname("porting-vendor-diff-spec")
        begin
          project = File.join(directory, "project")
          vendor = File.join(project, "vendor")
          Dir.mkdir_p(File.join(vendor, "old"))
          File.write(File.join(vendor, "lib.go"), "package demo\n\nfunc Add(a int) int { return a }\n\nfunc Gone() {}\n")
          File.write(File.join(vendor, "old", "moved.go"), "package demo\n\nfunc Moved() {}\n")
          File.write(File.join(vendor, "data.json"), %({"version": 1}\n))
          git = ->(args : Array(String)) do
            output = IO::Memory.new
            status = Process.run("git", ["-C", vendor] + args, output: output, error: output)
            status.success? || raise "git #{args.join(" ")} failed: #{output.to_s}"
          end
          git.call(["init", "-q"])
          git.call(["config", "user.email", "spec@example.com"])
          git.call(["config", "user.name", "Spec"])
          git.call(["add", "."])
          git.call(["commit", "-q", "--no-verify", "-m", "vendor fixture v1"])
          git.call(["tag", "v1"])
          from = IO::Memory.new
          Process.run("git", ["-C", vendor, "rev-parse", "HEAD"], output: from)

          File.write(File.join(vendor, "lib.go"), "package demo\n\nfunc Add(a int64) int64 { return a }\n\nfunc New() {}\n")
          File.write(File.join(vendor, "data.json"), %({"version": 2}\n))
          File.delete(File.join(vendor, "old", "moved.go"))
          File.write(File.join(vendor, "moved.go"), "package demo\n\nfunc Moved(a int) {}\n")
          git.call(["add", "-A"])
          git.call(["commit", "-q", "--no-verify", "-m", "vendor fixture v2"])
          to = IO::Memory.new
          Process.run("git", ["-C", vendor, "rev-parse", "HEAD"], output: to)
          status_output = IO::Memory.new
          Process.run("git", ["-C", vendor, "status", "--porcelain"], output: status_output)

          Dir.mkdir_p(File.join(project, "plans", "inventory"))
          File.write(File.join(project, "plans", "inventory", "ledger.json"), {
            schema_version: 1,
            baseline:       {source_revision: "v1", source_manifest_sha256: "a" * 64,
                       parser_mode: "tree-sitter", parser_version: "1", tool: "porting", tool_version: "1"},
            scope: {include_paths: ["."], exclude_patterns: [] of String},
            kinds: ["function"],
            rows:  [
              {id: "lib.go::function::Add", subject: {kind: "function", name: "Add"},
               decision: {recorded_status: "ported"}, references: [] of String},
              {id: "lib.go::function::Gone", subject: {kind: "function", name: "Gone"},
               decision: {recorded_status: "ported"}, references: [] of String},
              {id: "old/moved.go::function::Moved", subject: {kind: "function", name: "Moved"},
               decision: {recorded_status: "ported"}, references: [] of String},
            ],
          }.to_json)
          config = File.join(project, "porting.json")
          File.write(config, {
            version:     1,
            source_root: "vendor",
            target_root: ".",
            inventory:   {format: "json", path: "plans/inventory/ledger.json"},
          }.to_json)

          status, stdout, stderr = run_porting(
            ["vendor-diff", "--config", config, "--language", "go",
             "--to", to.to_s.strip],
            chdir: project,
          )
          status.should eq(0), stderr
          stderr.should be_empty
          result = JSON.parse(stdout)["result"]
          result["from"].as_s.should eq("v1")
          result["ledger_revision"].as_s.should eq("v1")
          result["changed"].as_i.should eq(1)
          result["moved"].as_i.should eq(1)
          result["retired"].as_i.should eq(1)
          result["added"].as_i.should eq(1)
          result["units"].as_a.map { |unit| unit["change"].as_s }
            .should eq(["changed", "moved", "retired", "added"])
          files = result["files"]
          files["changed"].as_i.should eq(4)
          files["added"].as_i.should eq(1)
          files["deleted"].as_i.should eq(1)
          files["modified"].as_i.should eq(2)
          files["by_category"].as_h["data"].as_i.should eq(1)
          data_file = files["data_files"].as_a.find { |entry| entry["path"].as_s == "data.json" }
          data_file.should_not be_nil
          data_file.not_nil!["old_sha256"].as_s.should eq(Digest::SHA256.hexdigest("{\"version\": 1}\n"))
          data_file.not_nil!["new_sha256"].as_s.should eq(Digest::SHA256.hexdigest("{\"version\": 2}\n"))

          refresh_dir = File.join(project, "refresh")
          status, stdout, stderr = run_porting(
            ["vendor-diff", "--config", config, "--language", "go",
             "--from", from.to_s.strip, "--to", to.to_s.strip, "--emit-refresh", refresh_dir],
            chdir: project,
          )
          status.should eq(0), stderr
          stale = JSON.parse(File.read(File.join(refresh_dir, "stale-completion.json")))
          stale["version"].as_i.should eq(1)
          stale["count"].as_i.should eq(2)
          stale["rows"].as_a.size.should eq(2)
          row = stale["rows"].as_a.first
          row["id"].as_s.should eq("lib.go::function::Add")
          row["kind"].as_s.should eq("function")
          row["priority"].as_i.should eq(0)
          row["change"].as_s.should eq("changed")
          row["source_path"].as_s.should eq("lib.go")
          row["recorded_status"].as_s.should eq("ported")
          row["old_signature"].raw.nil?.should be_false
          row["new_signature"].raw.nil?.should be_false
          row["reasons"].as_a.map(&.as_s).should contain("signature changed")
          row["references"].as_a.should be_empty
          moved_row = stale["rows"].as_a.find { |entry| entry["change"].as_s == "moved" }
          moved_row.should_not be_nil
          moved_row.not_nil!["id"].as_s.should eq("moved.go::function::Moved")
          moved_row.not_nil!["old_id"].as_s.should eq("old/moved.go::function::Moved")
          moved_row.not_nil!["old_source_path"].as_s.should eq("old/moved.go")
          moved_row.not_nil!["priority"].as_i.should eq(1)
          stale["by_kind"].as_h["function"].as_i.should eq(2)
          stale["by_priority"].as_h["0"].as_i.should eq(1)
          stale["by_priority"].as_h["1"].as_i.should eq(1)
          request = JSON.parse(File.read(File.join(refresh_dir, "migrate-request.json")))
          mappings = request["mappings"].as_a.map { |pair| {pair["old_id"].as_s, pair["new_id"].as_s} }
          mappings.should contain({"old/moved.go::function::Moved", "moved.go::function::Moved"})

          File.write(File.join(vendor, "lib.go"), "package demo\n")
          File.delete(File.join(vendor, "moved.go"))
          git.call(["add", "-A"])
          git.call(["commit", "-q", "--no-verify", "-m", "vendor fixture v3"])
          removed = IO::Memory.new
          Process.run("git", ["-C", vendor, "rev-parse", "HEAD"], output: removed)
          retire_dir = File.join(project, "retire-refresh")
          status, stdout, stderr = run_porting(
            ["vendor-diff", "--config", config, "--language", "go",
             "--from", to.to_s.strip, "--to", removed.to_s.strip, "--emit-refresh", retire_dir],
            chdir: project,
          )
          status.should eq(0), stderr
          emitted = JSON.parse(stdout)["result"]["emit_refresh"]
          emitted["migrate"].as_s.should eq(File.join(retire_dir, "migrate-request.json"))
          request = JSON.parse(File.read(File.join(retire_dir, "migrate-request.json")))
          request["old_id"].as_s.should eq("lib.go::function::Add")
          request["new_id"].raw.should be_nil
          request["mappings"].as_a.should be_empty

          status_output.to_s.should be_empty
        ensure
          FileUtils.rm_rf(directory)
        end
      end
    end
  end
{% end %}

describe "porting vendor report" do
  it "classifies changed, retired and added declarations against the ledger" do
    directory = File.tempname("porting-vendor-report-spec")
    begin
      project = File.join(directory, "project")
      Dir.mkdir_p(File.join(project, "plans", "inventory"))
      inventory = File.join(project, "plans", "inventory", "ledger.json")
      File.write(inventory, {
        schema_version: 1,
        kinds:          ["function", "type", "test"],
        rows:           [
          {id: "src/a.rs::function::kept", subject: {kind: "function", name: "kept"},
           decision: {recorded_status: "ported"}, references: [] of String},
          {id: "src/a.rs::function::changed", subject: {kind: "function", name: "changed"},
           decision: {recorded_status: "ported"}, references: [] of String},
          {id: "src/a.rs::function::gone", subject: {kind: "function", name: "gone"},
           decision: {recorded_status: "ported"}, references: [] of String},
          {id: "src/old.rs::function::moved", subject: {kind: "function", name: "moved"},
           decision: {recorded_status: "ported"}, references: [] of String},
        ],
      }.to_json)
      old_snapshot = File.join(project, "old.entities.json")
      File.write(old_snapshot, {
        entities: [
          {id: "src/a.rs::function::kept", kind: "function", name: "kept", signature: "(a: i32)"},
          {id: "src/a.rs::function::changed", kind: "function", name: "changed", signature: "(a: i32)",
           content_sha256: "a" * 64},
          {id: "src/a.rs::function::gone", kind: "function", name: "gone", signature: "()"},
          {id: "src/old.rs::function::moved", kind: "function", name: "moved", signature: "()"},
        ],
      }.to_json)
      new_snapshot = File.join(project, "new.entities.json")
      File.write(new_snapshot, {
        entities: [
          {id: "src/a.rs::function::kept", kind: "function", name: "kept", signature: "(a: i32)"},
          {id: "src/a.rs::function::changed", kind: "function", name: "changed", signature: "(a: i64)",
           content_sha256: "b" * 64},
          {id: "src/a.rs::function::added", kind: "function", name: "added", signature: "(b: bool)"},
          {id: "src/new.rs::function::moved", kind: "function", name: "moved", signature: "()"},
          {id: "src/a.rs::test::helper", kind: "test", name: "helper", signature: "()"},
          {id: "benches/bench.rs::function::bench", kind: "function", name: "bench", signature: "()"},
        ],
      }.to_json)
      config = File.join(project, "porting.json")
      File.write(config, {
        version:     1,
        source_root: ".",
        target_root: ".",
        inventory:   {format: "json", path: "plans/inventory/ledger.json"},
      }.to_json)

      status, stdout, stderr = run_porting(
        ["vendor-report", "--config", config, "--old", old_snapshot, "--new", new_snapshot],
      )
      status.should eq(0)
      stderr.should be_empty
      result = JSON.parse(stdout)["result"]
      result["changed"].as_i.should eq(1)
      result["retired"].as_i.should eq(1)
      result["added"].as_i.should eq(1)
      result["added_outside_scope"].as_i.should eq(1)
      result["tracked_path_roots"].as_a.map(&.as_s).should eq(["src"])
      result["unchanged"].as_i.should eq(1)
      result["moved"].as_i.should eq(1)

      units = result["units"].as_a
      units.map { |unit| unit["id"].as_s }.should_not contain("benches/bench.rs::function::bench")
      units.map { |unit| unit["id"].as_s }.should eq([
        "src/a.rs::function::changed",
        "src/new.rs::function::moved",
        "src/a.rs::function::gone",
        "src/a.rs::function::added",
      ])
      units[0]["priority"].as_i.should eq(0)
      units[0]["old_signature"].as_s.should eq("(a: i32)")
      units[0]["new_signature"].as_s.should eq("(a: i64)")
      units[0]["old_content_sha256"].as_s.should eq("a" * 64)
      units[0]["new_content_sha256"].as_s.should eq("b" * 64)
      units[0]["reasons"].as_a.map(&.as_s).should contain("content changed")
      units[1]["change"].as_s.should eq("moved")
      units[1]["old_id"].as_s.should eq("src/old.rs::function::moved")
      units[2]["change"].as_s.should eq("retired")
      units[3]["change"].as_s.should eq("added")

      status, stdout, _stderr = run_porting(
        ["vendor-report", "--config", config, "--old", old_snapshot, "--new", new_snapshot, "--include-tests"],
      )
      status.should eq(0)
      JSON.parse(stdout)["result"]["units"].as_a.map { |unit| unit["id"].as_s }
        .should contain("src/a.rs::test::helper")

      status, stdout, _stderr = run_porting(
        ["vendor-report", "--config", config, "--old", old_snapshot, "--new", new_snapshot, "--include-untracked"],
      )
      status.should eq(0)
      untracked = JSON.parse(stdout)["result"]
      untracked["added"].as_i.should eq(2)
      untracked["added_outside_scope"].as_i.should eq(0)
      bench = untracked["units"].as_a.find { |unit| unit["id"].as_s == "benches/bench.rs::function::bench" }
      bench.should_not be_nil
      bench.not_nil!["in_scope"].as_bool.should be_false

      status, stdout, _stderr = run_porting(
        ["vendor-report", "--config", config, "--old", old_snapshot, "--new", new_snapshot, "--limit", "1"],
      )
      status.should eq(0)
      JSON.parse(stdout)["result"]["units"].as_a.size.should eq(1)
    ensure
      FileUtils.rm_rf(directory)
    end
  end
end

describe "porting worklist code-first filtering" do
  it "skips tests and namespaces unless they are requested" do
    directory = File.tempname("porting-worklist-kinds-spec")
    begin
      project = File.join(directory, "project")
      Dir.mkdir_p(File.join(project, "plans", "inventory"))
      inventory = File.join(project, "plans", "inventory", "go.json")
      File.write(inventory, {
        schema_version: 1,
        kinds:          ["function", "test", "namespace"],
        rows:           [
          {id: "src/a.go::function::A", subject: {kind: "function", name: "A"},
           decision: {recorded_status: "missing"}, references: [] of String},
          {id: "src/a_test.go::test::TestA", subject: {kind: "test", name: "TestA"},
           decision: {recorded_status: "missing"}, references: [] of String},
          {id: "src/a.go::namespace::inner", subject: {kind: "namespace", name: "inner"},
           decision: {recorded_status: "missing"}, references: [] of String},
        ],
      }.to_json)
      report = File.join(project, "report.json")
      File.write(report, {
        status:   "partial",
        mappings: [
          {source_id: "src/a.go::function::A", status: "unmapped_source", target_id: nil},
          {source_id: "src/a_test.go::test::TestA", status: "unmapped_source", target_id: nil},
          {source_id: "src/a.go::namespace::inner", status: "unmapped_source", target_id: nil},
        ],
        diagnostics: [] of String,
      }.to_json)
      config = File.join(project, "porting.json")
      File.write(config, {
        version:     1,
        source_root: ".",
        target_root: ".",
        inventory:   {format: "json", path: "plans/inventory/go.json"},
      }.to_json)

      status, stdout, stderr = run_porting(
        ["worklist", "--config", config, "--report", report],
      )
      status.should eq(0)
      stderr.should be_empty
      JSON.parse(stdout)["result"]["units"].as_a.map { |unit| unit["id"].as_s }
        .should eq(["src/a.go::function::A"])

      status, stdout, _stderr = run_porting(
        ["worklist", "--config", config, "--report", report, "--include-tests"],
      )
      status.should eq(0)
      JSON.parse(stdout)["result"]["units"].as_a.map { |unit| unit["id"].as_s }
        .should contain("src/a_test.go::test::TestA")
      JSON.parse(stdout)["result"]["units"].as_a.map { |unit| unit["id"].as_s }
        .should contain("src/a.go::namespace::inner")

      status, stdout, _stderr = run_porting(
        ["worklist", "--config", config, "--report", report, "--include-untracked"],
      )
      status.should eq(0)
      JSON.parse(stdout)["result"]["units"].as_a.map { |unit| unit["id"].as_s }
        .should contain("src/a.go::function::A")
    ensure
      FileUtils.rm_rf(directory)
    end
  end
end

describe "porting worklist" do
  it "prioritizes structural gaps without completion assessments" do
    directory = File.tempname("porting-worklist-spec")
    begin
      project = File.join(directory, "project")
      Dir.mkdir_p(File.join(project, "plans", "inventory"))
      inventory = File.join(project, "plans", "inventory", "go.json")
      File.write(inventory, {
        schema_version: 1,
        kinds:          ["function"],
        rows:           [
          {id: "src/a.go::function::A", subject: {kind: "function", name: "A"},
           decision: {recorded_status: "missing"}, references: [] of String},
          {id: "src/b.go::function::B", subject: {kind: "function", name: "B"},
           decision: {recorded_status: "missing"}, references: [] of String},
          {id: "src/c.go::function::C", subject: {kind: "function", name: "C"},
           decision: {recorded_status: "missing"}, references: [] of String},
          {id: "src/d.go::function::D", subject: {kind: "function", name: "D"},
           decision: {recorded_status: "ported"},
           references: [{role: "implementation", locator: "src/d.cr", scheme: "path"}]},
          {id: "src/e.go::function::E", subject: {kind: "function", name: "E"},
           decision: {recorded_status: "skipped", notes: "not in the Crystal API"}, references: [] of String},
          {id: "src/f.go::function::F", subject: {kind: "function", name: "F"},
           decision: {recorded_status: "intentional_divergence", notes: "different API"},
           references: [{role: "documentation", locator: "docs/divergences.md", scheme: "path"}]},
        ],
      }.to_json)
      report = File.join(project, "report.json")
      File.write(report, {
        status:   "partial",
        mappings: [
          {source_id: "src/d.go::function::D", status: "matched", target_id: "src/d.cr::method::D"},
          {source_id: "src/e.go::function::E", status: "matched", target_id: "src/e.cr::method::E"},
          {source_id: "src/f.go::function::F", status: "matched", target_id: "src/f.cr::method::F"},
          {source_id: "src/c.go::function::C", status: "matched", target_id: "src/c.cr::method::C"},
          {source_id: "src/b.go::function::B", status: "ambiguous", target_id: nil},
          {source_id: "src/a.go::function::A", status: "unmapped_source", target_id: nil},
        ],
        diagnostics: [] of String,
      }.to_json)
      config = File.join(project, "porting.json")
      File.write(config, {
        version:     1,
        source_root: ".",
        target_root: ".",
        inventory:   {format: "json", path: "plans/inventory/go.json"},
      }.to_json)

      status, stdout, stderr = run_porting(
        ["worklist", "--config", config, "--report", report],
      )
      status.should eq(0)
      stderr.should be_empty
      units = JSON.parse(stdout)["result"]["units"].as_a
      units.map { |unit| unit["id"].as_s }.should eq([
        "src/a.go::function::A",
        "src/b.go::function::B",
        "src/c.go::function::C",
      ])
      units.map { |unit| unit["priority"].as_i }.should eq([0, 1, 2])

      status, stdout, _stderr = run_porting(
        ["worklist", "--config", config, "--report", report, "--include-ported"],
      )
      status.should eq(0)
      included = JSON.parse(stdout)["result"]["units"].as_a.map { |unit| unit["id"].as_s }
      included.should contain("src/d.go::function::D")
      included.should_not contain("src/e.go::function::E")
      included.should_not contain("src/f.go::function::F")
    ensure
      FileUtils.rm_rf(directory)
    end
  end
end
