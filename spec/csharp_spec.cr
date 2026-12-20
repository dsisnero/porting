require "./spec_helper"
require "file_utils"

private def run_csharp_porting(arguments : Array(String), chdir : String? = nil)
  target = {% if flag?(:win32) %} "porting.exe" {% else %} "porting" {% end %}
  executable = File.expand_path("../bin/#{target}", __DIR__)
  output = IO::Memory.new
  errors = IO::Memory.new
  status = Process.run(executable, arguments, output: output, error: errors, chdir: chdir)
  {status.exit_code, output.to_s, errors.to_s}
end

private def csharp_grammar_directory : String?
  candidates = [
    ENV["PORTING_GRAMMAR_DIR"]?,
    ENV["CHIASMUS_GRAMMAR_DIR"]?,
    File.expand_path("../grammars", __DIR__),
  ].compact
  candidates.find do |directory|
    extension = {% if flag?(:darwin) %} "dylib" {% elsif flag?(:win32) %} "dll" {% else %} "so" {% end %}
    File.file?(File.join(directory, "libtree-sitter-csharp.#{extension}"))
  end
end

{% if flag?(:porting_native) %}
  if grammar_dir = csharp_grammar_directory
    describe "porting C# commands" do
      it "generates canonical C# baseline rows and audits the ledger" do
        directory = File.tempname("porting-csharp-spec")
        begin
          project = File.join(directory, "project")
          Dir.mkdir_p(File.join(project, "source"))
          File.write(File.join(project, "source", "Demo.cs"), <<-CS)
            namespace Demo
            {
                public class Widget
                {
                    public Widget() {}
                    public void Run() {}
                }

                public interface IWidget
                {
                    void Run();
                }

                public enum Mode { Fast, Safe }
                public record Pair(int Left, int Right);
            }
            CS
          config = File.join(project, "porting.json")
          File.write(config, {
            version:     1,
            source_root: "source",
            target_root: ".",
            inventory:   {format: "sqlite", path: "plans/project"},
          }.to_json)
          baseline = File.join(project, "plans", "inventory", "csharp_baseline.json")

          status, stdout, stderr = run_csharp_porting(
            ["baseline", "--config", config, "--language", "csharp", "--out", baseline,
             "--grammar-dir", grammar_dir],
            chdir: project,
          )
          status.should eq(0), stderr
          stderr.should be_empty
          JSON.parse(stdout)["result"]["rows"].as_i.should be >= 6
          rows = JSON.parse(File.read(baseline))["rows"].as_a
          ids = rows.map { |row| row["id"].as_s }.to_set
          ids.should contain("Demo.cs::type::Widget")
          ids.should contain("Demo.cs::constructor::Widget")
          ids.should contain("Demo.cs::method::Run")
          ids.should contain("Demo.cs::interface::IWidget")
          ids.should contain("Demo.cs::type::Mode")
          ids.should contain("Demo.cs::type::Pair")
          ids.should contain("Demo.cs::namespace::Demo")
          rows.each { |row| row["subject"]["kind"].as_s.should_not start_with("definition.") }

          request = File.join(project, "init.json")
          File.write(request, {version: 1, store: "project",
                               seed: "plans/inventory/csharp_baseline.json"}.to_json)
          status, _stdout, stderr = run_csharp_porting(
            ["initialize", "--config", config, "--request", request],
            chdir: project,
          )
          status.should eq(0), stderr
          stderr.should be_empty

          status, stdout, stderr = run_csharp_porting(
            ["audit", "--config", config, "--language", "csharp", "--grammar-dir", grammar_dir],
            chdir: project,
          )
          status.should eq(0), stderr
          stderr.should be_empty
          result = JSON.parse(stdout)["result"]
          result["ok"].as_bool.should be_true
          result["missing"].as_a.should be_empty
          result["stale"].as_a.should be_empty
        ensure
          FileUtils.rm_rf(directory)
        end
      end

      it "reconciles a C# source discovery snapshot with discovery-only diagnostics" do
        extension = {% if flag?(:darwin) %} "dylib" {% elsif flag?(:win32) %} "dll" {% else %} "so" {% end %}
        crystal_grammar = File.join(grammar_dir, "libtree-sitter-crystal.#{extension}")
        pending!("Crystal grammar not available") unless File.file?(crystal_grammar)

        directory = File.tempname("porting-csharp-reconcile-spec")
        begin
          project = File.join(directory, "project")
          Dir.mkdir_p(File.join(project, "source"))
          Dir.mkdir_p(File.join(project, "target"))
          File.write(File.join(project, "source", "Widget.cs"), <<-CS)
            namespace Demo
            {
                public class Widget
                {
                    public void Run() {}
                }
            }
            CS
          File.write(File.join(project, "target", "widget.cr"), <<-CR)
            class Widget
              def run
              end
            end
            CR
          rules = File.join(project, "rules.yml")
          File.write(rules, "version: 1\nsource_language: csharp\ntarget_language: crystal\nmatch_owner: true\n")
          config = File.join(project, "porting.json")
          File.write(config, {
            version:     1,
            source_root: "source",
            target_root: "target",
            inventory:   {format: "sqlite", path: "plans/project"},
            workflow: {
              planning: {
                reconciliation: {
                  source: "plans/generated/parity/csharp/source.entities.json",
                  target: "plans/generated/parity/csharp/target.entities.json",
                  rules:  "rules.yml",
                },
              },
            },
          }.to_json)
          baseline = File.join(project, "plans", "inventory", "csharp_baseline.json")
          status, _stdout, stderr = run_csharp_porting(
            ["baseline", "--config", config, "--language", "csharp", "--out", baseline,
             "--grammar-dir", grammar_dir],
            chdir: project,
          )
          status.should eq(0), stderr
          request = File.join(project, "init.json")
          File.write(request, {version: 1, store: "project",
                               seed: "plans/inventory/csharp_baseline.json"}.to_json)
          status, _stdout, stderr = run_csharp_porting(
            ["initialize", "--config", config, "--request", request],
            chdir: project,
          )
          status.should eq(0), stderr

          status, stdout, stderr = run_csharp_porting(
            ["reconcile", "--typed", "--config", config, "--source-language", "csharp",
             "--target-language", "crystal", "--rules", rules, "--grammar-dir", grammar_dir],
            chdir: project,
          )
          status.should eq(0), stderr
          stderr.should be_empty
          result = JSON.parse(stdout)["result"]
          result["status"].as_s.should eq("partial")
          mapping = result["mappings"].as_a.find { |row| row["source_id"] == "Widget.cs::method::Run" }
          mapping.should_not be_nil
          mapping.not_nil!["target_id"].as_s.should eq("widget.cr::method::Widget.run")
          diagnostics = result["diagnostics"].as_a
          diagnostics.should contain(
            JSON.parse({code: "missing_signature", side: "source", entity_id: "Widget.cs::method::Run"}.to_json)
          )
        ensure
          FileUtils.rm_rf(directory)
        end
      end
    end
  end
{% end %}
