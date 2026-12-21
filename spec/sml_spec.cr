require "./spec_helper"
require "file_utils"

private def run_sml_porting(arguments : Array(String), chdir : String? = nil)
  target = {% if flag?(:win32) %} "porting.exe" {% else %} "porting" {% end %}
  executable = File.expand_path("../bin/#{target}", __DIR__)
  output = IO::Memory.new
  errors = IO::Memory.new
  status = Process.run(executable, arguments, output: output, error: errors, chdir: chdir)
  {status.exit_code, output.to_s, errors.to_s}
end

private def sml_grammar_directory : String?
  candidates = [
    ENV["PORTING_GRAMMAR_DIR"]?,
    ENV["CHIASMUS_GRAMMAR_DIR"]?,
    File.expand_path("../grammars", __DIR__),
  ].compact
  extension = {% if flag?(:darwin) %} "dylib" {% elsif flag?(:win32) %} "dll" {% else %} "so" {% end %}
  candidates.find { |directory| File.file?(File.join(directory, "libtree-sitter-sml.#{extension}")) }
end

{% if flag?(:porting_native) %}
  if grammar_dir = sml_grammar_directory
    describe "porting SML commands" do
      it "generates canonical SML baseline rows and audits the ledger" do
        directory = File.tempname("porting-sml-spec")
        begin
          project = File.join(directory, "project")
          Dir.mkdir_p(File.join(project, "source"))
          File.write(File.join(project, "source", "Demo.sml"), <<-SML)
            signature DEMO =
              sig
                type 'a channel
                exception Closed
                val send : 'a channel * 'a -> unit
                val recv : 'a channel -> 'a
              end

            structure Demo : DEMO =
              struct
                type 'a channel = int
                datatype 'a option = NONE | SOME of 'a
                exception Closed
                fun send (c, x) = let fun helper y = y in helper x end
                fun recv c = raise Closed
              end

            functor MapFn (X : DEMO) =
              struct
                fun map f x = f x
              end
            SML
          config = File.join(project, "porting.json")
          File.write(config, {
            version:     1,
            source_root: "source",
            target_root: ".",
            inventory:   {format: "sqlite", path: "plans/project"},
          }.to_json)
          baseline = File.join(project, "plans", "inventory", "sml_baseline.json")

          status, stdout, stderr = run_sml_porting(
            ["baseline", "--config", config, "--language", "sml", "--out", baseline,
             "--grammar-dir", grammar_dir],
            chdir: project,
          )
          status.should eq(0), stderr
          stderr.should be_empty
          JSON.parse(stdout)["result"]["rows"].as_i.should eq(15)
          rows = JSON.parse(File.read(baseline))["rows"].as_a
          ids = rows.map { |row| row["id"].as_s }.to_set
          ids.should contain("Demo.sml::interface::DEMO")
          ids.should contain("Demo.sml::type::DEMO.channel")
          ids.should contain("Demo.sml::constructor::DEMO.Closed")
          ids.should contain("Demo.sml::function::DEMO.send")
          ids.should contain("Demo.sml::function::DEMO.recv")
          ids.should contain("Demo.sml::namespace::Demo")
          ids.should contain("Demo.sml::type::Demo.channel")
          ids.should contain("Demo.sml::type::Demo.option")
          ids.should contain("Demo.sml::constructor::Demo.NONE")
          ids.should contain("Demo.sml::constructor::Demo.SOME")
          ids.should contain("Demo.sml::function::Demo.send")
          ids.should contain("Demo.sml::function::Demo.recv")
          ids.should contain("Demo.sml::namespace::MapFn")
          ids.should contain("Demo.sml::function::MapFn.map")
          ids.should_not contain("Demo.sml::function::Demo.helper")

          request = File.join(project, "init.json")
          File.write(request, {version: 1, store: "project",
                               seed: "plans/inventory/sml_baseline.json"}.to_json)
          status, _stdout, stderr = run_sml_porting(
            ["initialize", "--config", config, "--request", request],
            chdir: project,
          )
          status.should eq(0), stderr
          stderr.should be_empty

          status, stdout, stderr = run_sml_porting(
            ["audit", "--config", config, "--language", "sml", "--grammar-dir", grammar_dir],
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

      it "reconciles an SML discovery snapshot against Crystal with discovery-only diagnostics" do
        extension = {% if flag?(:darwin) %} "dylib" {% elsif flag?(:win32) %} "dll" {% else %} "so" {% end %}
        crystal_grammar = File.join(grammar_dir, "libtree-sitter-crystal.#{extension}")
        pending!("Crystal grammar not available") unless File.file?(crystal_grammar)

        directory = File.tempname("porting-sml-reconcile-spec")
        begin
          project = File.join(directory, "project")
          Dir.mkdir_p(File.join(project, "source"))
          Dir.mkdir_p(File.join(project, "target"))
          File.write(File.join(project, "source", "cml-sig.sml"), <<-SML)
            signature CML =
              sig
                val banner : string
              end
            SML
          File.write(File.join(project, "target", "cml.cr"), <<-CR)
            module CML
              def self.banner : String
                "demo"
              end
            end
            CR
          rules = File.join(project, "rules.yml")
          File.write(rules, "version: 1\nsource_language: sml\ntarget_language: crystal\nmatch_owner: false\n")
          config = File.join(project, "porting.json")
          File.write(config, {
            version:     1,
            source_root: "source",
            target_root: "target",
            inventory:   {format: "sqlite", path: "plans/project"},
            workflow: {
              planning: {
                reconciliation: {
                  source: "plans/generated/parity/sml/source.entities.json",
                  target: "plans/generated/parity/sml/target.entities.json",
                  rules:  "rules.yml",
                },
              },
            },
          }.to_json)
          baseline = File.join(project, "plans", "inventory", "sml_baseline.json")
          status, _stdout, stderr = run_sml_porting(
            ["baseline", "--config", config, "--language", "sml", "--out", baseline,
             "--grammar-dir", grammar_dir],
            chdir: project,
          )
          status.should eq(0), stderr
          request = File.join(project, "init.json")
          File.write(request, {version: 1, store: "project",
                               seed: "plans/inventory/sml_baseline.json"}.to_json)
          status, _stdout, stderr = run_sml_porting(
            ["initialize", "--config", config, "--request", request],
            chdir: project,
          )
          status.should eq(0), stderr

          status, stdout, stderr = run_sml_porting(
            ["reconcile", "--typed", "--config", config, "--source-language", "sml",
             "--target-language", "crystal", "--rules", rules, "--grammar-dir", grammar_dir],
            chdir: project,
          )
          status.should eq(0), stderr
          stderr.should be_empty
          result = JSON.parse(stdout)["result"]
          result["status"].as_s.should eq("partial")
          mapping = result["mappings"].as_a.find { |row| row["source_id"] == "cml-sig.sml::function::CML.banner" }
          mapping.should_not be_nil
          mapping.not_nil!["target_id"].as_s.should eq("cml.cr::method::CML.banner")
          diagnostics = result["diagnostics"].as_a
          diagnostics.should contain(
            JSON.parse({code: "missing_signature", side: "source", entity_id: "cml-sig.sml::function::CML.banner"}.to_json)
          )
        ensure
          FileUtils.rm_rf(directory)
        end
      end
    end
  end
{% end %}
