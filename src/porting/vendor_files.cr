require "digest/sha256"
require "json"

# Summarizes non-declaration file changes between two vendor refs so data,
# configuration and fixture updates are visible beside declaration diffs.
module Porting::App::VendorFiles
  extend self

  private record Change, status : String, old_path : String?, path : String, category : String,
    raw_old : String?, raw_path : String

  DATA_EXTENSIONS = {".json", ".yaml", ".yml", ".toml", ".lock", ".csv", ".txt"}
  BUILD_FILES     = {"Cargo.toml", "Cargo.lock", "shard.yml", "shard.lock", "Makefile", "manifest.json"}
  TEST_SEGMENTS   = {"cassettes", "fixtures", "testdata", "tests", "spec", "benches", "examples"}

  def report(repo_root : String, source_relative : String, from_ref : String, to_ref : String,
             includes : Array(String) = [] of String, excludes : Array(String) = [] of String,
             sample_limit : Int32 = 20) : JSON::Any
    changes = diff_changes(repo_root, source_relative, from_ref, to_ref)
      .select { |change| in_scope?(change.path, includes, excludes) }
    counts = Hash(String, Int32).new(0)
    statuses = Hash(String, Int32).new(0)
    changes.each do |change|
      counts[change.category] = (counts[change.category] || 0) + 1
      statuses[change.status] = (statuses[change.status] || 0) + 1
    end
    data_files = changes.select(&.category.in?("data", "build")).map do |change|
      data_change(repo_root, from_ref, to_ref, change)
    end
    sample = changes.sort_by { |change| {change.path, change.status} }.first(sample_limit).map do |change|
      JSON.parse({
        "status"   => status_label(change.status),
        "path"     => change.path,
        "category" => change.category,
        "old_path" => change.old_path,
      }.to_json)
    end
    JSON.parse(JSON.build do |json|
      json.object do
        json.field "from", from_ref
        json.field "to", to_ref
        json.field "changed", changes.size
        json.field "added", statuses["A"]? || 0
        json.field "deleted", statuses["D"]? || 0
        json.field "renamed", statuses["R"]? || 0
        json.field "modified", statuses["M"]? || 0
        json.field "by_category" do
          json.object do
            counts.to_a.sort_by(&.[0]).each { |category, count| json.field(category, count) }
          end
        end
        json.field "data_files", data_files
        json.field "sample", sample
      end
    end)
  end

  private def self.diff_changes(repo_root : String, source_relative : String,
                                from_ref : String, to_ref : String) : Array(Change)
    args = ["-C", repo_root, "diff", "--name-status", "-z", "-M", from_ref, to_ref]
    unless source_relative == "."
      args << "--" << source_relative
    end
    output = IO::Memory.new
    error = IO::Memory.new
    status = Process.run("git", args, output: output, error: error)
    unless status.success?
      message = error.to_s.strip
      message = "Cannot compare #{from_ref.inspect} and #{to_ref.inspect}" if message.empty?
      raise Porting::CLI::CommandError.new("invalid_ref", message, 2)
    end
    tokens = output.to_s.split('\0')
    changes = [] of Change
    index = 0
    while index < tokens.size
      raw_status = tokens[index]
      index += 1
      next if raw_status.empty?

      code = raw_status[0].to_s
      if code.in?("R", "C")
        old_path = tokens[index]?
        new_path = tokens[index + 1]?
        index += 2
        next unless old_path && new_path

        changes << change(code, relative_path(old_path, source_relative), source_relative, old_path, new_path)
      else
        path = tokens[index]?
        index += 1
        next unless path

        changes << change(code, relative_path(path, source_relative), source_relative, nil, path)
      end
    end
    changes
  end

  private def self.in_scope?(path : String, includes : Array(String), excludes : Array(String)) : Bool
    return false if excludes.any? { |pattern| path_matches?(pattern, path) }
    return true if includes.empty?

    includes.any? { |pattern| path_matches?(pattern, path) }
  end

  private def self.path_matches?(pattern : String, path : String) : Bool
    return true if pattern == "."
    return true if path == pattern
    return true if path.starts_with?(pattern.ends_with?("/") ? pattern : "#{pattern}/")

    File.match?(pattern, path)
  end

  private def self.change(code : String, path : String, source_relative : String,
                          old_path : String?, new_path : String) : Change
    Change.new(code, old_path.try { |item| relative_path(item, source_relative) }, path,
      category(path), old_path, new_path)
  end

  private def self.relative_path(path : String, source_relative : String) : String
    return path if source_relative == "."

    prefix = source_relative.ends_with?("/") ? source_relative : "#{source_relative}/"
    path.starts_with?(prefix) ? path[prefix.size..] : path
  end

  private def self.category(path : String) : String
    basename = File.basename(path)
    segments = path.split("/")
    return "tests" if test_path?(segments, basename)
    return "build" if BUILD_FILES.includes?(basename)
    return "data" if DATA_EXTENSIONS.includes?(File.extname(basename).downcase)
    return "source" if segments.includes?("src")

    "other"
  end

  private def self.test_path?(segments : Array(String), basename : String) : Bool
    TEST_SEGMENTS.any? { |segment| segments.includes?(segment) } ||
      basename == "tests.rs" || basename.ends_with?("_tests.rs") || basename.includes?("_test.")
  end

  private def self.status_label(status : String) : String
    case status
    when "R" then "renamed"
    when "C" then "copied"
    else          status
    end
  end

  private def self.data_change(repo_root : String, from_ref : String, to_ref : String, change : Change) : JSON::Any
    before = change.status == "A" ? nil : blob_sha256(repo_root, from_ref, change.raw_old || change.raw_path)
    after = change.status == "D" ? nil : blob_sha256(repo_root, to_ref, change.raw_path)
    JSON.parse({
      "status"     => status_label(change.status),
      "path"       => change.path,
      "old_path"   => change.old_path,
      "category"   => change.category,
      "old_sha256" => before,
      "new_sha256" => after,
    }.to_json)
  end

  private def self.blob_sha256(repo_root : String, ref : String, path : String) : String?
    output = IO::Memory.new
    error = IO::Memory.new
    status = Process.run("git", ["-C", repo_root, "show", "#{ref}:#{path}"], output: output, error: error)
    status.success? ? Digest::SHA256.hexdigest(output.to_slice) : nil
  end
end
