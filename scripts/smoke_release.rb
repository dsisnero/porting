# frozen_string_literal: true

# Check an extracted release from outside its checkout.

require "fileutils"
require "json"
require "open3"
require "pathname"
require "tmpdir"

require_relative "../skills/porting-parity/scripts/resolve"

module SmokeRelease
  module_function

  def require!(condition, message)
    raise message unless condition
  end

  def run_cli(binary, root, env, command, *arguments)
    out, err, status = Open3.capture3(env, binary, command, *arguments, chdir: root.to_s)
    require!(status.success?, "porting #{command} failed: #{err}")
    response = JSON.parse(out)
    require!(response["version"] == 1 && response["command"] == command, response.inspect)
    response["result"]
  end

  def smoke(archive, version, platform)
    archive = Pathname.new(archive).expand_path
    Dir.mktmpdir("smoke-release-") do |temporary|
      root = Pathname.new(temporary)
      extracted = root.join("bundle")
      extracted.mkdir
      PortingResolver.extract_archive(archive, extracted)
      binary = PortingResolver.verify_bundle(extracted, version, platform)
      File.chmod(0o755, binary.to_s)
      env = ENV.to_h
      env.delete("PORTING_GRAMMAR_DIR")
      env.delete("CHIASMUS_GRAMMAR_DIR")

      run = lambda do |command, *arguments|
        run_cli(binary.to_s, root, env, command, *arguments)
      end

      expected = {
        "capability" => "porting.cli-v1",
        "protocol_version" => 1,
        "native_discovery" => true,
        "typed_extraction" => true,
        "sqlite" => true,
        "typed_reconcile" => true,
        "process_backend" => true,
        "process_verification" => !platform.start_with?("windows-")
      }
      capabilities = run.call("capabilities")
      expected.each do |key, value|
        require!(capabilities[key] == value, "Unexpected #{key}: #{capabilities}")
      end
      missing = ["baseline", "audit", "export", "reconcile"] - Array(capabilities["commands"])
      require!(missing.empty?, "Missing commands: #{missing.inspect}")

      FileUtils.mkdir_p(root.join("source").to_s)
      File.write(root.join("source/main.go").to_s, "package smoke\nfunc Add(a, b int) int { return a + b }\n")
      FileUtils.mkdir_p(root.join("target").to_s)
      File.write(root.join("target/other.cr").to_s, "def other : Int32\n  0\nend\n")
      File.write(root.join("porting.json").to_s, JSON.generate({
        "version" => 1,
        "source_root" => "source",
        "target_root" => "target",
        "inventory" => { "format" => "sqlite", "path" => "state/project" }
      }))
      baseline = root.join("baseline.json")
      result = run.call("baseline", "--config", "porting.json", "--language", "go", "--out", baseline.to_s)
      require!(result["rows"] == 1 && baseline.file?, result.inspect)
      FileUtils.mkdir_p(root.join("state").to_s)
      File.write(root.join("init.json").to_s, JSON.generate({
        "version" => 1, "store" => "project", "seed" => baseline.basename.to_s
      }))
      run.call("initialize", "--config", "porting.json", "--request", "init.json")
      audit = run.call("audit", "--config", "porting.json", "--language", "go")
      require!(audit["ok"] == true && audit["discovered"] == 1, audit.inspect)
      File.write(root.join("rules.yml").to_s, "version: 1\n")
      run.call("reconcile", "--typed", "--config", "porting.json", "--source-language", "go", "--rules", "rules.yml")
      worklist = run.call("worklist", "--config", "porting.json")
      units = Array(worklist["units"]).map { |unit| unit["id"] }
      require!(units == ["main.go::function::Add"], worklist.inspect)

      smoke_ruby_import(run, binary, root, env)
      smoke_csharp(run, root)
    end
  end

  def smoke_csharp(run, root)
    FileUtils.mkdir_p(root.join("csharp-source").to_s)
    File.write(root.join("csharp-source/Demo.cs").to_s, <<~CSHARP)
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
    CSHARP
    File.write(root.join("csharp-porting.json").to_s, JSON.generate({
      "version" => 1,
      "source_root" => "csharp-source",
      "target_root" => ".",
      "inventory" => { "format" => "sqlite", "path" => "csharp-state/project" }
    }))
    result = run.call("baseline", "--config", "csharp-porting.json", "--language", "csharp",
                      "--out", "csharp-baseline.json")
    rows = JSON.parse(root.join("csharp-baseline.json").read).fetch("rows")
    ids = rows.map { |row| row["id"] }
    expected = [
      "Demo.cs::type::Widget",
      "Demo.cs::constructor::Widget",
      "Demo.cs::method::Run",
      "Demo.cs::interface::IWidget",
      "Demo.cs::type::Mode",
      "Demo.cs::type::Pair",
      "Demo.cs::namespace::Demo",
    ]
    missing = expected - ids
    raw_kinds = rows.select { |row| row.dig("subject", "kind").to_s.start_with?("definition.") }
    require!(missing.empty? && raw_kinds.empty?, "C# baseline lost declarations: #{missing.inspect} #{raw_kinds.inspect}")
    require!(result["rows"] == rows.size, result.inspect)
    FileUtils.mkdir_p(root.join("csharp-state").to_s)
    File.write(root.join("csharp-init.json").to_s, JSON.generate({
      "version" => 1, "store" => "project", "seed" => "csharp-baseline.json"
    }))
    run.call("initialize", "--config", "csharp-porting.json", "--request", "csharp-init.json")
    audit = run.call("audit", "--config", "csharp-porting.json", "--language", "csharp")
    require!(audit["ok"] == true && audit["discovered"] == rows.size, audit.inspect)
  end

  def smoke_ruby_import(run, binary, root, env)
    FileUtils.mkdir_p(root.join("source/spec").to_s)
    File.write(root.join("source/spec/item_spec.rb").to_s, <<~'RUBY_SOURCE')
      module Smoke
        VALUE = 1
      end
      RSpec.describe('Smoke') do
        it('same') {}
        it('same') {}
        [1, 2].each { |value| it("uses #{value}") {} }
        it { true }
      end
    RUBY_SOURCE
    result = run.call("baseline", "--config", "porting.json", "--language", "ruby",
                      "--include-tests", "--out", "ruby-baseline.json")
    rows = JSON.parse(root.join("ruby-baseline.json").read).fetch("rows")
    tests = rows.select { |row| row.dig("subject", "kind") == "test" }
    require!(result["rows"] == 6 && tests.size == 4 && tests.map { |row| row["id"] }.uniq.size == 4,
             "Ruby source inventory dropped declarations: #{result}")
    expected = ["spec/item_spec.rb::namespace::Smoke", "spec/item_spec.rb::constant::Smoke::VALUE"]
    require!((expected - rows.map { |row| row["id"] }).empty?, "Ruby namespace/constant identities missing")

    legacy_id = "spec/item_spec.rb::module::LegacySmoke"
    File.write(root.join("legacy.tsv"), "source_api_id\tstatus\tcrystal_refs\tnotes\n" \
                                       "#{legacy_id}\tpartial\tother.cr\treviewed release fixture\n")
    File.write(root.join("import-map.json"), JSON.generate({
      "version" => 1, "mappings" => { legacy_id => expected.first }
    }))
    arguments = ["--config", "porting.json", "--baseline", "ruby-baseline.json",
                 "--tsv", "legacy.tsv", "--import-map", "import-map.json",
                 "--out", "ruby-merged.json", "--report", "import-review.json", "--require-complete"]
    imported = run.call("import", *arguments)
    require!(imported["migration_complete"] == true && imported["updated"] == 1, imported.inspect)
    reviewed = JSON.parse(root.join("import-review.json").read).fetch("result")
    require!(reviewed == imported && reviewed.dig("mapping_report", 0, "match_basis") == "import_map",
             "Published binary did not persist its reviewed import map")
    previous = root.join("ruby-merged.json").binread
    File.open(root.join("legacy.tsv"), "a") { |file| file.puts("spec/item_spec.rb::method::absent\tported\tother.cr\tpending") }
    out, err, status = Open3.capture3(env, binary.to_s, "import", *arguments, chdir: root.to_s)
    error = JSON.parse(err).fetch("error")
    require!(status.exitstatus == 1 && out.empty? && error["code"] == "import_incomplete",
             "Incomplete release import unexpectedly succeeded: #{out} #{err}")
    require!(root.join("ruby-merged.json").binread == previous, "Strict import overwrote published bytes")
    report = JSON.parse(root.join("import-review.json").read).fetch("result")
    require!(report["migration_complete"] == false && report.dig("untransferred_by_status", "ported") == 1,
             "Strict release import lost pending decisions")
  end
end

if $PROGRAM_NAME == __FILE__
  archive, version, platform = ARGV
  if platform.nil?
    warn "usage: smoke_release.rb <archive> <version> <platform>"
    exit 2
  end
  begin
    SmokeRelease.smoke(archive, version, platform)
  rescue StandardError => error
    warn "smoke release: #{error.message}"
    exit 1
  end
end
