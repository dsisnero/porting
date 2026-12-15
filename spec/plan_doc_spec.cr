require "./spec_helper"
require "../src/porting/app"
require "file_utils"

{% if flag?(:porting_sqlite) %}
  private def run_plan_doc(arguments : Array(String), chdir : String)
    target = {% if flag?(:win32) %} "porting.exe" {% else %} "porting" {% end %}
    executable = File.expand_path("../bin/#{target}", __DIR__)
    output = IO::Memory.new
    errors = IO::Memory.new
    status = Process.run(executable, arguments, output: output, error: errors, chdir: chdir)
    {status.exit_code, output.to_s, errors.to_s}
  end

  private PLAN_DOC_SEED = <<-JSON
    {
      "schema_version":1,
      "kinds":["function"],
      "baseline":{"source_revision":"abc123","source_manifest_sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","parser_mode":"tree-sitter"},
      "rows":[
        {"id":"main.go::function::Add","subject":{"kind":"function","name":"Add"},"decision":{"recorded_status":"missing"},"references":[]},
        {"id":"main.go::function::Sub","subject":{"kind":"function","name":"Sub"},"decision":{"recorded_status":"partial"},"references":[]}
      ]
    }
    JSON

  describe "plan-doc command" do
    it "initializes, mutates, renders, checks, exports, seeds and links the SQLite plan overlay" do
      directory = File.tempname("porting-plan-doc-spec")
      begin
        store = File.join(directory, "plans", "project")
        Dir.mkdir_p(File.join(directory, "plans"))
        Porting::SQLiteStore.seed(store, PLAN_DOC_SEED).receive.value!
        File.write(File.join(directory, "plans", "parity_rules.yml"), "version: 1\nsource_language: go\ntarget_language: crystal\n")
        config_path = File.join(directory, "porting.json")
        File.write(config_path, {
          version:     1,
          source_root: ".",
          target_root: ".",
          inventory:   {format: "sqlite", path: "plans/project"},
          workflow: {
            planning: {
              reconciliation: {
                source: "plans/generated/parity/go/source.entities.json",
                target: "plans/generated/parity/go/target.entities.json",
                rules:  "plans/parity_rules.yml",
              },
            },
          },
        }.to_json)

        status, stdout, stderr = run_plan_doc(["plan-doc", "--config", config_path, "--init"], directory)
        status.should eq(0), stderr
        JSON.parse(stdout)["command"].as_s.should eq("plan-doc")
        JSON.parse(stdout)["result"]["revision"]["number"].as_i.should eq(0)

        request_path = File.join(directory, "temp", "plan-request.json")
        Dir.mkdir_p(File.dirname(request_path))
        project_id = JSON.parse(stdout)["result"]["revision"]["project_id"].as_s
        File.write(request_path, {
          version:           1,
          operation_id:      "plan-1",
          expected_revision: {project_id: project_id, number: 0},
          dry_run:           false,
          patch: {
            focus: "Close parity gaps",
            add:   [
              {row_id: "main.go::function::Add", text: "finish"},
              {row_id: "main.go::function::Sub"},
            ],
          },
        }.to_json)
        status, stdout, stderr = run_plan_doc(["plan-doc", "--config", config_path, "--request", request_path], directory)
        status.should eq(0), stderr
        result = JSON.parse(stdout)["result"]
        result["dry_run"].as_bool.should be_false
        result["plan"]["focus"].as_s.should eq("Close parity gaps")
        result["plan"]["items"].as_a.map { |item| item["row_id"].as_s }.should eq(["main.go::function::Add", "main.go::function::Sub"])
        result["receipt"]["after_revision"]["number"].as_i.should eq(1)

        status, stdout, stderr = run_plan_doc(["plan-doc", "--config", config_path, "--out", "plans/parity.md"], directory)
        status.should eq(0), stderr
        plan_text = File.read(File.join(directory, "plans", "parity.md"))
        plan_text.should contain("# Parity plan")
        plan_text.should contain("Close parity gaps")
        plan_text.should contain("main.go::function::Add")
        plan_text.should contain("`missing`")
        plan_text.should contain("rows.md#row-")
        rows_text = File.read(File.join(directory, "plans", "generated", "parity", "go", "rows.md"))
        rows_text.should contain("main.go::function::Add")
        rows_text.should contain("Status: `partial`")

        status, stdout, stderr = run_plan_doc(["plan-doc", "--config", config_path, "--file", "plans/parity.md", "--check"], directory)
        status.should eq(0), stderr
        JSON.parse(stdout)["result"]["ok"].as_bool.should be_true

        File.write(File.join(directory, "plans", "parity.md"), plan_text + "\nmanual edit\n")
        status, stdout, stderr = run_plan_doc(["plan-doc", "--config", config_path, "--file", "plans/parity.md", "--check"], directory)
        status.should eq(1)
        stdout.should be_empty
        JSON.parse(stderr)["error"]["code"].as_s.should eq("plan_stale")

        export_path = File.join(directory, "plans", "generated", "parity", "plan.json")
        status, stdout, stderr = run_plan_doc(["plan-doc", "--config", config_path, "--export", export_path], directory)
        status.should eq(0), stderr
        export = JSON.parse(File.read(export_path))
        export["revision"].as_i.should eq(1)
        export["focus"].as_s.should eq("Close parity gaps")
        export["items"].as_a.size.should eq(2)

        status, stdout, stderr = run_plan_doc(["plan-doc", "--config", config_path, "--seed", export_path], directory)
        status.should eq(0), stderr
        JSON.parse(stdout)["result"]["items"].as_a.size.should eq(2)

        status, stdout, stderr = run_plan_doc(["plan-doc", "--config", config_path, "--link-id", "main.go::function::Add"], directory)
        status.should eq(0), stderr
        link = JSON.parse(stdout)["result"]
        link["markdown"].as_s.should eq("[main.go::function::Add](<generated/parity/go/rows.md##{link["anchor"].as_s}>)")

        status, stdout, stderr = run_plan_doc(["capabilities"], directory)
        status.should eq(0)
        JSON.parse(stdout)["result"]["commands"].as_a.map(&.as_s).should contain("plan-doc")
      ensure
        FileUtils.rm_rf(directory)
      end
    end
  end
{% end %}
