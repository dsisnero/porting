require "json"
require "digest/sha256"
require "file_utils"
require "./publication"

require "chiasmus/porting"
require "chiasmus/porting/cli"
{% if flag?(:porting_sqlite) %}
  require "chiasmus/porting/sqlite"
{% end %}

require "./catalog"
require "./manifest"
require "./audit"
require "./ledger_import"
require "./vendor_report"
require "./vendor_refresh"
require "./vendor_files"
require "./stale_report"
require "./worklist"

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

  private record ScopePaths, scope : String, refresh : String?

  private APP_COMMANDS = Set{
    "baseline", "export", "audit", "import", "worklist", "stale", "scope",
    "vendor-report", "vendor-diff",
  }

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
    return capabilities(args, output, error, program_name) if command == "capabilities"
    if command == "reconcile"
      return args.includes?("--typed") ? typed_reconcile(args.skip(1), output) : delegate(args, output, error, program_name)
    end
    if command && APP_COMMANDS.includes?(command)
      return dispatch_app(command, args.skip(1), output)
    end

    delegate(args, output, error, program_name)
  end

  private def self.dispatch_app(command : String, args : Array(String), output : IO) : Int32
    case command
    when "baseline"      then baseline(args, output)
    when "export"        then export(args, output)
    when "audit"         then audit(args, output)
    when "import"        then import_ledger(args, output)
    when "worklist"      then worklist(args, output)
    when "stale"         then stale(args, output)
    when "scope"         then scope_update(args, output)
    when "vendor-report" then vendor_report(args, output)
    when "vendor-diff"   then vendor_diff(args, output)
    else                      raise Porting::CLI::CommandError.new("usage_error", "Unknown command #{command.inspect}", 2)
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
    commands << "stale"
    commands << "scope"
    commands << "vendor-report"
    commands << "vendor-diff" if native && sqlite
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
      values: %w(--config --baseline --tsv --out --source-map --ref-prefix --import-map --report),
      flags: %w(--dry-run --expand-dir-refs --require-complete),
      lists: %w(--status-map),
    )
    config = load_config(options)
    baseline = File.expand_path(required(options, "--baseline"))
    tsv = File.expand_path(required(options, "--tsv"))
    output_path = options.values["--out"]? || (baseline.ends_with?(".json") ? baseline.sub(/\.json$/, ".merged.json") : baseline + ".merged.json")
    output_path = File.expand_path(output_path)
    report_path = import_report_path(options, output_path)
    source_map = options.values["--source-map"]?.try { |path| load_source_map(File.expand_path(path)) } ||
                 {} of String => String
    status_map = parse_status_map(options.lists["--status-map"]?)
    import_map = options.values["--import-map"]?.try { |path| ImportMap.load(File.expand_path(path)) } || {} of String => String
    summary = LedgerImport.run(
      baseline, tsv, output_path, options.flags.includes?("--dry-run"), source_map, status_map,
      options.values["--ref-prefix"]?, options.flags.includes?("--expand-dir-refs"), config.target_root,
      import_map, options.flags.includes?("--require-complete"),
      report_path, config.fingerprint,
    )
    emit_result(output, "import", config, summary.result)
    0
  end

  private def self.import_report_path(options : Options, output_path : String) : String?
    requested = options.values["--report"]? || return nil
    path = File.expand_path(requested)
    protected_paths = %w(--config --baseline --tsv --source-map --import-map)
      .compact_map { |key| options.values[key]? }.map { |value| import_real_path(value) }
    protected_paths << import_real_path(output_path)
    if protected_paths.includes?(import_real_path(path))
      raise Porting::CLI::CommandError.new("invalid_import_report",
        "Import report must be separate from the manifest and input files", 2)
    end
    path
  end

  private def self.import_real_path(path : String) : String
    absolute = File.expand_path(path)
    return File.realpath(absolute) if File.exists?(absolute)
    directory = File.dirname(absolute)
    Dir.exists?(directory) ? File.join(File.realpath(directory), File.basename(absolute)) : absolute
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
          "Unknown status #{canonical.inspect}; use missing, in_progress, partial, ported, skipped or intentional_divergence", 2)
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

  private def self.stale(args : Array(String), output : IO) : Int32
    options = parse_options(
      args,
      values: %w(--config --file --limit),
      flags: [] of String,
      lists: [] of String,
    )
    config = load_config(options)
    path = File.expand_path(required(options, "--file"))
    ledger = Porting::CLI::InventoryRead.run(config, nil)
    document = JSON.parse(ledger["document_json"]?.try(&.as_s?) ||
                          raise Porting::CLI::CommandError.new("invalid_inventory", "Inventory returned no document", 1))
    stale_document = JSON.parse(File.read(path))
    ids = stale_document["rows"]?.try(&.as_a?).try { |rows| rows.compact_map { |row| row.as_h?.try(&.["id"]?).try(&.as_s?) } } || [] of String
    certificates = completion_certificates(config, ids)
    result = Porting::App::StaleReport.report(stale_document, document, config.workflow, certificates)
    if raw_limit = options.values["--limit"]?
      limit = raw_limit.to_i?
      raise Porting::CLI::CommandError.new("usage_error", "--limit must be a positive integer", 2) unless limit && limit > 0
      result.as_h["rows"] = JSON.parse(result["rows"].as_a.first(limit).to_json)
    end
    result.as_h["file"] = JSON::Any.new(path)
    emit_result(output, "stale", config, result)
    0
  end

  private def self.completion_certificates(config : Porting::CLI::Configuration, ids : Array(String)) : Hash(String, String)
    {% if flag?(:porting_sqlite) %}
      inventory = config.inventory
      return {} of String => String unless inventory && inventory.format == "sqlite"

      opened = Porting::SQLiteStore.open(inventory.path).receive
      return {} of String => String if opened.failure?

      store = opened.value!
      result = {} of String => String
      ids.each do |id|
        outcome = store.latest_completion(id).receive
        next if outcome.failure?

        if receipt = outcome.value!
          result[id] = receipt.evidence_sha256
        end
      end
      result
    {% else %}
      {} of String => String
    {% end %}
  end

  private def self.scope_update(args : Array(String), output : IO) : Int32
    options = parse_options(
      args,
      values: %w(--config --from --scope --refresh),
      flags: %w(--dry-run),
      lists: [] of String,
    )
    config_path = File.expand_path(required(options, "--config"))
    config = Porting::CLI::Configuration.load(config_path)
    paths = scope_paths(options)
    original = File.read(config_path)
    scope = read_scope_file(paths.scope)
    updated = updated_scope_config(original, scope, paths.refresh)
    dry_run = options.flags.includes?("--dry-run")
    changed = updated != original
    Publication.publish(config_path, original, {config_path => updated}) if changed && !dry_run
    final_config = dry_run ? config : Porting::CLI::Configuration.load(config_path)
    result = JSON.parse({
      "path"            => config_path,
      "scope"           => paths.scope,
      "scope_count"     => scope.size,
      "refresh"         => paths.refresh,
      "refresh_updated" => !paths.refresh.nil?,
      "dry_run"         => dry_run,
      "changed"         => changed,
    }.to_json)
    emit_result(output, "scope", final_config, result)
    0
  end

  private def self.scope_paths(options : Options) : ScopePaths
    from = options.values["--from"]?
    explicit_scope = options.values["--scope"]?
    if from && explicit_scope
      raise Porting::CLI::CommandError.new("usage_error", "Choose --from DIR or --scope FILE, not both", 2)
    end
    unless from || explicit_scope
      raise Porting::CLI::CommandError.new("usage_error", "Expected --from DIR or --scope FILE", 2)
    end
    explicit_refresh = options.values["--refresh"]?.try { |path| File.expand_path(path) }
    if from
      directory = File.expand_path(from)
      default_refresh = File.join(directory, "refresh.json")
      refresh = explicit_refresh || (default_refresh if File.file?(default_refresh))
      ScopePaths.new(File.join(directory, "scope.json"), refresh)
    else
      scope = explicit_scope.try { |path| File.expand_path(path) } ||
              raise Porting::CLI::CommandError.new("usage_error", "Expected --scope FILE", 2)
      ScopePaths.new(scope, explicit_refresh)
    end
  end

  private def self.updated_scope_config(original : String, scope : Array(String), refresh_path : String?) : String
    document = JSON.parse(original).as_h
    workflow = document["workflow"]?.try(&.as_h?) || {} of String => JSON::Any
    planning = workflow["planning"]?.try(&.as_h?) || {} of String => JSON::Any
    planning["scope"] = JSON.parse(scope.to_json)
    workflow["planning"] = JSON.parse(planning.to_json)
    if path = refresh_path
      workflow["refresh"] = refresh_section(path)
    end
    document["workflow"] = JSON.parse(workflow.to_json)
    JSON.parse(document.to_json).to_pretty_json + "\n"
  end

  private def self.read_scope_file(path : String) : Array(String)
    content = begin
      File.read(path)
    rescue error : IO::Error
      raise Porting::CLI::CommandError.new("invalid_scope", "Could not read scope file #{path}: #{error.message}", 2)
    end
    document = begin
      JSON.parse(content)
    rescue error : JSON::ParseException
      raise Porting::CLI::CommandError.new("invalid_scope", "Scope file is not JSON: #{path}", 2)
    end
    values = document.as_a? ||
             raise Porting::CLI::CommandError.new("invalid_scope", "Scope file must be a JSON array of source ids: #{path}", 2)
    result = string_scope(values, "planning scope", false)
    result.uniq!
    result.sort!
    result
  end

  private def self.refresh_section(path : String) : JSON::Any
    content = begin
      File.read(path)
    rescue error : IO::Error
      raise Porting::CLI::CommandError.new("invalid_refresh", "Could not read refresh file #{path}: #{error.message}", 2)
    end
    document = begin
      JSON.parse(content)
    rescue error : JSON::ParseException
      raise Porting::CLI::CommandError.new("invalid_refresh", "Refresh file is not JSON: #{path}", 2)
    end
    fields = document.as_h? ||
             raise Porting::CLI::CommandError.new("invalid_refresh", "Refresh file must be an object: #{path}", 2)
    refresh = fields["workflow"]?.try(&.as_h?).try(&.["refresh"]?) || fields["refresh"]?
    section = refresh.try(&.as_h?) ||
              raise Porting::CLI::CommandError.new("invalid_refresh", "Refresh file must contain workflow.refresh: #{path}", 2)
    ["old_manifest", "new_manifest"].each do |key|
      entry = section[key]?.try(&.as_h?) ||
              raise Porting::CLI::CommandError.new("invalid_refresh", "workflow.refresh.#{key} must be an object", 2)
      manifest_path = entry["path"]?.try(&.as_s?)
      sha = entry["sha256"]?.try(&.as_s?)
      if manifest_path.nil? || manifest_path.blank? || sha.nil? || !sha.matches?(/\A[0-9a-f]{64}\z/)
        raise Porting::CLI::CommandError.new("invalid_refresh",
          "workflow.refresh.#{key} requires path and a lowercase SHA-256", 2)
      end
    end
    JSON.parse(section.to_json)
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
      flags: %w(--include-tests --include-added --include-untracked),
      lists: %w(--include --exclude),
    )
    config_path = File.expand_path(required(options, "--config"))
    config = Porting::CLI::Configuration.load(config_path)
    language = required(options, "--language")
    grammar = Catalog.grammar_directory(options.values["--grammar-dir"]?)
    Catalog.validate_grammars!(grammar, language)
    default_includes, default_excludes = source_native_scope(config, language)
    includes = options.lists["--include"]
    includes = default_includes if includes.empty?
    excludes = options.lists["--exclude"]
    excludes = default_excludes if excludes.empty?
    include_tests = options.flags.includes?("--include-tests")
    include_untracked = options.flags.includes?("--include-untracked")

    ledger = Porting::CLI::InventoryRead.run(config, nil)
    document = JSON.parse(ledger["document_json"]?.try(&.as_s?) ||
                          raise Porting::CLI::CommandError.new("invalid_inventory", "Inventory returned no document", 1))
    ledger_revision = baseline_revision(document)
    from_ref = options.values["--from"]?
    to_ref = options.values["--to"]?
    unless from_ref || to_ref || ledger_revision
      raise Porting::CLI::CommandError.new("usage_error", "Expected --from REF or --to REF", 2)
    end
    from_ref ||= ledger_revision || "HEAD"
    to_ref ||= "HEAD"

    old_snapshot = git_ref_snapshot(config, from_ref, language, includes, excludes, grammar, include_tests)
    new_snapshot = git_ref_snapshot(config, to_ref, language, includes, excludes, grammar, include_tests)
    report = Porting::App::VendorReport.report(old_snapshot, new_snapshot, document,
      include_tests: include_tests, include_untracked: include_untracked)
    emitted = nil.as(JSON::Any?)
    if emit = options.values["--emit-refresh"]?
      emitted = emit_refresh(
        File.expand_path(emit), config, config_path, to_ref, language, includes, excludes, grammar,
        include_tests, options.flags.includes?("--include-added"),
        report, document, ledger["revision"]? || JSON.parse("{}"))
    end
    repo_root = git_root(config.source_root)
    source_relative = relative_source_root(config.source_root, repo_root)
    files = Porting::App::VendorFiles.report(repo_root, source_relative, from_ref, to_ref, includes, excludes)

    result = JSON.parse(JSON.build do |json|
      json.object do
        json.field "from", from_ref
        json.field "to", to_ref
        json.field "ledger_revision", ledger_revision
        json.field "language", language
        report.as_h.each do |key, value|
          json.field key, value unless key == "units"
        end
        json.field "files", files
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

  private def self.source_native_scope(config : Porting::CLI::Configuration, language : String) : {Array(String), Array(String)}
    if native = config.native
      if native.language == language && native.root == config.source_root
        return {native.include_paths, native.exclude_patterns}
      end
    end
    {[] of String, [] of String}
  end

  private def self.snapshot_root(config : Porting::CLI::Configuration, worktree : String) : String
    root = git_root(config.source_root)
    relative = relative_source_root(config.source_root, root)
    relative == "." ? worktree : File.join(worktree, relative)
  end

  private def self.git_ref_snapshot(config : Porting::CLI::Configuration, ref : String, language : String,
                                    includes : Array(String), excludes : Array(String),
                                    grammar : String, include_tests : Bool = false) : JSON::Any
    with_ref_tree(config, ref) do |worktree|
      config_path = File.tempname("porting-vendor-config", ".json")
      begin
        File.write(config_path, {
          version:     1,
          source_root: snapshot_root(config, worktree),
          target_root: config.target_root,
        }.to_json)
        scoped = Porting::CLI::Configuration.load(config_path)
        declaration_snapshot(scoped, "source", language, includes, excludes, grammar, include_tests,
          vendor_fingerprints: true).document
      ensure
        File.delete(config_path) if File.exists?(config_path)
      end
    end
  end

  private def self.baseline_revision(document : JSON::Any) : String?
    revision = document["baseline"]?.try(&.as_h?).try(&.["source_revision"]?).try(&.as_s?)
    revision && !revision.blank? ? revision : nil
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

  # Reuse the store's exact active refresh manifest bytes when the ledger is
  # refresh-enabled, so the emitted old manifest matches the pinned fingerprint.
  private def self.active_manifest_content(config : Porting::CLI::Configuration) : String?
    {% if flag?(:porting_sqlite) %}
      inventory = config.inventory
      return nil unless inventory && inventory.format == "sqlite"

      opened = Porting::SQLiteStore.open(inventory.path).receive
      return nil if opened.failure?

      manifest = opened.value!.baseline_manifest.receive
      return nil if manifest.failure?

      manifest.value!.try(&.content)
    {% else %}
      nil
    {% end %}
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
    active_content = active_manifest_content(config)
    old_document = active_content ? JSON.parse(active_content) : refresh_source_document(document)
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
    projection = Porting::App::VendorRefresh.project(old_document, new_baseline, moves, include_added)
    new_document = projection.document

    old_path = File.join(directory, "old_manifest.json")
    new_path = File.join(directory, "new_manifest.json")
    File.write(old_path, active_content || (old_document.to_pretty_json + "\n"))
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
    if request = migrate_request(proposal, projection.moves, revision)
      migrate_path = File.join(directory, "migrate-request.json")
      File.write(migrate_path, request.to_pretty_json + "\n")
    end

    stale_path = File.join(directory, "stale-completion.json")
    File.write(stale_path, stale_completion(units, old_document).to_pretty_json + "\n")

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

  private def self.migrate_request(proposal : Porting::BaselineRefresh::Proposal, moves : Hash(String, String),
                                   revision : JSON::Any) : JSON::Any?
    retirements = proposal.retirements.to_set
    additions = proposal.additions.to_set
    pairs = moves.to_a.select { |old_id, new_id| retirements.includes?(old_id) && additions.includes?(new_id) }
    pairs.sort_by!(&.[0])
    return nil if pairs.empty? && proposal.retirements.empty?

    mappings = JSON.parse(pairs.map { |old_id, new_id| {"old_id" => old_id, "new_id" => new_id} }.to_json).as_a
    old_id = pairs.empty? ? proposal.retirements.first : pairs.first[0]
    new_id = pairs.empty? ? nil : pairs.first[1]
    JSON.parse({
      "version"           => 1,
      "old_id"            => old_id,
      "new_id"            => new_id,
      "proposal_sha256"   => proposal.sha256,
      "reviewer"          => "",
      "basis"             => "",
      "mappings"          => mappings,
      "expected_revision" => revision,
      "operation_id"      => "vendor-refresh-#{proposal.sha256[0, 12]}",
      "dry_run"           => true,
    }.to_json)
  end

  private def self.stale_completion(units : Array(JSON::Any), old_document : JSON::Any) : JSON::Any
    old_rows = Porting::App::VendorRefresh.rows(old_document)
    stale = [] of JSON::Any
    units.each do |unit|
      next unless stale_change?(unit)
      next unless unit["recorded_status"]?.try(&.as_s?).in?("ported", "partial")

      stale << stale_row(unit, old_rows)
    end
    by_kind = {} of String => Int32
    by_priority = {} of Int32 => Int32
    stale.each do |row|
      fields = row.as_h
      kind = fields["kind"]?.try(&.as_s?) || "unknown"
      by_kind[kind] = (by_kind[kind]? || 0) + 1
      priority = fields["priority"]?.try(&.as_i?) || 0
      by_priority[priority] = (by_priority[priority]? || 0) + 1
    end
    JSON.parse({
      "version"     => 1,
      "count"       => stale.size,
      "by_kind"     => by_kind.to_a.sort_by(&.[0]).to_h,
      "by_priority" => by_priority.to_a.sort_by(&.[0]).map { |key, value| {key.to_s, value} }.to_h,
      "rows"        => stale,
    }.to_json)
  end

  private def self.stale_change?(unit : JSON::Any) : Bool
    change = unit["change"]?.try(&.as_s?)
    return true if change == "changed"
    return false unless change == "moved"
    return true if unit["old_signature"]?.try(&.as_s?) != unit["new_signature"]?.try(&.as_s?)

    old_sha = unit["old_content_sha256"]?.try(&.as_s?)
    new_sha = unit["new_content_sha256"]?.try(&.as_s?)
    !old_sha.nil? && !new_sha.nil? && old_sha != new_sha
  end

  private def self.stale_row(unit : JSON::Any, old_rows : Hash(String, JSON::Any)) : JSON::Any
    id = unit["id"].as_s
    old_id = unit["old_id"]?.try(&.as_s?)
    old_key = stale_old_key(old_id, id)
    ledger_row = old_rows[old_key]? || old_rows[id]?
    kind = first_present([unit["kind"]?.try(&.as_s?), subject_kind_of(ledger_row), id.split("::", 3)[1]?])
    recorded_status = unit["recorded_status"]?.try(&.as_s?)
    JSON.parse({
      "id"                 => id,
      "kind"               => kind,
      "priority"           => stale_priority(unit, recorded_status),
      "change"             => unit["change"]?.try(&.as_s?) || "changed",
      "source_path"        => id.split("::", 2).first,
      "old_source_path"    => old_key.split("::", 2).first,
      "recorded_status"    => recorded_status,
      "old_signature"      => unit["old_signature"]?.try(&.as_s?) || "",
      "new_signature"      => unit["new_signature"]?.try(&.as_s?) || "",
      "old_content_sha256" => unit["old_content_sha256"]?.try(&.as_s?),
      "new_content_sha256" => unit["new_content_sha256"]?.try(&.as_s?),
      "old_id"             => old_id,
      "reasons"            => unit["reasons"]?.try(&.as_a?) || [] of JSON::Any,
      "references"         => references_of(ledger_row),
    }.to_json)
  end

  private def self.stale_old_key(old_id : String?, id : String) : String
    return id if old_id.nil? || old_id.empty?

    old_id
  end

  private def self.first_present(values : Array(String?)) : String?
    values.each do |value|
      return value if value && !value.empty?
    end
    nil
  end

  private def self.subject_kind_of(ledger_row : JSON::Any?) : String?
    ledger_row.try { |item| item["subject"]?.try(&.as_h?).try(&.["kind"]?).try(&.as_s?) }
  end

  private def self.references_of(ledger_row : JSON::Any?) : Array(JSON::Any)
    ledger_row.try { |item| item["references"]?.try(&.as_a?) } || [] of JSON::Any
  end

  private def self.stale_priority(unit : JSON::Any, recorded_status : String?) : Int32
    unit["priority"]?.try(&.as_i?) || (recorded_status == "partial" ? 1 : 0)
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
      flags: %w(--include-tests --include-untracked),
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
      include_untracked: options.flags.includes?("--include-untracked"),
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
                                        grammar : String, include_tests : Bool,
                                        vendor_fingerprints : Bool = false) : DeclarationSnapshot
    snapshot = JSON.parse("null")
    warnings = [] of String
    fingerprint_root = vendor_fingerprints ? config.source_root : nil
    with_scoped_config(config, side, language, includes, excludes, grammar) do |scoped|
      if Catalog::TYPED_LANGUAGES.includes?(language)
        data = typed(scoped)
        extras = [] of Manifest::Item
        if include_tests
          discovery = discover(scoped)
          extras = Manifest.items(discovery, "source", true, Catalog::DEFAULT_KINDS, fingerprint_root)
            .select { |item| item.kind == "test" }
          warnings = typed_warnings(data) + discovery_warnings(discovery)
        else
          warnings = typed_warnings(data)
        end
        snapshot = Manifest.snapshot(data, include_tests, extras)
      else
        data = discover(scoped)
        items = Manifest.items(data, "source", include_tests, Catalog::DEFAULT_KINDS, fingerprint_root)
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
                    [--import-map FILE] [--report FILE] [--require-complete] [--dry-run]
           #{program_name} worklist --config PATH [--report FILE] [--limit N]
           #{program_name} stale --config PATH --file FILE [--limit N]
           #{program_name} scope --config PATH (--from DIR | --scope FILE) [--refresh FILE] [--dry-run]
           #{program_name} vendor-report --config PATH --old FILE --new FILE [--include-tests] [--include-untracked] [--limit N]
           #{program_name} vendor-diff --config PATH --language LANG [--from REF] [--to REF] [--include-tests] [--include-untracked] [--include-added] [options]
           #{program_name} reconcile --typed --config PATH --source-language LANG [options]

    Commands: baseline, audit, export, import, worklist, stale, scope, vendor-report, vendor-diff,
              discover, typed, inventory, initialize, verify, check, update, complete, refresh,
              migrate, reconcile, plan
    TEXT
  end
end
