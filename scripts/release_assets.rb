# frozen_string_literal: true

# Write the release manifest, gzip archive and checksum for one platform.
#
# Usage: ruby scripts/release_assets.rb --dist dist --platform darwin-aarch64 \
#          [--version v0.1.0] [--out .]

require "digest"
require "fileutils"
require "json"
require "optparse"
require "pathname"
require "rubygems/package"
require "zlib"

require_relative "release_bundle"

module ReleaseAssets
  MANIFEST = "porting-manifest.json"
  JUNK = /\A\._|\.DS_Store\z/.freeze

  module_function

  def entries(dist)
    Dir.glob(dist.join("**", "*").to_s, File::FNM_DOTMATCH).sort.each_with_object({}) do |path, files|
      next unless File.file?(path)
      relative = Pathname.new(path).relative_path_from(dist).to_s
      next if relative == MANIFEST || relative.split("/").any? { |part| JUNK.match?(part) }
      files[relative] = path
    end
  end

  def manifest(version, platform, files)
    grammars = files.keys.map { |name| File.basename(name) }.grep(/\Alibtree-sitter-/).sort
    {
      "manifest_version" => 1,
      "tool" => "porting",
      "version" => version,
      "platform" => platform,
      "capabilities" => {
        "porting" => ["cli-v1", "baseline", "audit", "export", "typed-reconcile"]
      },
      "grammars" => grammars,
      "files" => files.each_with_object({}) do |(name, path), records|
        records[name] = {
          "sha256" => Digest::SHA256.file(path).hexdigest,
          "size" => File.size(path)
        }
      end
    }
  end

  def write_archive(dist, destination, files)
    File.open(destination.to_s, "wb") do |file|
      Zlib::GzipWriter.wrap(file) do |gzip|
        Gem::Package::TarWriter.new(gzip) do |tar|
          files.each do |name, path|
            mode = File.stat(path).mode & 0o777
            mode |= 0o755 if File.basename(name).start_with?("porting")
            tar.add_file_simple(name, mode, File.size(path)) do |io|
              File.open(path, "rb") { |source| IO.copy_stream(source, io) }
            end
          end
        end
      end
    end
  end

  def run(dist, platform, version, out)
    dist = Pathname.new(dist)
    out = Pathname.new(out)
    raise "Missing dist directory: #{dist}" unless dist.directory?
    ReleaseBundle.run(dist, platform)
    files = entries(dist)
    raise "Missing executable in #{dist}" unless files.keys.any? { |name| File.basename(name) == "porting" || File.basename(name) == "porting.exe" }
    File.write(dist.join(MANIFEST).to_s, JSON.pretty_generate(manifest(version, platform, files)) + "\n")
    files[MANIFEST] = dist.join(MANIFEST).to_s
    archive = out.join("porting-#{platform}.tar.gz")
    write_archive(dist, archive, files.sort.to_h)
    checksum = Digest::SHA256.file(archive.to_s).hexdigest
    File.write("#{archive}.sha256", "#{checksum}  #{archive.basename}\n")
    archive
  end
end

if $PROGRAM_NAME == __FILE__
  options = { dist: "dist", out: ".", version: ENV["GITHUB_REF_NAME"].to_s }
  OptionParser.new do |parser|
    parser.banner = "usage: release_assets.rb --dist DIR --platform NAME [--version TAG] [--out DIR]"
    parser.on("--dist DIR") { |value| options[:dist] = value }
    parser.on("--platform NAME") { |value| options[:platform] = value }
    parser.on("--version TAG") { |value| options[:version] = value }
    parser.on("--out DIR") { |value| options[:out] = value }
  end.parse!
  options[:version] = "candidate" if options[:version].empty?
  begin
    raise "--platform is required" if options[:platform].nil?
    ReleaseAssets.run(options[:dist], options[:platform], options[:version], options[:out])
  rescue StandardError => error
    warn "release assets: #{error.message}"
    exit 1
  end
end
