# frozen_string_literal: true

# Verify a published skill ref against the archive GitHub serves for it.
#
# The skill is installed from a GitHub ref, and its resolver installs the
# `porting` binary from GitHub release assets. This gate checks both:
#
#   1. the source tarball at the ref contains exactly the committed
#      `skills/<skill>/` files, byte for byte;
#   2. the archived resolver tests pass from inside the extracted archive;
#   3. the archived resolver installs the host release from GitHub and the
#      installed binary reports the expected capabilities, when a release
#      ships the host bundle.
#
# Usage: ruby scripts/verify_skill_release.rb [<ref>]
#
# `<ref>` defaults to the latest release tag. Set `PORTING_REPO` to check
# another repository and `PORTING_SKILL` to check another skill directory.

require "digest"
require "digest/sha1"
require "fileutils"
require "json"
require "open3"
require "pathname"
require "tmpdir"

require_relative "../skills/porting-parity/scripts/resolve"

module VerifySkillRelease
  module_function

  def require!(condition, message)
    raise message unless condition
  end

  def latest_tag(gh, repo)
    tag = gh.capture("release", "view", "--repo", repo, "--json", "tagName", "--jq", ".tagName").strip
    require!(!tag.empty?, "#{repo} has no published release to verify.")
    tag
  end

  def tree_blobs(gh, repo, ref, prefix)
    tree = JSON.parse(gh.capture("api", "repos/#{repo}/git/trees/#{ref}?recursive=1"))
    require!(tree["truncated"] != true, "Git tree for #{ref} is truncated; verify a narrower ref.")
    blobs = Array(tree["tree"]).select do |entry|
      entry["type"] == "blob" && entry["path"].to_s.start_with?(prefix)
    end
    require!(!blobs.empty?, "#{ref} has no files under #{prefix}.")
    blobs.each_with_object({}) { |entry, result| result[entry["path"]] = entry["sha"] }
  end

  def blob_sha(path)
    data = File.binread(path.to_s)
    Digest::SHA1.hexdigest("blob #{data.bytesize}\0" + data)
  end

  def verify_archive(gh, repo, ref, prefix, expected, destination)
    archive = destination.dirname.join("source.tar.gz")
    File.open(archive.to_s, "wb") do |io|
      gh.fetch(io, "api", "repos/#{repo}/tarball/#{ref}")
    end
    destination.mkdir
    skipped = PortingResolver.extract_archive(archive, destination, skip_symlinks: true)
    roots = Dir.children(destination.to_s)
    require!(roots.length == 1, "Archive has unexpected roots: #{roots.sort.inspect}")
    root = destination.join(roots.first)
    found = {}
    Dir.glob(root.join("**", "*").to_s, File::FNM_DOTMATCH).sort.each do |path|
      next unless File.file?(path)
      relative = Pathname.new(path).relative_path_from(root).to_s
      found[relative] = blob_sha(path) if relative.start_with?(prefix)
    end
    differences = (expected.keys | found.keys).reject { |path| expected[path] == found[path] }.sort
    require!(differences.empty?, "Archive contents differ from #{ref}: #{differences.first(10).inspect}")
    note = skipped.zero? ? "" : " (#{skipped} symlink(s) skipped)"
    puts "tarball: #{found.length} files match #{prefix}#{note}"
    root
  end

  def verify_resolver_tests(root)
    out, err, status = Open3.capture3(
      "ruby", root.join("scripts/test_release_resolver.rb").to_s, chdir: root.to_s
    )
    require!(status.success?, "Archived resolver tests failed:\n#{out}#{err}")
    puts "resolver: archived fixtures pass"
  end

  def verify_installed_binary(root, repo, skill)
    resolver = root.join("skills", skill, "scripts", "resolve.rb")
    Dir.mktmpdir("verify-cache-") do |cache|
      env = {
        "PORTING_CACHE_DIR" => cache,
        "PORTING_REPO" => repo,
        "PORTING_VERSION" => nil
      }
      out, err, status = Open3.capture3(env, "ruby", resolver.to_s)
      unless status.success?
        require!(err.include?("No published release"), "Archived resolver failed:\n#{err}")
        puts "binary: skipped, #{err.strip}"
        return
      end
      binary = Pathname.new(out.strip)
      require!(binary.file?, "Resolver did not install a binary: #{out.inspect}")
      capabilities, capability_error, capability_status = Open3.capture3(binary.to_s, "capabilities")
      require!(capability_status.success?, "#{binary.basename} capabilities failed: #{capability_error}")
      reported = JSON.parse(capabilities)
      result = reported["result"] || {}
      expected = {
        "capability" => "porting.cli-v1",
        "protocol_version" => 1,
        "native_discovery" => true,
        "typed_extraction" => true,
        "sqlite" => true
      }
      expected.each do |key, value|
        require!(result[key] == value, "Unexpected #{key} from #{binary}: #{result}")
      end
      puts "binary: #{binary.basename} from GitHub release assets reports #{expected['capability']}"
    end
  end

  def main
    repo = ENV["PORTING_REPO"].to_s
    repo = "dsisnero/porting" if repo.empty?
    skill = ENV["PORTING_SKILL"].to_s
    skill = "porting-parity" if skill.empty?
    gh = PortingResolver::Gh.new
    ref = ARGV[0] || latest_tag(gh, repo)
    prefix = "skills/#{skill}/"
    expected = tree_blobs(gh, repo, ref, prefix)
    require!(expected.key?("#{prefix}SKILL.md"), "#{prefix}SKILL.md is missing from #{ref}.")
    Dir.mktmpdir("verify-skill-") do |temporary|
      root = verify_archive(gh, repo, ref, prefix, expected, Pathname.new(temporary).join("archive"))
      verify_resolver_tests(root)
      verify_installed_binary(root, repo, skill)
    end
    puts "#{ref}: skill archive verified for #{repo}"
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    VerifySkillRelease.main
  rescue StandardError => error
    warn "skill release check: #{error.message}"
    exit 1
  end
end
