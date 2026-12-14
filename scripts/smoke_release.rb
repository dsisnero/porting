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
    end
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
