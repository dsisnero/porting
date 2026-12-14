# frozen_string_literal: true

# Exercise release validation with local bundles on each supported host OS.

require "digest"
require "fileutils"
require "json"
require "open3"
require "stringio"
require "tmpdir"
require "zlib"

require_relative "../skills/porting-parity/scripts/resolve"

$failures = 0

def test(name)
  FileUtils.rm_rf($fixtures.cache)
  yield
  print "."
rescue StandardError => error
  puts "\nFAIL #{name}: #{error.message}"
  error.backtrace.first(4).each { |line| puts "  #{line}" }
  $failures += 1
end

def real(path)
  File.realpath(path.to_s)
end

def assert(condition, message = "assertion failed")
  raise message unless condition
end

def assert_equal(expected, actual, message = nil)
  return if expected == actual
  raise(message || "expected #{expected.inspect}, got #{actual.inspect}")
end

def assert_raises(pattern)
  yield
rescue PortingResolver::Error => error
  raise "expected #{error.message.inspect} to match #{pattern.inspect}" unless pattern.match?(error.message)
  error
else
  raise "expected an error matching #{pattern.inspect}"
end

# Serves release metadata and copies prepared archives, replacing the GitHub CLI.
class FakeGh
  attr_reader :calls

  def initialize(downloads, releases = [])
    @downloads = downloads
    @releases = releases
    @calls = 0
  end

  def releases(_repo)
    @releases
  end

  def download(_version, _repo, _names, dir)
    @calls += 1
    Dir.children(@downloads).each do |name|
      FileUtils.cp(File.join(@downloads, name), File.join(dir, name))
    end
  end
end

class ResolverFixtures
  VERSION = "v0.1.0"

  attr_reader :root, :cache, :downloads, :cache_binary

  def initialize
    @root = Dir.mktmpdir("resolver-fixtures-")
    @cache = File.join(@root, "relative cache")
    @downloads = File.join(@root, "downloads")
    FileUtils.mkdir_p(@downloads)
  end

  def cleanup
    FileUtils.remove_entry(@root)
  end

  def archive_for(target)
    "porting-#{target}.tar.gz"
  end

  def fixture(target, change: nil, extra: nil, pax: false)
    binary = PortingResolver.binary_name(target)
    @cache_binary = File.join(@cache, VERSION, target, binary)
    @archive = archive_for(target)
    members = { binary => "fake-binary", "grammars/libtree-sitter-go" => "fake-grammar" }
    files = members.each_with_object({}) do |(name, data), result|
      result[name] = { "size" => data.bytesize, "sha256" => Digest::SHA256.hexdigest(data) }
    end
    manifest = {
      "manifest_version" => 1,
      "tool" => "porting",
      "version" => VERSION,
      "platform" => target,
      "files" => files
    }
    change&.call(manifest)
    members[PortingResolver::MANIFEST] = JSON.generate(manifest)
    members.merge!(extra) if extra
    archive = File.join(@downloads, @archive)
    write_archive(archive, members, pax: pax ? pax_global_header : nil)
    File.write("#{archive}.sha256", "#{PortingResolver.digest(archive)}  #{@archive}\n")
    archive
  end

  # A PAX global header, as git archive emits for GitHub source tarballs.
  def pax_global_header
    value = "#{Digest::SHA1.hexdigest('pax')}\n"
    payload = ""
    length = 0
    loop do
      payload = "#{length} comment=#{value}"
      break if payload.bytesize == length
      length = payload.bytesize
    end
    payload += "\0" * ((512 - payload.bytesize % 512) % 512)
    header = "\0".b * 512
    header[0, 10] = "pax_global"
    header[100, 8] = format("%07o\0", 0o644)
    header[108, 8] = format("%07o\0", 0)
    header[116, 8] = format("%07o\0", 0)
    header[124, 12] = format("%011o\0", payload.bytesize)
    header[136, 12] = format("%011o\0", 0)
    header[148, 8] = " " * 8
    header[156] = "g"
    header[257, 6] = "ustar\0"
    header[263, 2] = "00"
    header[148, 8] = format("%06o\0 ", header.bytes.sum)
    header + payload.b
  end

  def write_archive(path, members, pax: nil)
    body = StringIO.new
    Gem::Package::TarWriter.new(body) do |tar|
      members.each do |name, data|
        tar.add_file_simple(name, 0o644, data.bytesize) { |io| io.write(data) }
      end
    end
    File.open(path, "wb") do |file|
      Zlib::GzipWriter.wrap(file) do |gzip|
        gzip.write(pax) if pax
        gzip.write(body.string)
      end
    end
  end

  def resolve(target, gh = FakeGh.new(@downloads))
    PortingResolver.install(VERSION, "owner/repo", target, @cache, gh)
  end

  def release(tag, bundle: true, **flags)
    assets = bundle ? [archive_for(@target), "#{archive_for(@target)}.sha256"] : []
    { "tag_name" => tag, "draft" => false, "prerelease" => false,
      "assets" => assets.map { |name| { "name" => name } } }.merge(flags)
  end

  def run
    test("cache reuse, tamper detection and repair") do
      %w[linux-x86_64 windows-x86_64].each do |target|
        @target = target
        fixture(target)
        gh = FakeGh.new(@downloads)
        expected = real(resolve(target, gh).to_s)
        assert_equal(expected, real(@cache_binary))
        assert_equal(expected, real(resolve(target, gh).to_s))
        assert_equal(1, gh.calls, "#{target}: second resolve must reuse the cache")

        # Same size, so only the hash check can catch the change.
        File.write(@cache_binary, "tame-binary")
        assert_raises(/SHA-256 mismatch/) do
          PortingResolver.verify_bundle(File.dirname(@cache_binary), VERSION, target)
        end
        assert_equal("fake-binary", File.binread(resolve(target, gh).to_s))
        unlisted = File.join(File.dirname(@cache_binary), "unlisted.dll")
        File.write(unlisted, "")
        assert_equal(expected, real(resolve(target, gh).to_s))
        assert(!File.exist?(unlisted), "#{target}: unlisted file must be repaired away")
      end
    end

    test("a bad manifest is never published") do
      %w[linux-x86_64 windows-x86_64].each do |target|
        @target = target
        binary = PortingResolver.binary_name(target)
        cases = [
          [{ "manifest_version" => true }, /identity/],
          [{ "version" => "v0.0.0" }, /identity/],
          [{ "platform" => "darwin-aarch64" }, /identity/],
          [{ "files" => {} }, /exactly once/],
          [{ "files" => { binary => {}, "grammars/libtree-sitter-go" => {} } }, /Size mismatch/],
          [{ "files" => {
            binary => { "size" => 11, "sha256" => "0" * 64 },
            "grammars/libtree-sitter-go" => {
              "size" => 12, "sha256" => Digest::SHA256.hexdigest("fake-grammar")
            }
          } }, /SHA-256 mismatch/]
        ]
        cases.each do |change, pattern|
          fixture(target, change: ->(manifest) { manifest.merge!(change) })
          assert_raises(pattern) { resolve(target) }
          assert(!File.exist?(File.dirname(@cache_binary)), "#{target}: #{pattern} must leave no cache entry")
        end
      end
    end

    test("a bad outer checksum and traversal entries are rejected") do
      @target = "linux-x86_64"
      fixture(@target, extra: { "../../escaped" => "bad" })
      assert_raises(/Invalid archive path/) { resolve(@target) }
      assert(!File.exist?(File.dirname(@cache_binary)))
      assert(!File.exist?(File.join(@cache, VERSION, "escaped")))

      checksum = File.join(@downloads, "#{@archive}.sha256")
      File.write(checksum, "#{'0' * 64}  #{@archive}\n")
      assert_raises(/Checksum mismatch/) { resolve(@target) }
    end

    test("pax metadata headers are ignored") do
      @target = "linux-x86_64"
      fixture(@target, pax: true)
      assert_equal("fake-binary", File.binread(resolve(@target).to_s))
    end

    test("the wrapper prints one absolute path") do
      if File::ALT_SEPARATOR
        puts "\nskipped wrapper check on Windows (needs a POSIX shell)"
        next
      end
      target = PortingResolver.platform_name
      @target = target
      fixture(target)
      fake_bin = File.join(@root, "bin")
      FileUtils.mkdir_p(fake_bin)
      fake_gh = File.join(fake_bin, "gh")
      File.write(fake_gh, <<~SH)
        #!/bin/sh
        for argument do destination="$argument"; done
        cp "$FIXTURE_DIR"/* "$destination"
        echo "fixture downloaded"
      SH
      File.chmod(0o755, fake_gh)
      env = {
        "PORTING_VERSION" => VERSION,
        "PORTING_CACHE_DIR" => @cache,
        "FIXTURE_DIR" => @downloads,
        "PATH" => [fake_bin, ENV["PATH"]].join(File::PATH_SEPARATOR)
      }
      script = File.expand_path("../skills/porting-parity/scripts/resolve.sh", __dir__)
      out, err, status = Open3.capture3(env, "sh", script)
      assert(status.success?, "wrapper failed: #{err}")
      assert_equal([real(@cache_binary)], out.split("\n").map { |line| real(line) })
      assert(err.include?("fixture downloaded"), "gh output must stay on stderr")
    end

    test("concurrent installs publish one complete directory") do
      target = File::ALT_SEPARATOR ? "windows-x86_64" : "linux-x86_64"
      @target = target
      fixture(target)
      gh = FakeGh.new(@downloads)
      binaries = Array.new(4) { Thread.new { resolve(target, gh) } }.map { |thread| real(thread.value) }
      expected = real(@cache_binary)
      assert_equal([expected] * 4, binaries)
      assert_equal(expected, real(PortingResolver.verify_bundle(File.dirname(expected), VERSION, target)))
    end

    test("release selection skips releases without a bundle") do
      target = "linux-x86_64"
      @target = target
      releases = [
        release("skills-v0.9.0", bundle: false),
        release("v0.3.0", bundle: false).merge("draft" => true),
        release("v0.2.0").merge("prerelease" => true),
        release("v0.1.0")
      ]
      gh = FakeGh.new(@downloads, releases)
      assert_equal("v0.1.0", PortingResolver.latest_version("owner/repo", target, gh))

      releases[3] = release("v0.1.0", bundle: false)
      releases[3]["assets"] = [{ "name" => archive_for(target) }]
      assert_raises(/No published release/) do
        PortingResolver.latest_version("owner/repo", target, FakeGh.new(@downloads, releases))
      end
      assert_raises(/No published release/) do
        PortingResolver.latest_version("owner/repo", target, FakeGh.new(@downloads, []))
      end
    end

    test("main resolves through the release list") do
      target = PortingResolver.platform_name
      @target = target
      fixture(target)
      gh = FakeGh.new(@downloads, [release("skills-v0.9.0", bundle: false), release(VERSION)])
      out = StringIO.new
      env = { "PORTING_CACHE_DIR" => @cache, "PORTING_REPO" => "owner/repo" }
      PortingResolver.main(env, gh, out)
      assert_equal([real(@cache_binary)], out.string.split("\n").map { |line| real(line) })
    end
  end
end

$fixtures = ResolverFixtures.new
begin
  $fixtures.run
ensure
  $fixtures.cleanup
end

puts
puts "#{$failures.zero? ? 'OK' : "#{$failures} failure(s)"}"
exit($failures.zero? ? 0 : 1)
