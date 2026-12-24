///|
/// Metadata for a single generated migration, ordered by `idx`.
priv struct JournalEntry {
  idx : Int32
  /// Migration file stem (e.g. `0001_add_plan`).
  tag : String
  /// Generation timestamp in milliseconds since Unix epoch (informational;
  /// execution order uses `idx`).
  when_ : Int64
  /// Whether the `.sql` file is split with statement breakpoints.
  breakpoints : Bool
}

///|
/// Index of all migrations in the migrations directory (`meta/_journal.json`).
///
/// Tracks dialect and explicit numeric ordering independently of directory
/// listing order.
priv struct Journal {
  version : String
  dialect : @plexus.Dialect
  entries : Array[JournalEntry]
}

///|
const JOURNAL_VERSION = "1"

///|
fn Journal::new(dialect : @plexus.Dialect) -> Journal {
  { version: JOURNAL_VERSION, dialect, entries: [], }
}

///|
/// Return the most recent migration entry, if any.
fn Journal::last(self : Journal) -> JournalEntry? {
  if self.entries.is_empty() {
    None
  } else {
    Some(self.entries[self.entries.length() - 1])
  }
}

///|
/// Return the numeric index for the next migration.
fn Journal::next_index(self : Journal) -> Int32 {
  match self.last() {
    None => 0
    Some(e) => e.idx + 1
  }
}

///|
fn Journal::to_json_string(self : Journal) -> String {
  let buf = StringBuilder()
  buf.write_string("{\n")
  buf.write_string("  \"version\": \{quote(self.version)},\n")
  buf.write_string(
    "  \"dialect\": \{quote(@ddl.dialect_name(self.dialect))},\n",
  )
  buf.write_string("  \"entries\": [")
  for i, e in self.entries {
    buf.write_string(if i == 0 { "\n" } else { ",\n" })
    buf.write_string(
      "    { \"idx\": \{e.idx}, \"tag\": \{quote(e.tag)}, \"when\": \{e.when_}, \"breakpoints\": \{e.breakpoints} }",
    )
  }
  buf.write_string(
    if self.entries.is_empty() {
      "]\n}\n"
    } else {
      "\n  ]\n}\n"
    },
  )
  buf.to_string()
}

///|
fn Journal::from_json_string(text : String) -> Journal raise MigrationError {
  let json = @json.parse(text) catch {
    e => raise BadJournal(reason="not valid JSON: \{e}")
  }
  guard json is Object(obj) else {
    raise BadJournal(reason="expected a JSON object")
  }
  let version = match obj.get("version") {
    Some(String(s)) => s
    _ => raise BadJournal(reason="missing `version`")
  }
  guard version == JOURNAL_VERSION else {
    raise BadJournal(
      reason="journal format version \{version}, this plexus writes \{JOURNAL_VERSION}",
    )
  }
  let dialect = match obj.get("dialect") {
    Some(String(s)) =>
      @ddl.dialect_of_name(s) catch {
        e => raise BadJournal(reason=Show::to_string(e))
      }
    _ => raise BadJournal(reason="missing `dialect`")
  }
  let entries = []
  guard obj.get("entries") is Some(Array(items)) else {
    raise BadJournal(reason="missing `entries`")
  }
  for item in items {
    guard item is Object(e) else {
      raise BadJournal(reason="every entry must be an object")
    }
    let idx = match e.get("idx") {
      Some(Number(n, ..)) => n.to_int()
      _ => raise BadJournal(reason="an entry is missing `idx`")
    }
    let tag = match e.get("tag") {
      Some(String(s)) => s
      _ => raise BadJournal(reason="entry \{idx} is missing `tag`")
    }
    entries.push({
      idx,
      tag,
      when_: match e.get("when") {
        Some(Number(n, ..)) => n.to_int64()
        _ => 0
      },
      breakpoints: !(e.get("breakpoints") is Some(False)),
    })
  }
  entries.sort_by_key(e => e.idx)
  { version, dialect, entries, }
}
