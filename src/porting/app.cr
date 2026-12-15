require "json"
require "digest/sha256"
require "file_utils"
require "./publication"

require "chiasmus/porting"
require "chiasmus/porting/cli"

require "./catalog"
require "./manifest"
require "./audit"
require "./ledger_import"
require "./vendor_report"
require "./vendor_refresh"
require "./worklist"
require "./plan_doc"

# App-level CLI for the parity workflow. It delegates every engine command to
# the shard's CLI and adds only the commands that turn engine output into a
# ledger: baseline, audit, export and typed reconciliation.
module Porting::App
  extend self

  private record DeclarationSnapshot, document : JSON::Any, warnings : Array(String)

  private class Options
    getter values = {} of String => String
    getter flags = Set(String).new
    getter lists = Hash(String, Array(String)).new { |hash, key| hash[key] = [] of String }
  end

  def self.run(args : Array(String), output : IO = STDOUT, error : IO = STDERR, *, program_name : String = "porting") : Int32
    command = args.first?
    if command.in?("--help", "-h") && args.size == 1
      output.puts usage(program_name)
      return 0
    end
    dispatch(command, args, output, error, program_name)
  rescue ex : Porting::CLI::CommandError
    emit_error(error, command, ex.code, ex.message, ex.details)
    ex.status
  rescue ex : Porting::ProjectError
    issue = ex.failure
    details = issue.current_revision.try { |revision| JSON.parse({current_revision: revision}.to_json) }
    emit_error(error, command, issue.code.to_s.underscore, issue.message, details)
    1
  rescue ex : Porting::Inventory::Invalid
    emit_error(error, command, ex.diagnostic.code.to_s.underscore, ex.message, nil)
    1
  rescue ex : IO::Error
    emit_error(error, command, "io_error", ex.message, nil)
    1
  rescue ex : JSON::Error | ArgumentError
    emit_error(error, command, "invalid_input", ex.message, nil)
    2
  end

  private def self.dispatch(command : String?, args : Array(String), output : IO, error : IO, program_name : String) : Int32
    case command
    when "capabilities"
      capabilities(args, output, error, program_name)
    when "baseline"
      baseline(args.skip(1), output)
    when "export"
      export(args.skip(1), output)
    when "audit"
      audit(args.skip(1), output)
    when "import"
      import_ledger(args.skip(1), output)
    when "worklist"
      worklist(args.skip(1), output)
    when "vendor-report"
      vendor_report(args.skip(1), output)
    when "vendor-diff"
      vendor_diff(args.skip(1), output)
    when "plan-doc"
      plan_document(args.skip(1), output)
    when "reconcile"
      if args.includes?("--typed")
        typed_reconcile(args.skip(1), output)
      else
        delegate(args, output, error, program_name)
      end
    else
      delegate(args, output, error, program_name)
    end
  end

  private def self.delegate(args : Array(String), output : IO, error : IO, program_name : String) : Int32
    index = args.index("--config")
    return Porting::CLI.run(args, output, error, program_name: program_name) unless index && (path = args[index + 1]?)
    config_path = File.expand_path(path)
    config = Porting::CLI::Configuration.load(config_path)
    scope = configured_scope(config)
    return Porting::CLI.run(args, output, error, program_name: program_name) unless scope
    temporary = File.tempname(".porting-config", ".json", dir: File.dirname(config_path))
    begin
      document = JSON.parse(File.read(config_path))
      document["workflow"]["planning"].as_h["scope"] = JSON.parse(scope.to_json)
      File.write(temporary, document.to_json)
      forwarded = args.dup
      forwarded[index + 1] = temporary
      capture = IO::Memory.new
      status = Porting::CLI.run(forwarded, capture, error, program_name: program_name)
      unless capture.empty?
        envelope = JSON.parse(capture.to_s)
        envelope.as_h["config_sha256"] = JSON::Any.new(config.fingerprint)
        output.puts(envelope.to_json)
      end
      status
    ensure
      File.delete(temporary) if File.exists?(temporary)
    end
  end

  private def self.capabilities(args : Array(String), output : IO, error : IO, program_name : String) : Int32
    capture = IO::Memory.new
    status = Porting::CLI.run(args, output: capture, error: error, program_name: program_name)
    return status unless status == 0

    envelope = JSON.parse(capture.to_s)
    result = envelope["result"].as_h
    native = result["native_discovery"].as_bool
    sqlite = result["sqlite"].as_bool
    commands = result["commands"].as_a.map(&.as_s)
    commands << "baseline" if native
    commands << "audit" if native
    commands << "export"
    commands << "import"
    commands << "worklist"
    commands << "vendor-report"
    commands << "vendor-diff" if native && sqlite
    commands << "plan-doc" if sqlite
    commands.uniq!
    commands.sort!
    result["commands"] = JSON.parse(commands.to_json)
    result["typed_reconcile"] = JSON.parse((native && sqlite).to_json)
    output.puts({version: Porting::CLI::VERSION, command: "capabilities", result: result}.to_json)
    0
  end

  private def self.baseline(args : Array(String), output : IO) : Int32
    {% unless flag?(:porting_native) %}
      raise Porting::CLI::CommandError.new("capability_unavailable", "Discovery requires -Dporting_native", 3)
    {% end %}
    options = parse_options(
      args,
      values: %w(--config --language --out --revision --grammar-dir --kinds),
      flags: %w(--include-tests),
      lists: %w(--include --exclude),
    )
    config_path = File.expand_path(required(options, "--config"))
    config = Porting::CLI::Configuration.load(config_path)
    language = required(options, "--language")
    kinds = Catalog.kinds(options.values["--kinds"]?)
    grammar = Catalog.grammar_directory(options.values["--grammar-dir"]?)
    Catalog.validate_grammars!(grammar, language)
    includes = options.lists["--include"]
    excludes = options.lists["--exclude"]

    data = JSON.parse("null")
    items = [] of Manifest::Item
    with_scoped_config(config, "source", language, includes, excludes, grammar) do |scoped|
      data = discover(scoped)
      items = projection_items(scoped, data, language, options.flags.includes?("--include-tests"), kinds)
      nil
    end
    warnings = discovery_warnings(data)
    scope = JSON.parse({
      "include_paths"    => includes.empty? ? ["."] : includes,
      "exclude_patterns" => excludes,
    }.to_json)
    revision = options.values["--revision"]? || git_revision(config.source_root)
    output_path = File.expand_path(options.values["--out"]? ||
                                   File.join(File.dirname(config_path), "plans", "inventory", "#{language}_baseline.json"))
    Dir.mkdir_p(File.dirname(output_path))
    File.write(output_path, Manifest.baseline(items, scope, kinds, revision).to_pretty_json + "\n")

    emit_result(output, "baseline", config, JSON.parse({
      "baseline" => output_path,
      "rows"     => items.size,
      "kinds"    => kinds.to_a.sort,
      "warnings" => warnings,
    }.to_json))
    0
  end

  private def self.export(args : Array(String), output : IO) : Int32
    options = parse_options(args, values: %w(--config --out), flags: [] of String, lists: [] of String)
    config = load_config(options)
    output_path = File.expand_path(required(options, "--out"))
    ledger = Porting::CLI::InventoryRead.run(config, nil)
    document = ledger["document_json"]?.try(&.as_s?) ||
               raise Porting::CLI::CommandError.new("invalid_inventory", "Inventory returned no document", 1)
    Dir.mkdir_p(File.dirname(output_path))
    File.write(output_path, JSON.parse(document).to_pretty_json + "\n")

    emit_result(output, "export", config, JSON.parse({
      "path"     => output_path,
      "rows"     => ledger["row_count"]?,
      "revision" => ledger["revision"]?,
    }.to_json))
    0
  end

  private def self.audit(args : Array(String), output : IO) : Int32
    {% unless flag?(:porting_native) %}
      raise Porting::CLI::CommandError.new("capability_unavailable", "Discovery requires -Dporting_native", 3)
    {% end %}
    options = parse_options(
      args,
      values: %w(--config --language --grammar-dir),
      flags: %w(--include-tests),
      lists: %w(--include --exclude),
    )
    config_path = File.expand_path(required(options, "--config"))
    config = Porting::CLI::Configuration.load(config_path)
    language = required(options, "--language")
    grammar = Catalog.grammar_directory(options.values["--grammar-dir"]?)
    Catalog.validate_grammars!(grammar, language)
    ledger = Porting::CLI::InventoryRead.run(config, nil)
    document_text = ledger["document_json"]?.try(&.as_s?) ||
                    raise Porting::CLI::CommandError.new("invalid_inventory", "Inventory returned no document", 1)
    document = JSON.parse(document_text)
    provenance = ledger["provenance"]?.try(&.as_h?)
    label = provenance.try { |value| value["source"]? }.try(&.as_s?) || "ledger"
    kinds = document_kinds(document)
    includes = options.lists["--include"]
    excludes = options.lists["--exclude"]
    baseline_scope = document["scope"]?.try(&.as_h?)
    if includes.empty?
      includes = baseline_scope.try(&.["include_paths"]?).try(&.as_a?).try { |values| string_scope(values, "baseline include paths", false) } || [] of String
    end
    if excludes.empty?
      excludes = baseline_scope.try(&.["exclude_patterns"]?).try(&.as_a?).try { |values| string_scope(values, "baseline exclude patterns", true) } || [] of String
    end

    items = [] of Manifest::Item
    data = JSON.parse("null")
    with_scoped_config(config, "source", language, includes, excludes, grammar) do |scoped|
      data = discover(scoped)
      items = projection_items(scoped, data, language, options.flags.includes?("--include-tests"), kinds)
      nil
    end
    report = Audit.report(document, items, config.target_root, label, discovery_warnings(data),
      configured_scope(config))
    if report["ok"].as_bool
      emit_result(output, "audit", config, report)
      0
    else
      raise Porting::CLI::CommandError.new("audit_failed", "Ledger audit failed", 1, details: report)
    end
  end

  private def self.load_source_map(path : String) : Hash(String, String)
    raw = JSON.parse(File.read(path))
    fields = raw.as_h? || raise Porting::CLI::CommandError.new("invalid_source_map", "Source map must be an object", 2)
    fields.to_h do |source, target|
      value = target.as_s?
      raise Porting::CLI::CommandError.new("invalid_source_map", "Source map value for #{source} must be a string", 2) unless value
      {source, value}
    end
  end

  private def self.import_ledger(args : Array(String), output : IO) : Int32
    options = parse_options(
      args,
      values: %w(--config --baseline --tsv --out --source-map --ref-prefix),
      flags: %w(--dry-run --expand-dir-refs),
      lists: %w(--status-map),
    )
    config = load_config(options)
    baseline = File.expand_path(required(options, "--baseline"))
    tsv = File.expand_path(required(options, "--tsv"))
    output_path = options.values["--out"]? || (baseline.ends_with?(".json") ? baseline.sub(/\.json$/, ".merged.json") : baseline + ".merged.json")
    output_path = File.expand_path(output_path)
    source_map = options.values["--source-map"]?.try { |path| load_source_map(File.expand_path(path)) } ||
                 {} of String => String
    status_map = parse_status_map(options.lists["--status-map"]?)
    summary = LedgerImport.run(
      baseline, tsv, output_path, options.flags.includes?("--dry-run"), source_map, status_map,
      options.values["--ref-prefix"]?, options.flags.includes?("--expand-dir-refs"), config.target_root,
    )
    emit_result(output, "import", config, JSON.parse({
      "baseline"                => summary.output,
      "rows"                    => summary.rows,
      "matched"                 => summary.matched,
      "updated"                 => summary.updated,
      "unmatched"               => summary.unmatched,
      "unmatched_outside_scope" => summary.outside_scope,
      "unmatched_id_drift"      => summary.id_drift,
      "suggested_includes"      => summary.suggested_includes,
      "status_map"              => summary.status_map,
      "invalid_status"          => summary.invalid_status,
      "invalid_rows"            => summary.invalid_rows,
    }.to_json))
    0
  end

  private def self.parse_status_map(entries : Array(String)?) : Hash(String, String)
    mapping = {} of String => String
    return mapping unless entries
    entries.each do |entry|
      legacy, separator, canonical = entry.partition('=')
      legacy = legacy.strip
      canonical = canonical.strip
      if separator.empty? || legacy.empty? || canonical.empty?
        raise Porting::CLI::CommandError.new(
          "invalid_status_map", "Expected --status-map LEGACY=CANONICAL, got #{entry.inspect}", 2)
      end
      unless Catalog::STATUSES.includes?(canonical)
        raise Porting::CLI::CommandError.new(
          "invalid_status_map",
          "Unknown status #{canonical.inspect}; use missing, in_progress, partial or ported", 2)
      end
      if mapping.has_key?(legacy)
        raise Porting::CLI::CommandError.new(
          "invalid_status_map", "Duplicate --status-map for #{legacy.inspect}", 2)
      end
      mapping[legacy] = canonical
    end
    mapping
  end

  private def self.worklist(args : Array(String), output : IO) : Int32
    options = parse_options(
      args,
      values: %w(--config --report --limit),
      flags: %w(--include-ported --include-tests --include-untracked),
      lists: [] of String,
    )
    config = load_config(options)
    config_path = File.expand_path(required(options, "--config"))
    report_path = options.values["--report"]? || default_report_path(config, config_path)
    unless report_path
      raise Porting::CLI::CommandError.new(
        "missing_report",
        "No reconciliation report configured; run `reconcile --typed` or pass --report",
        2,
      )
    end
    report = JSON.parse(File.read(File.expand_path(report_path)))
    ledger = Porting::CLI::InventoryRead.run(config, nil)
    document = JSON.parse(ledger["document_json"]?.try(&.as_s?) ||
                          raise Porting::CLI::CommandError.new("invalid_inventory", "Inventory returned no document", 1))
    units = Porting::App::Worklist.units(
      report,
      document,
      include_ported: options.flags.includes?("--include-ported"),
      include_tests: options.flags.includes?("--include-tests"),
      include_untracked: options.flags.includes?("--include-untracked"),
    )
    if raw_limit = options.values["--limit"]?
      limit = raw_limit.to_i?
      raise Porting::CLI::CommandError.new("usage_error", "--limit must be a positive integer", 2) unless limit && limit > 0
      units = units.first(limit)
    end

    emit_result(output, "worklist", config, JSON.parse({
      "report" => File.expand_path(report_path),
      "units"  => units.map do |unit|
        {
          "id"              => unit.id,
          "priority"        => unit.priority,
          "mapping_status"  => unit.mapping_status,
          "target_id"       => unit.target_id,
          "recorded_status" => unit.recorded_status,
          "reasons"         => unit.reasons,
        }
      end,
    }.to_json))
    0
  end

  # Materializes two git refs of the source tree, snapshots their typed
  # declarations and reports the ledger work the difference creates. The
  # source checkout is never modified: each ref is read through a temporary
  # git worktree.
  private def self.vendor_diff(args : Array(String), output : IO) : Int32
    {% unless flag?(:porting_native) && flag?(:porting_sqlite) %}
      raise Porting::CLI::CommandError.new(
        "capability_unavailable", "Vendor diff requires -Dporting_native -Dporting_sqlite", 3)
    {% end %}
    options = parse_options(
      args,
      values: %w(--config --language --from --to --out --limit --grammar-dir --emit-refresh),
      flags: %w(--include-tests --include-added),
      lists: %w(--include --exclude),
    )
    config_path = File.expand_path(required(options, "--config"))
    config = Porting::CLI::Configuration.load(config_path)
    language = required(options, "--language")
    grammar = Catalog.grammar_directory(options.values["--grammar-dir"]?)
    Catalog.validate_grammars!(grammar, language)
    from_ref = options.values["--from"]?
    to_ref = options.values["--to"]?
    unless from_ref || to_ref
      raise Porting::CLI::CommandError.new("usage_error", "Expected --from REF or --to REF", 2)
    end
    from_ref ||= "HEAD"
    to_ref ||= "HEAD"
    includes = options.lists["--include"]
    excludes = options.lists["--exclude"]

    old_snapshot = git_ref_snapshot(config, from_ref, language, includes, excludes, grammar)
    new_snapshot = git_ref_snapshot(config, to_ref, language, includes, excludes, grammar)

    ledger = Porting::CLI::InventoryRead.run(config, nil)
    document = JSON.parse(ledger["document_json"]?.try(&.as_s?) ||
                          raise Porting::CLI::CommandError.new("invalid_inventory", "Inventory returned no document", 1))
    report = Porting::App::VendorReport.report(old_snapshot, new_snapshot, document,
      include_tests: options.flags.includes?("--include-tests"))
    emitted = nil.as(JSON::Any?)
    if emit = options.values["--emit-refresh"]?
      emitted = emit_refresh(
        File.expand_path(emit), config, config_path, to_ref, language, includes, excludes, grammar,
        options.flags.includes?("--include-tests"), options.flags.includes?("--include-added"),
        report, document, ledger["revision"]? || JSON.parse("{}"))
    end

    result = JSON.parse(JSON.build do |json|
      json.object do
        json.field "from", from_ref
        json.field "to", to_ref
        json.field "language", language
        report.as_h.each do |key, value|
          json.field key, value unless key == "units"
        end
        units = report["units"].as_a
        if raw_limit = options.values["--limit"]?
          limit = raw_limit.to_i?
          raise Porting::CLI::CommandError.new("usage_error", "--limit must be a positive integer", 2) unless limit && limit > 0
          units = units.first(limit)
        end
        json.field "units", units
        json.field "emit_refresh", emitted if emitted
      end
    end)

    if out_dir = options.values["--out"]?
      directory = File.expand_path(out_dir)
      Dir.mkdir_p(directory)
      File.write(File.join(directory, "source.#{snapshot_name(from_ref)}.entities.json"),
        old_snapshot.to_pretty_json + "\n")
      File.write(File.join(directory, "source.#{snapshot_name(to_ref)}.entities.json"),
        new_snapshot.to_pretty_json + "\n")
      File.write(File.join(directory, "vendor-diff.json"), result.to_pretty_json + "\n")
      result.as_h["out"] = JSON::Any.new(directory)
    end
    emit_result(output, "vendor-diff", config, result)
    0
  end

  private def self.with_ref_tree(config : Porting::CLI::Configuration, ref : String,
                                 & : String -> _)
    worktree = File.tempname("porting-vendor-ref")
    run_git(config.source_root, ["worktree", "add", "--detach", worktree, ref], ref)
    begin
      yield worktree
    ensure
      Process.run("git", ["-C", config.source_root, "worktree", "remove", "--force", worktree],
        output: IO::Memory.new, error: IO::Memory.new)
    end
  end

  private def self.snapshot_root(config : Porting::CLI::Configuration, worktree : String) : String
    root = git_root(config.source_root)
    relative = relative_source_root(config.source_root, root)
    relative == "." ? worktree : File.join(worktree, relative)
  end

  private def self.git_ref_snapshot(config : Porting::CLI::Configuration, ref : String, language : String,
                                    includes : Array(String), excludes : Array(String),
                                    grammar : String) : JSON::Any
    with_ref_tree(config, ref) do |worktree|
      config_path = File.tempname("porting-vendor-config", ".json")
      begin
        File.write(config_path, {
          version:     1,
          source_root: snapshot_root(config, worktree),
          target_root: config.target_root,
        }.to_json)
        scoped = Porting::CLI::Configuration.load(config_path)
        declaration_snapshot(scoped, "source", language, includes, excludes, grammar, false).document
      ensure
        File.delete(config_path) if File.exists?(config_path)
      end
    end
  end

  # A full inventory baseline at one ref, in the shape `refresh` needs.
  private def self.git_ref_baseline(config : Porting::CLI::Configuration, ref : String, language : String,
                                    includes : Array(String), excludes : Array(String), grammar : String,
                                    include_tests : Bool) : JSON::Any
    with_ref_tree(config, ref) do |worktree|
      config_path = File.tempname("porting-vendor-config", ".json")
      begin
        File.write(config_path, {
          version:     1,
          source_root: snapshot_root(config, worktree),
          target_root: config.target_root,
        }.to_json)
        scoped = Porting::CLI::Configuration.load(config_path)
        items = [] of Manifest::Item
        with_scoped_config(scoped, "source", language, includes, excludes, grammar) do |native|
          data = discover(native)
          items = projection_items(native, data, language, include_tests, Catalog::DEFAULT_KINDS)
        end
        scope = JSON.parse({
          "include_paths"    => includes.empty? ? ["."] : includes,
          "exclude_patterns" => excludes,
        }.to_json)
        Manifest.baseline(items, scope, Catalog::DEFAULT_KINDS, ref)
      ensure
        File.delete(config_path) if File.exists?(config_path)
      end
    end
  end

  # A migrated store carries its active refresh manifest fingerprint. Refresh
  # manifests must not supply it, so strip it before comparing.
  private def self.refresh_source_document(document : JSON::Any) : JSON::Any
    fields = document.as_h.dup
    if baseline = fields["baseline"]?.try(&.as_h?)
      baseline = baseline.dup
      baseline.delete("refresh_manifest_sha256")
      fields["baseline"] = JSON.parse(baseline.to_json)
    end
    JSON.parse(fields.to_json)
  end

  private def self.emit_refresh(directory : String, config : Porting::CLI::Configuration, config_path : String,
                                to_ref : String, language : String, includes : Array(String),
                                excludes : Array(String), grammar : String, include_tests : Bool,
                                include_added : Bool, report : JSON::Any, document : JSON::Any,
                                revision : JSON::Any) : JSON::Any
    Dir.mkdir_p(directory)
    old_document = refresh_source_document(document)
    # The manifest must carry every kind the ledger tracks (tests included),
    # otherwise refresh retires them; `--include-tests` only filters additions.
    new_baseline = git_ref_baseline(config, to_ref, language, includes, excludes, grammar, true)
    units = report["units"].as_a
    moves = {} of String => String
    units.each do |unit|
      next unless unit["change"]?.try(&.as_s?) == "moved"

      old_id = unit["old_id"]?.try(&.as_s?) || next
      moves[old_id] = unit["id"].as_s
    end
    new_document = Porting::App::VendorRefresh.project(old_document, new_baseline, moves, include_added)

    old_path = File.join(directory, "old_manifest.json")
    new_path = File.join(directory, "new_manifest.json")
    File.write(old_path, old_document.to_pretty_json + "\n")
    File.write(new_path, new_document.to_pretty_json + "\n")
    old_sha = Digest::SHA256.hexdigest(File.read(old_path))
    new_sha = Digest::SHA256.hexdigest(File.read(new_path))

    base = File.dirname(config_path)
    refresh = JSON.parse({
      "workflow" => {
        "refresh" => {
          "old_manifest" => {"path" => relative(old_path, base), "sha256" => old_sha},
          "new_manifest" => {"path" => relative(new_path, base), "sha256" => new_sha},
        },
      },
    }.to_json)
    File.write(File.join(directory, "refresh.json"), refresh.to_pretty_json + "\n")
    scope_path = File.join(directory, "scope.json")
    File.write(scope_path, JSON.parse(new_document["rows"].as_a.map(&.["id"].as_s).to_json).to_pretty_json + "\n")

    old_manifest = Porting::BaselineRefresh::Manifest.decode(File.read(old_path), expected_sha256: old_sha).value!
    new_manifest = Porting::BaselineRefresh::Manifest.decode(File.read(new_path), expected_sha256: new_sha).value!
    proposal = Porting::BaselineRefresh::Request.new(old_manifest, new_manifest).proposal
    File.write(File.join(directory, "proposal.json"),
      {"proposal_sha256" => proposal.sha256, "proposal" => JSON.parse(proposal.to_json)}.to_json + "\n")

    migrate_path = nil
    pairs = proposal.correspondences.reject(&.ambiguous?).map { |pair| {pair.old_id, pair.new_id} }
    unless pairs.empty?
      mappings = pairs.sort_by(&.[0]).map { |old_id, new_id| {"old_id" => old_id, "new_id" => new_id} }
      request = {
        "version"           => 1,
        "old_id"            => pairs.first[0],
        "new_id"            => pairs.first[1],
        "proposal_sha256"   => proposal.sha256,
        "reviewer"          => "",
        "basis"             => "",
        "mappings"          => mappings,
        "expected_revision" => revision,
        "operation_id"      => "vendor-refresh-#{proposal.sha256[0, 12]}",
        "dry_run"           => true,
      }
      migrate_path = File.join(directory, "migrate-request.json")
      File.write(migrate_path, JSON.parse(request.to_json).to_pretty_json + "\n")
    end

    stale_path = File.join(directory, "stale-completion.json")
    stale = units.select do |unit|
      unit["change"]?.try(&.as_s?) == "changed" &&
        unit["recorded_status"]?.try(&.as_s?).in?("ported", "partial")
    end.map do |unit|
      {
        "id"              => unit["id"],
        "recorded_status" => unit["recorded_status"],
        "old_signature"   => unit["old_signature"],
        "new_signature"   => unit["new_signature"],
      }
    end
    File.write(stale_path, {"count" => stale.size, "rows" => stale}.to_pretty_json + "\n")

    JSON.parse({
      "dir"              => directory,
      "refresh"          => File.join(directory, "refresh.json"),
      "proposal"         => File.join(directory, "proposal.json"),
      "migrate"          => migrate_path,
      "stale_completion" => stale_path,
      "old_sha256"       => old_sha,
      "new_sha256"       => new_sha,
      "proposal_sha256"  => proposal.sha256,
    }.to_json)
  end

  private def self.git_root(directory : String) : String
    output = IO::Memory.new
    status = Process.run("git", ["-C", directory, "rev-parse", "--show-toplevel"],
      output: output, error: IO::Memory.new)
    top = output.to_s.strip
    if !status.success? || top.empty?
      raise Porting::CLI::CommandError.new("invalid_source", "Source root is not a git work tree: #{directory}", 2)
    end
    top
  end

  private def self.relative_source_root(source_root : String, root : String) : String
    source = File.expand_path(source_root)
    root = File.expand_path(root)
    return "." if source == root
    prefix = root.ends_with?(File::SEPARATOR) ? root : root + File::SEPARATOR
    source.starts_with?(prefix) ? source[prefix.size..] : "."
  end

  private def self.run_git(root : String, args : Array(String), ref : String) : Nil
    output = IO::Memory.new
    error = IO::Memory.new
    status = Process.run("git", ["-C", root] + args, output: output, error: error)
    return if status.success?

    message = error.to_s.strip
    message = "Cannot resolve #{ref.inspect}" if message.empty?
    raise Porting::CLI::CommandError.new("invalid_ref", message, 2)
  end

  private def self.snapshot_name(ref : String) : String
    ref.gsub(/[^A-Za-z0-9._-]/, "_")
  end

  # Compares two source-declaration snapshots and reports the ledger work a
  # vendor bump creates: changed signatures, retirements and additions.
  private def self.vendor_report(args : Array(String), output : IO) : Int32
    options = parse_options(
      args,
      values: %w(--config --old --new --limit),
      flags: %w(--include-tests),
      lists: [] of String,
    )
    config = load_config(options)
    old_path = File.expand_path(required(options, "--old"))
    new_path = File.expand_path(required(options, "--new"))
    ledger = Porting::CLI::InventoryRead.run(config, nil)
    document = JSON.parse(ledger["document_json"]?.try(&.as_s?) ||
                          raise Porting::CLI::CommandError.new("invalid_inventory", "Inventory returned no document", 1))
    result = Porting::App::VendorReport.report(
      JSON.parse(File.read(old_path)),
      JSON.parse(File.read(new_path)),
      document,
      include_tests: options.flags.includes?("--include-tests"),
    )
    if raw_limit = options.values["--limit"]?
      limit = raw_limit.to_i?
      raise Porting::CLI::CommandError.new("usage_error", "--limit must be a positive integer", 2) unless limit && limit > 0
      units = result["units"].as_a
      result.as_h["units"] = JSON.parse(units.first(limit).to_json)
    end
    emit_result(output, "vendor-report", config, result)
    0
  end

  private def self.default_report_path(config : Porting::CLI::Configuration, config_path : String) : String?
    workflow = config.workflow
    planning = workflow.try { |value| value["planning"]? }
    reconciliation = planning.try { |value| value["reconciliation"]? }
    source = reconciliation.try { |value| value["source"]? }.try(&.as_s?)
    return nil unless source
    File.join(File.dirname(config.resolve(source)), "report.json")
  end

  private def self.typed_reconcile(args : Array(String), output : IO) : Int32
    {% unless flag?(:porting_native) && flag?(:porting_sqlite) %}
      raise Porting::CLI::CommandError.new(
        "capability_unavailable",
        "Typed reconciliation requires -Dporting_native -Dporting_sqlite",
        3,
      )
    {% end %}
    options = parse_options(
      args,
      values: %w(--config --source-language --target-language --rules --out --grammar-dir),
      flags: %w(--typed --include-tests),
      lists: %w(--include --exclude --target-include --target-exclude --scope),
    )
    config = load_config(options)
    config_path = File.expand_path(required(options, "--config"))
    source = required(options, "--source-language")
    target = options.values["--target-language"]? || "crystal"
    grammar = Catalog.grammar_directory(options.values["--grammar-dir"]?)
    Catalog.validate_grammars!(grammar, source)
    Catalog.validate_grammars!(grammar, target)
    include_tests = options.flags.includes?("--include-tests")
    includes = options.lists["--include"]
    excludes = options.lists["--exclude"]
    target_includes = options.lists["--target-include"]
    target_excludes = options.lists["--target-exclude"]
    output_path = File.expand_path(options.values["--out"]? ||
                                   File.join(File.dirname(config_path), "plans", "generated", "parity", source))
    original_config = File.read(config_path)

    source_declarations = declaration_snapshot(config, "source", source, includes, excludes, grammar, include_tests)
    target_declarations = declaration_snapshot(config, "target", target, target_includes, target_excludes, grammar, include_tests)
    rules = options.values["--rules"]?.try { |path| File.expand_path(path) } ||
            File.join(File.dirname(config_path), "plans", "parity_rules.yml")
    unless File.file?(rules)
      raise Porting::CLI::CommandError.new("invalid_configuration", "Rules file not found: #{rules}", 2)
    end
    scope = options.lists["--scope"]
    scope = configured_scope(config) || [] of String if scope.empty?
    if scope.empty?
      inventory = Porting::CLI::InventoryRead.run(config, nil)
      text = inventory["document_json"]?.try(&.as_s?) ||
             raise Porting::CLI::CommandError.new("invalid_inventory", "Inventory returned no document", 1)
      scope = (JSON.parse(text)["rows"]?.try(&.as_a?) || [] of JSON::Any).compact_map do |row|
        row["id"]?.try(&.as_s?)
      end
    end
    string_scope(scope.map { |id| JSON::Any.new(id) }, "planning scope", false)
    final_report = reconcile_staged(config_path, original_config, output_path, rules, scope,
      source_declarations, target_declarations)
    emit_result(output, "reconcile", Porting::CLI::Configuration.load(config_path), final_report)
    0
  end

  private def self.reconcile_staged(config_path : String, original_config : String, output_path : String,
                                    rules : String, scope : Array(String), source : DeclarationSnapshot,
                                    target : DeclarationSnapshot) : JSON::Any
    staging = File.tempname("porting-reconcile")
    staged_config = File.tempname(".porting-config", ".json", dir: File.dirname(config_path))
    begin
      Dir.mkdir_p(staging)
      source_path = File.join(staging, "source.entities.json")
      target_path = File.join(staging, "target.entities.json")
      File.write(source_path, source.document.to_pretty_json + "\n")
      File.write(target_path, target.document.to_pretty_json + "\n")
      File.write(staged_config, original_config)
      update_planning(staged_config, source_path, target_path, rules, scope)
      report = Porting::CLI::Workflow.run("reconcile", Porting::CLI::Configuration.load(staged_config), nil)
      report.as_h["warnings"] = JSON.parse((source.warnings + target.warnings).to_json)
      final_source = File.join(output_path, "source.entities.json")
      final_target = File.join(output_path, "target.entities.json")
      update_planning(staged_config, final_source, final_target, rules, scope)
      Publication.publish(config_path, original_config, {
        final_source                          => File.read(source_path),
        final_target                          => File.read(target_path),
        File.join(output_path, "report.json") => report.to_pretty_json + "\n",
        config_path                           => File.read(staged_config),
      })
      report
    ensure
      FileUtils.rm_rf(staging)
      File.delete(staged_config) if File.exists?(staged_config)
    end
  end

  private def self.projection_items(config : Porting::CLI::Configuration, data : JSON::Any,
                                    language : String, include_tests : Bool, kinds : Set(String)) : Array(Manifest::Item)
    {% if flag?(:porting_native) && flag?(:porting_sqlite) %}
      if Catalog::TYPED_LANGUAGES.includes?(language)
        items = Manifest.typed_items(typed(config), kinds)
        if include_tests
          items.concat(Manifest.items(data, "source", true, kinds).select { |item| item.kind == "test" })
        end
        return items.sort_by!(&.id)
      end
    {% end %}
    if Catalog::TYPED_LANGUAGES.includes?(language)
      raise Porting::CLI::CommandError.new("capability_unavailable", "Baseline and audit for #{language} require -Dporting_sqlite for consistent typed identities", 3)
    end
    Manifest.items(data, "source", include_tests, kinds)
  end

  private def self.with_scoped_config(config : Porting::CLI::Configuration, side : String, language : String,
                                      includes : Array(String), excludes : Array(String), grammar : String,
                                      & : Porting::CLI::Configuration -> Nil) : Nil
    registrations = Catalog.registrations(language)
    grammar_directories = {} of String => String
    registrations.each { |row| grammar_directories[row["grammar_language"]] = grammar }
    document = {
      "version"     => 1,
      "source_root" => config.source_root,
      "target_root" => config.target_root,
      "native"      => {
        "parser"              => "tree-sitter",
        "registrations"       => registrations,
        "grammar_directories" => grammar_directories,
        "scope"               => {
          "root"             => side,
          "language"         => language,
          "include_paths"    => includes.empty? ? ["."] : includes,
          "exclude_patterns" => excludes,
        },
      },
    }
    path = File.tempname("porting-scope", ".json")
    File.write(path, document.to_json)
    begin
      yield Porting::CLI::Configuration.load(path)
    ensure
      File.delete(path) if File.exists?(path)
    end
  end

  private def self.declaration_snapshot(config : Porting::CLI::Configuration, side : String, language : String,
                                        includes : Array(String), excludes : Array(String),
                                        grammar : String, include_tests : Bool) : DeclarationSnapshot
    snapshot = JSON.parse("null")
    warnings = [] of String
    with_scoped_config(config, side, language, includes, excludes, grammar) do |scoped|
      if Catalog::TYPED_LANGUAGES.includes?(language)
        data = typed(scoped)
        snapshot = Manifest.snapshot(data, include_tests)
        warnings = typed_warnings(data)
      else
        data = discover(scoped)
        items = Manifest.items(data, "source", include_tests, Catalog::DEFAULT_KINDS)
        snapshot = Manifest.discovery_snapshot(items)
        warnings = discovery_warnings(data)
      end
      nil
    end
    DeclarationSnapshot.new(snapshot, warnings)
  end

  private def self.typed_warnings(data : JSON::Any) : Array(String)
    files = data["files"]?.try(&.as_a?) || [] of JSON::Any
    files.compact_map do |file|
      status = file["status"]?.try(&.as_s?)
      next if status == "ok"
      "#{file["path"]?.try(&.as_s?) || "unknown file"}: typed extraction #{status}"
    end
  end

  private def self.discover(config : Porting::CLI::Configuration) : JSON::Any
    {% if flag?(:porting_native) %}
      Porting::CLI::Native.run("discover", config, nil)
    {% else %}
      raise Porting::CLI::CommandError.new("capability_unavailable", "Discovery requires -Dporting_native", 3)
    {% end %}
  end

  private def self.discovery_warnings(data : JSON::Any) : Array(String)
    reports = data["test_reports"]?.try(&.as_a?) || [] of JSON::Any
    failed = reports.count { |report| report["status"]?.try(&.as_s?) != "ok" }
    return [] of String if failed.zero?
    ["declaration discovery is complete; #{failed} test-provider report(s) failed"]
  end

  private def self.typed(config : Porting::CLI::Configuration) : JSON::Any
    {% if flag?(:porting_native) && flag?(:porting_sqlite) %}
      Porting::CLI::Native.run("typed", config, nil)
    {% else %}
      raise Porting::CLI::CommandError.new(
        "capability_unavailable",
        "Typed extraction requires -Dporting_native -Dporting_sqlite",
        3,
      )
    {% end %}
  end

  private def self.update_planning(config_path : String, source : String, target : String,
                                   rules : String, scope : Array(String)) : Nil
    document = JSON.parse(File.read(config_path)).as_h
    workflow = document["workflow"]?.try(&.as_h?) || {} of String => JSON::Any
    planning = workflow["planning"]?.try(&.as_h?) || {} of String => JSON::Any
    base = File.dirname(File.expand_path(config_path))
    planning["reconciliation"] = JSON.parse({
      "source" => relative(source, base),
      "target" => relative(target, base),
      "rules"  => relative(rules, base),
    }.to_json)
    planning["scope"] = JSON.parse(scope.to_json)
    workflow["planning"] = JSON.parse(planning.to_json)
    document["workflow"] = JSON.parse(workflow.to_json)
    File.write(config_path, JSON.parse(document.to_json).to_pretty_json + "\n")
  end

  private def self.relative(path : String, base : String) : String
    path = File.expand_path(path)
    base = File.expand_path(base)
    separator = File::SEPARATOR.to_s
    prefix = base.ends_with?(separator) ? base : base + separator
    path.starts_with?(prefix) ? path[prefix.size..] : path
  end

  private def self.document_kinds(document : JSON::Any) : Set(String)
    kinds = Set(String).new
    if raw = document["kinds"]?
      if array = raw.as_a?
        array.each do |value|
          kind = value.as_s?
          kinds << kind if kind
        end
      end
    end
    kinds.empty? ? Set.new(Catalog::DEFAULT_KINDS) : kinds
  end

  private def self.git_revision(root : String) : String
    io = IO::Memory.new
    status = Process.run("git", ["-C", root, "rev-parse", "HEAD"], output: io, error: IO::Memory.new)
    status.success? ? io.to_s.strip : "unknown"
  rescue
    "unknown"
  end

  # The curated planning scope, when the configuration declares one. Audit uses
  # it to ignore symbols from vendored trees, examples and generated code. The
  # scope is either an inline array or a path to a JSON array, relative to the
  # configuration file, which keeps large curated ledgers out of the config.
  private def self.configured_scope(config : Porting::CLI::Configuration) : Array(String)?
    planning = config.workflow.try(&.["planning"]?)
    return nil unless planning
    raw = planning["scope"]?
    return nil unless raw

    if values = raw.as_a?
      return string_scope(values, "planning scope", false)
    end

    path = raw.as_s?
    raise Porting::CLI::CommandError.new("invalid_scope", "Planning scope must be an array or file path", 2) unless path
    scope_path = config.resolve(path)
    content = begin
      File.read(scope_path)
    rescue error : IO::Error
      raise Porting::CLI::CommandError.new("invalid_scope",
        "Could not read planning scope #{scope_path}: #{error.message}", 2)
    end
    document = begin
      JSON.parse(content)
    rescue error : JSON::ParseException
      raise Porting::CLI::CommandError.new("invalid_scope",
        "Planning scope is not JSON: #{scope_path}", 2)
    end
    values = document.as_a?
    unless values
      raise Porting::CLI::CommandError.new("invalid_scope",
        "Planning scope must be a JSON array of source ids: #{scope_path}", 2)
    end
    string_scope(values, "planning scope", false)
  end

  private def self.string_scope(values : Array(JSON::Any), label : String, allow_empty : Bool) : Array(String)
    result = values.map do |value|
      text = value.as_s?
      if text.nil? || text.blank? || text.includes?('\0')
        raise Porting::CLI::CommandError.new("invalid_scope", "#{label} must contain nonblank strings", 2)
      end
      text
    end
    if result.empty? && !allow_empty
      raise Porting::CLI::CommandError.new("invalid_scope", "#{label} must not be empty", 2)
    end
    result
  end

  private def self.plan_document(args : Array(String), output : IO) : Int32
    {% unless flag?(:porting_sqlite) %}
      raise Porting::CLI::CommandError.new("capability_unavailable", "plan-doc requires -Dporting_sqlite", 3)
    {% else %}
      options = parse_options(
        args,
        values: %w(--config --request --out --file --export --seed --link-id --language),
        flags: %w(--init --check),
        lists: [] of String,
      )
      config_path = File.expand_path(required(options, "--config"))
      config = Porting::CLI::Configuration.load(config_path)
      actions = [] of Symbol
      actions << :request unless options.values["--request"]?.nil?
      actions << :init if options.flags.includes?("--init")
      actions << :seed unless options.values["--seed"]?.nil?
      actions << :render unless options.values["--out"]?.nil?
      actions << :check if options.flags.includes?("--check")
      actions << :export unless options.values["--export"]?.nil?
      actions << :link unless options.values["--link-id"]?.nil?
      if actions.size > 1
        raise Porting::CLI::CommandError.new("usage_error", "Choose one plan-doc action", 2)
      end
      action = actions.first?
      store = open_plan_store(config)
      result = case action
               when :request
                 apply_plan_request(store, File.expand_path(required(options, "--request")))
               when :init
                 plan_json(store.plan_init.receive.value!)
               when :seed
                 seed_path = File.expand_path(required(options, "--seed"))
                 plan_json(store.plan_seed(File.read(seed_path)).receive.value!)
               when :render
                 render_plan(store, config, config_path, File.expand_path(required(options, "--out")),
                   options.values["--language"]?, write: true)
               when :check
                 file = File.expand_path(options.values["--file"]? ||
                                         File.join(File.dirname(config_path), "plans", "parity.md"))
                 check_plan(store, config, config_path, file, options.values["--language"]?)
               when :export
                 export_plan(store, File.expand_path(required(options, "--export")))
               when :link
                 link_plan(store, config, config_path, required(options, "--link-id"),
                   options.values["--file"]?, options.values["--language"]?)
               else
                 plan_json(store.plan_read.receive.value!)
               end
      emit_result(output, "plan-doc", config, result)
      0
    {% end %}
  end

  {% if flag?(:porting_sqlite) %}
    private def self.open_plan_store(config : Porting::CLI::Configuration) : Porting::SQLiteStore
      selection = config.inventory
      unless selection && selection.format == "sqlite"
        raise Porting::CLI::CommandError.new("invalid_configuration",
          "plan-doc requires a sqlite inventory store", 2)
      end
      Porting::SQLiteStore.open(selection.path).receive.value!
    end

    private def self.plan_json(state : Porting::PlanDocument::State) : JSON::Any
      JSON.parse(state.to_json)
    end

    private def self.apply_plan_request(store : Porting::SQLiteStore, path : String) : JSON::Any
      decoded = Porting::PlanDocument::Request.decode(File.read(path))
      if failure = decoded.failure?
        raise Porting::CLI::CommandError.new("invalid_plan_request", failure.message, 2)
      end
      request = decoded.value!
      if request.dry_run?
        changeset = store.plan_dry_run(request).receive.value!
        plan = store.plan_read.receive.value!
        JSON.parse({dry_run: true, plan: JSON.parse(plan.to_json), changeset: changeset}.to_json)
      else
        receipt = store.plan_update(request).receive.value!
        plan = store.plan_read.receive.value!
        JSON.parse({dry_run: false, plan: JSON.parse(plan.to_json), receipt: receipt}.to_json)
      end
    end

    private def self.plan_language(config : Porting::CLI::Configuration, explicit : String?) : String
      return explicit unless explicit.nil? || explicit.blank?
      workflow = config.workflow
      planning = workflow.try(&.["planning"]?)
      reconciliation = planning.try(&.["reconciliation"]?)
      rules_path = reconciliation.try(&.["rules"]?).try(&.as_s?)
      if rules_path
        path = config.resolve(rules_path)
        if File.file?(path)
          language = Porting::Rules::RuleSet.load(path).source_language
          return language unless language.blank?
        end
      end
      raise Porting::CLI::CommandError.new("invalid_configuration",
        "plan-doc requires --language or workflow.planning.reconciliation.rules", 2)
    end

    private def self.plan_paths(config_path : String, config : Porting::CLI::Configuration, plan_file : String,
                                language : String) : {String, String, String, String, String}
      base = File.dirname(config_path)
      rows_path = File.join(base, "plans", "generated", "parity", language, "rows.md")
      baseline_path = File.join(base, "plans", "inventory", "#{language}_baseline.json")
      report_path = default_report_path(config, config_path) ||
                    File.join(base, "plans", "generated", "parity", language, "report.json")
      plan_dir = File.dirname(File.expand_path(plan_file))
      {rows_path, relative_plan_link(rows_path, plan_dir),
       relative_plan_link(baseline_path, plan_dir), relative_plan_link(File.expand_path(report_path), plan_dir), ""}
    end

    private def self.relative_plan_link(path : String, base : String) : String
      Path[File.expand_path(path)].relative_to(Path[File.expand_path(base)]).to_s.gsub('\\', '/')
    rescue
      File.expand_path(path).gsub('\\', '/')
    end

    private def self.rendered_plan(store : Porting::SQLiteStore, config : Porting::CLI::Configuration,
                                   config_path : String, plan_file : String, language : String?) : {Porting::PlanDocument::State, Porting::App::PlanDoc::Rendered}
      state = store.plan_read.receive.value!
      snapshot = Porting::CLI::InventoryRead.snapshot(config)
      lang = plan_language(config, language)
      rows_path, rows_link, baseline_link, report_link, _ = plan_paths(config_path, config, plan_file, lang)
      rendered = Porting::App::PlanDoc.render(state, snapshot.inventory,
        rows_link: rows_link, baseline_link: baseline_link, report_link: report_link)
      {state, rendered}
    end

    private def self.plan_budget!(markdown : String) : Nil
      lines = markdown.count('\n')
      bytes = markdown.bytesize
      if lines > Porting::PlanDocument::MAX_LINES || bytes > Porting::PlanDocument::MAX_BYTES
        raise Porting::CLI::CommandError.new("plan_budget_exceeded",
          "Rendered plan exceeds #{Porting::PlanDocument::MAX_LINES} lines / #{Porting::PlanDocument::MAX_BYTES} bytes", 1)
      end
    end

    private def self.write_plan_file(path : String, content : String) : Nil
      Dir.mkdir_p(File.dirname(path))
      temporary = File.tempname(".porting-write", ".tmp", dir: File.dirname(path))
      begin
        File.write(temporary, content)
        File.rename(temporary, path)
      ensure
        File.delete(temporary) if File.exists?(temporary)
      end
    end

    private def self.render_plan(store : Porting::SQLiteStore, config : Porting::CLI::Configuration,
                                 config_path : String, plan_file : String, language : String?,
                                 *, write : Bool) : JSON::Any
      state, rendered = rendered_plan(store, config, config_path, plan_file, language)
      plan_budget!(rendered.markdown)
      lang = plan_language(config, language)
      rows_path = File.join(File.dirname(config_path), "plans", "generated", "parity", lang, "rows.md")
      if write
        write_plan_file(plan_file, rendered.markdown)
        write_plan_file(rows_path, rendered.rows_markdown)
      end
      JSON.parse({
        "path"       => plan_file,
        "rows_index" => rows_path,
        "rows"       => rendered.rows_markdown.count('\n'),
        "lines"      => rendered.markdown.count('\n'),
        "bytes"      => rendered.markdown.bytesize,
        "revision"   => state.revision.number,
      }.to_json)
    end

    private def self.check_plan(store : Porting::SQLiteStore, config : Porting::CLI::Configuration,
                                config_path : String, file : String, language : String?) : JSON::Any
      state, rendered = rendered_plan(store, config, config_path, file, language)
      plan_budget!(rendered.markdown)
      unless File.file?(file)
        raise Porting::CLI::CommandError.new("plan_stale", "Plan file is missing: #{file}", 1)
      end
      unless File.read(file) == rendered.markdown
        raise Porting::CLI::CommandError.new("plan_stale", "Plan file is out of date; run plan-doc --out", 1)
      end
      lang = plan_language(config, language)
      rows_path = File.join(File.dirname(config_path), "plans", "generated", "parity", lang, "rows.md")
      unless File.file?(rows_path)
        raise Porting::CLI::CommandError.new("plan_stale", "Row index is missing: #{rows_path}", 1)
      end
      unless File.read(rows_path) == rendered.rows_markdown
        raise Porting::CLI::CommandError.new("plan_stale", "Row index is out of date; run plan-doc --out", 1)
      end
      JSON.parse({
        "ok"         => true,
        "path"       => file,
        "rows_index" => rows_path,
        "lines"      => rendered.markdown.count('\n'),
        "bytes"      => rendered.markdown.bytesize,
        "revision"   => state.revision.number,
      }.to_json)
    end

    private def self.export_plan(store : Porting::SQLiteStore, path : String) : JSON::Any
      state = store.plan_read.receive.value!
      export = Porting::PlanDocument::Export.new(state.revision.number, state.focus, state.items)
      content = JSON.parse(export.to_json).to_pretty_json + "\n"
      write_plan_file(path, content)
      JSON.parse({
        "path"     => path,
        "revision" => state.revision.number,
        "items"    => state.items.size,
      }.to_json)
    end

    private def self.link_plan(store : Porting::SQLiteStore, config : Porting::CLI::Configuration,
                               config_path : String, row_id : String, file : String?,
                               language : String?) : JSON::Any
      snapshot = Porting::CLI::InventoryRead.snapshot(config)
      row = snapshot.inventory.row?(row_id) ||
            raise Porting::CLI::CommandError.new("missing_id", "Unknown exact inventory ID #{row_id.inspect}", 1)
      lang = plan_language(config, language)
      plan_file = File.expand_path(file || File.join(File.dirname(config_path), "plans", "parity.md"))
      rows_path = File.join(File.dirname(config_path), "plans", "generated", "parity", lang, "rows.md")
      rows_link = relative_plan_link(rows_path, File.dirname(plan_file))
      anchor = Porting::App::PlanDoc.anchor(row.id)
      markdown = "[#{row.id}](<#{rows_link}##{anchor}>)"
      JSON.parse({
        "row_id"   => row.id,
        "anchor"   => anchor,
        "path"     => rows_path,
        "markdown" => markdown,
      }.to_json)
    end
  {% end %}

  private def self.load_config(options : Options) : Porting::CLI::Configuration
    Porting::CLI::Configuration.load(File.expand_path(required(options, "--config")))
  end

  private def self.parse_options(args : Array(String), *, values : Array(String), flags : Array(String),
                                 lists : Array(String)) : Options
    options = Options.new
    index = 0
    while index < args.size
      argument = args[index]
      if flags.includes?(argument)
        options.flags << argument
        index += 1
      elsif values.includes?(argument) || lists.includes?(argument)
        if index + 1 >= args.size || args[index + 1].starts_with?("--")
          raise Porting::CLI::CommandError.new("usage_error", "Expected a value after #{argument}", 2)
        end
        value = args[index + 1]
        if lists.includes?(argument)
          options.lists[argument] << value
        else
          if options.values.has_key?(argument)
            raise Porting::CLI::CommandError.new("usage_error", "Duplicate option #{argument}", 2)
          end
          options.values[argument] = value
        end
        index += 2
      else
        raise Porting::CLI::CommandError.new("usage_error", "Unknown option #{argument}", 2)
      end
    end
    options
  end

  private def self.required(options : Options, name : String) : String
    options.values[name]? ||
      raise Porting::CLI::CommandError.new("usage_error", "Expected #{name} VALUE", 2)
  end

  private def self.emit_result(output : IO, command : String, config : Porting::CLI::Configuration, result : JSON::Any) : Nil
    output.puts({version: Porting::CLI::VERSION, command: command, config_sha256: config.fingerprint, result: result}.to_json)
  end

  private def self.emit_error(output : IO, command : String?, code : String, message : String?, details : JSON::Any?) : Nil
    output.puts({version: Porting::CLI::VERSION, command: command, error: {code: code, message: message, details: details}}.to_json)
  end

  private def self.usage(program_name : String) : String
    <<-TEXT
    Usage: #{program_name} capabilities
           #{program_name} <command> --config PATH [--request PATH]
           #{program_name} baseline --config PATH --language LANG --out FILE [--kinds LIST] [options]
           #{program_name} export --config PATH --out FILE
           #{program_name} audit --config PATH --language LANG [options]
           #{program_name} import --config PATH --baseline FILE --tsv FILE [--out FILE] [--source-map FILE]
                    [--status-map LEGACY=CANONICAL] [--ref-prefix PREFIX] [--expand-dir-refs]
           #{program_name} worklist --config PATH [--report FILE] [--limit N]
           #{program_name} vendor-report --config PATH --old FILE --new FILE [--limit N]
           #{program_name} vendor-diff --config PATH --language LANG [--from REF] [--to REF] [options]
           #{program_name} reconcile --typed --config PATH --source-language LANG [options]
           #{program_name} plan-doc --config PATH [--request FILE | --init | --seed FILE | --out FILE |
                    --file FILE --check | --export FILE | --link-id ID] [options]

    Commands: baseline, audit, export, import, worklist, vendor-report, vendor-diff, plan-doc,
              discover, typed, inventory, initialize, verify, check, update, complete, refresh,
              migrate, reconcile, plan
    TEXT
  end
end
