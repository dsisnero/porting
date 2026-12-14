# frozen_string_literal: true

# Install and verify a bundled Porting release using the Ruby standard library.

require "digest"
require "fileutils"
require "json"
require "open3"
require "pathname"
require "rbconfig"
require "rubygems/package"
require "tmpdir"
require "zlib"

module PortingResolver
  MANIFEST = "porting-manifest.json"
  SHA256 = /\A[0-9a-fA-F]{64}\z/.freeze
  NAME = /\A[A-Za-z0-9_.-]+\z/.freeze
  VERSION = /\A[A-Za-z0-9][A-Za-z0-9_.+-]*\z/.freeze
  WINDOWS_DEVICE = /\A(?:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\..*)?\z/i.freeze

  class Error < StandardError; end

  # Talks to the GitHub CLI. Every failure becomes a PortingResolver::Error so
  # the wrappers can print one message instead of a backtrace.
  class Gh
    def initialize(binary = "gh")
      @binary = binary
    end

    def releases(repo)
      JSON.parse(capture("api", "repos/#{repo}/releases?per_page=100"))
    end

    def download(version, repo, names, dir)
      arguments = ["release", "download", version, "--repo", repo]
      names.each { |name| arguments << "--pattern" << name }
      arguments.push("--dir", dir)
      out, err, status = Open3.capture3(@binary, *arguments)
      # Progress belongs on stderr so the wrappers keep stdout to one path.
      $stderr.write(out) unless out.empty?
      $stderr.write(err) unless err.empty?
      raise Error, "gh release download #{version} failed" unless status.success?
    end

    def fetch(io, *arguments)
      raise Error, "gh #{arguments.join(' ')} failed" unless system(@binary, *arguments, out: io, err: $stderr)
    end

    def capture(*arguments)
      out, err, status = Open3.capture3(@binary, *arguments)
      unless status.success?
        detail = err.strip
        raise Error, detail.empty? ? "gh #{arguments.join(' ')} failed" : detail
      end
      out
    end
  end

  module_function

  def platform_name
    os = RbConfig::CONFIG["host_os"].to_s
    cpu = RbConfig::CONFIG["host_cpu"].to_s.downcase
    case os
    when /darwin/
      return "darwin-aarch64" if cpu.match?(/arm|aarch64/)
      return "darwin-x86_64" if cpu == "x86_64"
    when /linux/
      return "linux-x86_64" if cpu == "x86_64"
    when /mswin|mingw/
      return "windows-x86_64" if ["x64", "x86_64", "amd64"].include?(cpu)
    end
    raise Error, "Unsupported platform: #{os} #{cpu}"
  end

  def archive_name(target)
    "porting-#{target}.tar.gz"
  end

  def binary_name(target)
    target.start_with?("windows-") ? "porting.exe" : "porting"
  end

  def digest(path)
    sha = Digest::SHA256.new
    File.open(path, "rb") do |stream|
      buffer = String.new(capacity: 1024 * 1024)
      sha.update(buffer) while stream.read(1024 * 1024, buffer)
    end
    sha.hexdigest
  end

  def latest_version(repo, target, gh = Gh.new)
    archive = archive_name(target)
    releases = gh.releases(repo)
    raise Error, "Unexpected release list for #{repo}." unless releases.is_a?(Array)
    checked = []
    releases.each do |release|
      next unless release.is_a?(Hash)
      next if release["draft"] || release["prerelease"]
      tag = release["tag_name"]
      next unless tag.is_a?(String) && !tag.empty?
      assets = Array(release["assets"]).map { |asset| asset.is_a?(Hash) ? asset["name"] : nil }
      return tag if assets.include?(archive) && assets.include?("#{archive}.sha256")
      checked << tag
    end
    detail = checked.empty? ? "" : " Checked: #{checked.join(', ')}."
    raise Error, "No published release of #{repo} ships #{archive} and #{archive}.sha256.#{detail}"
  end

  def verify_bundle(root, version, target)
    root = Pathname.new(root.to_s)
    raise Error, "Bundle is missing: #{root}" unless root.directory?
    files = regular_files(root)
    manifest = files.delete(MANIFEST)
    raise Error, "Bundle is missing #{MANIFEST}." if manifest.nil?
    records = begin
      JSON.parse(File.read(manifest, encoding: "UTF-8"))
    rescue JSON::ParserError => error
      raise Error, "Invalid #{MANIFEST}: #{error.message}"
    end
    identity = records.is_a?(Hash) &&
      records["manifest_version"].is_a?(Integer) && records["manifest_version"] == 1 &&
      records["tool"] == "porting" && records["version"] == version && records["platform"] == target
    raise Error, "Invalid manifest identity for #{version} on #{target}." unless identity
    entries = records["files"]
    binary = binary_name(target)
    unless entries.is_a?(Hash) && files.key?(binary) && entries.keys.sort == files.keys.sort
      raise Error, "Manifest must list the executable and every bundled file exactly once."
    end
    files.each do |name, path|
      entry = entries[name]
      raise Error, "Invalid manifest entry for #{name}." unless entry.is_a?(Hash)
      size = entry["size"]
      checksum = entry["sha256"]
      raise Error, "Size mismatch for #{name}." unless size.is_a?(Integer) && size == File.size(path)
      unless checksum.is_a?(String) && SHA256.match?(checksum) && digest(path) == checksum.downcase
        raise Error, "SHA-256 mismatch for #{name}."
      end
    end
    files[binary]
  end

  def regular_files(root)
    root = Pathname.new(root.to_s)
    files = {}
    walk = lambda do |path|
      stat = File.lstat(path.to_s)
      raise Error, "Unexpected bundle entry: #{path}" unless stat.file? || stat.directory?
      if stat.file?
        files[path.relative_path_from(root).to_s] = path
      else
        Dir.children(path.to_s).sort.each { |child| walk.call(path.join(child)) }
      end
    end
    walk.call(root)
    files
  end

  def validate_entry!(name, seen)
    trimmed = name.sub(%r{\A\./}, "").chomp("/")
    parts = trimmed.split("/")
    if parts.empty? || parts.any? { |part| !NAME.match?(part) || part.end_with?(".") }
      raise Error, "Invalid archive path: #{name}"
    end
    raise Error, "Invalid archive path: #{name}" if parts.any? { |part| WINDOWS_DEVICE.match?(part) }
    key = trimmed.downcase
    raise Error, "Duplicate archive entry: #{name}" if seen.key?(key)
    seen[key] = true
    yield parts
  end

  # Extract a release bundle. Only directories and regular files are allowed;
  # source archives may pass skip_symlinks to ignore repository symlinks.
  def extract_archive(archive, root, skip_symlinks: false)
    root = Pathname.new(root.to_s)
    seen = {}
    skipped = 0
    Zlib::GzipReader.open(archive.to_s) do |gzip|
      Gem::Package::TarReader.new(gzip) do |tar|
        tar.each do |entry|
          name = entry.full_name
          # PAX metadata headers carry no payload; TarReader surfaces them.
          next if ["x", "g"].include?(entry.header.typeflag)
          if entry.directory?
            next if ["", ".", "./"].include?(name)
            validate_entry!(name, seen) { |parts| FileUtils.mkdir_p(root.join(*parts).to_s) }
          elsif entry.file?
            validate_entry!(name, seen) do |parts|
              path = root.join(*parts)
              FileUtils.mkdir_p(path.dirname.to_s)
              File.open(path.to_s, File::WRONLY | File::CREAT | File::EXCL | File::BINARY) do |file|
                IO.copy_stream(entry, file)
              end
            end
          elsif skip_symlinks && entry.symlink?
            skipped += 1
          else
            raise Error, "Unsupported archive entry: #{name}"
          end
        end
      end
    end
    skipped
  end

  def install(version, repo, target, cache_root, gh = Gh.new)
    unless VERSION.match?(version) && !version.end_with?(".") &&
        !(File::ALT_SEPARATOR && WINDOWS_DEVICE.match?(version))
      raise Error, "Invalid release version: #{version.inspect}"
    end
    parent = Pathname.new(cache_root.to_s).expand_path.join(version)
    FileUtils.mkdir_p(parent.to_s)
    dest = parent.join(target)
    # Verify outside the lock so an empty cache can be populated without
    # holding a platform lock during downloads. Recheck once the lock is held.
    cached = begin
      verify_bundle(dest, version, target)
    rescue Error
      nil
    end
    return cached if cached && (File::ALT_SEPARATOR || File.executable?(cached.to_s))

    archive = archive_name(target)
    staging = Pathname.new(Dir.mktmpdir(".#{target}-", parent.to_s))
    begin
      gh.download(version, repo, [archive, "#{archive}.sha256"], staging.to_s)
      validate_checksum(staging.join(archive), staging.join("#{archive}.sha256"))
      extracted = staging.join("bundle")
      extracted.mkdir
      extract_archive(staging.join(archive), extracted)
      binary = verify_bundle(extracted, version, target)
      File.chmod(0o755, binary.to_s)
      publish(extracted, dest, version, target, staging)
    ensure
      FileUtils.rm_rf(staging.to_s) if staging.exist?
    end
    dest.join(binary_name(target))
  end

  def validate_checksum(archive, checksum_file)
    raise Error, "Missing #{archive.basename}." unless archive.file?
    raise Error, "Missing #{checksum_file.basename}." unless checksum_file.file?
    fields = File.read(checksum_file, encoding: "ascii").split
    expected = fields[0].to_s
    listed = fields[1].to_s.sub(/\A\*/, "")
    unless fields.length == 2 && SHA256.match?(expected) && listed == archive.basename.to_s &&
        digest(archive) == expected.downcase
      raise Error, "Checksum mismatch for #{archive.basename}."
    end
  end

  def publish(extracted, dest, version, target, staging)
    File.open(dest.dirname.join(".#{target}.lock").to_s, File::RDWR | File::CREAT, 0o644) do |lock|
      lock.flock(File::LOCK_EX)
      cached = begin
        verify_bundle(dest, version, target)
      rescue Error
        nil
      end
      return cached if cached && (File::ALT_SEPARATOR || File.executable?(cached.to_s))
      File.rename(dest.to_s, staging.join("invalid-cache").to_s) if File.symlink?(dest.to_s) || dest.exist?
      File.rename(extracted.to_s, dest.to_s)
    end
  end

  def cache_root(env = ENV)
    root = env["PORTING_CACHE_DIR"].to_s
    return Pathname.new(root) unless root.empty?
    base = env["XDG_CACHE_HOME"].to_s
    base = File.join(Dir.home, ".cache") if base.empty?
    Pathname.new(base).join("porting")
  end

  def main(env = ENV, gh = Gh.new, out = $stdout)
    repo = env["PORTING_REPO"].to_s
    repo = "dsisnero/porting" if repo.empty?
    target = platform_name
    version = env["PORTING_VERSION"].to_s
    version = latest_version(repo, target, gh) if version.empty?
    binary = install(version, repo, target, cache_root(env), gh)
    out.puts(binary.to_s)
    binary
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    PortingResolver.main
  rescue PortingResolver::Error => error
    warn "porting resolver: #{error.message}"
    exit 1
  rescue StandardError => error
    warn "porting resolver: #{error.class}: #{error.message}"
    exit 1
  end
end
