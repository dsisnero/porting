require "json"

# Builds the curated new manifest for a vendor bump. The engine's `refresh`
# compares two inventory manifests; a raw baseline would import every discovered
# declaration. This projects the current ledger onto the new baseline instead:
# survivors and moved declarations keep their decisions, everything else is
# retired, and new declarations enter only when explicitly requested.
module Porting::App::VendorRefresh
  extend self

  record Projection, document : JSON::Any, moves : Hash(String, String)

  # Rows keyed by exact id, preserving raw fields.
  def rows(document : JSON::Any) : Hash(String, JSON::Any)
    result = {} of String => JSON::Any
    (document["rows"]?.try(&.as_a?) || [] of JSON::Any).each do |row|
      id = row["id"]?.try(&.as_s?) || next
      result[id] = row
    end
    result
  end

  # Returns `new_baseline` with its rows replaced by the carried-over ledger
  # rows and the exact old->new moves actually applied. `moves` maps an old
  # exact id to the id discovery gave it now.
  def project(old_document : JSON::Any, new_baseline : JSON::Any,
              moves : Hash(String, String), include_added : Bool) : Projection
    old_rows = rows(old_document)
    new_rows = rows(new_baseline)
    kept = [] of JSON::Any
    used = Set(String).new
    applied = {} of String => String

    old_rows.each do |id, old_row|
      if current = new_rows[id]?
        kept << carry(old_row, current)
        used << id
      elsif target = moves[id]?
        if current = new_rows[target]?
          kept << carry(old_row, current)
          used << target
          applied[id] = target
        end
      end
    end

    # Tests and other declarations outside the typed snapshot still move
    # between files. Pair a retirement and an addition of the same kind and
    # name when the pairing is unambiguous in both directions.
    remaining_old = old_rows.reject { |id, _| used.includes?(id) }
    remaining_new = new_rows.reject { |id, _| used.includes?(id) || old_rows.has_key?(id) }
    pair_remaining(remaining_old, remaining_new, kept, used, applied)

    if include_added
      new_rows.each do |id, row|
        next if used.includes?(id) || old_rows.has_key?(id)

        kept << row
      end
    end

    document = new_baseline.as_h.dup
    document["rows"] = JSON.parse(kept.sort_by(&.["id"].as_s).to_json)
    Projection.new(JSON.parse(document.to_json), applied)
  end

  # Pair remaining rows in two passes: first with the file basename (a file
  # move), then by kind and name alone. Only unambiguous groups pair.
  private def self.pair_remaining(old_rows : Hash(String, JSON::Any), new_rows : Hash(String, JSON::Any),
                                  kept : Array(JSON::Any), used : Set(String),
                                  applied : Hash(String, String)) : Nil
    old_left = old_rows
    new_left = new_rows
    [true, false].each do |with_file|
      old_groups = group(old_left, with_file)
      new_groups = group(new_left, with_file)
      old_groups.each do |key, old_pair|
        next unless old_pair.size == 1

        new_pair = new_groups[key]?
        next unless new_pair && new_pair.size == 1

        old_id, old_row = old_pair.first
        new_id, current = new_pair.first
        kept << carry(old_row, current)
        used << new_id
        applied[old_id] = new_id
        old_left.delete(old_id)
        new_left.delete(new_id)
      end
    end
  end

  private def self.group(rows : Hash(String, JSON::Any), with_file : Bool = false) : Hash(Tuple(String, String), Array({String, JSON::Any}))
    result = {} of Tuple(String, String) => Array({String, JSON::Any})
    rows.each do |id, row|
      subject = row["subject"]?.try(&.as_h?)
      kind = subject.try(&.["kind"]?).try(&.as_s?)
      name = subject.try(&.["name"]?).try(&.as_s?)
      next unless kind && name

      key = with_file ? {kind, "#{name}\u0000#{File.basename(id.split("::", 2).first)}"} : {kind, name}
      (result[key] ||= [] of {String, JSON::Any}) << {id, row}
    end
    result
  end

  # New baseline fields (id/subject/metadata) with the ledger decision and
  # references carried from the old row.
  private def carry(old_row : JSON::Any, current : JSON::Any) : JSON::Any
    fields = current.as_h.dup
    old_fields = old_row.as_h
    {"decision", "references"}.each do |key|
      fields[key] = old_fields[key] if old_fields.has_key?(key)
    end
    JSON.parse(fields.to_json)
  end
end
