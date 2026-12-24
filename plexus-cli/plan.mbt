///|
/// In-memory representation of a generated migration's files (SQL, snapshot,
/// and metadata).
///
/// Built before writing anything to disk so planning is testable without
/// filesystem IO and partial failures leave no stray files.
priv struct Migration {
  idx : Int32
  /// File stem, e.g. `0001_add_column_accounts_plan`.
  tag : String
  /// Contents of `<out>/<tag>.sql`.
  sql : String
  /// Contents of `<out>/meta/<idx>_snapshot.json`.
  snapshot : String
}

///|
/// Result of planning a `generate` run.
priv struct Plan {
  changes : Array[@ddl.Change]
  /// `None` when the schema already matches the last snapshot.
  migration : Migration?
  /// The journal as it will be after the migration is written.
  journal : Journal
}

///|
/// Compute the next migration from `previous` and `next` snapshots.
///
/// Uses `name` as the filename slug if provided; otherwise derives the slug
/// from the first change.
fn plan(
  journal~ : Journal,
  previous~ : @ddl.Snapshot,
  next~ : @ddl.Snapshot,
  now~ : Int64,
  name? : String,
) -> Plan raise Error {
  let changes = @ddl.diff(previous, next)
  if changes.is_empty() {
    return { changes, migration: None, journal, }
  }
  let idx = journal.next_index()
  let tag = "\{pad_index(idx)}_\{name.unwrap_or(@ddl.auto_name(changes))}"
  let sql = @ddl.migration_sql(@ddl.statements(previous, next))
  let entries = journal.entries.copy()
  entries.push({ idx, tag, when_: now, breakpoints: true, })
  {
    changes,
    migration: Some({ idx, tag, sql, snapshot: next.to_json_string(), }),
    journal: { ..journal, entries, },
  }
}

///|
/// Parse all `(name, contents)` schema sources and lower them into a single
/// snapshot.
///
/// `name` is used only in parse error diagnostics.
fn snapshot_of_sources(
  sources : Array[(String, String)],
  dialect~ : @plexus.Dialect,
) -> @ddl.Snapshot raise Error {
  let specs = []
  for src in sources {
    let (name, text) = src
    for spec in @gen.entities_of(text, name~) {
      specs.push(spec)
    }
  }
  @ddl.snapshot_of(specs, dialect~)
}

///|
/// Zero-pad a migration index to at least four digits (e.g. `12` -> `0012`) so
/// files sort in execution order.
fn pad_index(idx : Int32) -> String {
  let s = idx.to_string()
  if s.length() >= 4 {
    s
  } else {
    "0".repeat(4 - s.length()) + s
  }
}

///|
fn Config::meta_dir(self : Config) -> String {
  self.out + "/meta"
}

///|
fn Config::journal_path(self : Config) -> String {
  self.meta_dir() + "/_journal.json"
}

///|
fn Config::migration_path(self : Config, tag : String) -> String {
  self.out + "/" + tag + ".sql"
}

///|
fn Config::snapshot_path(self : Config, idx : Int32) -> String {
  self.meta_dir() + "/" + pad_index(idx) + "_snapshot.json"
}

///|
/// Format a list of schema changes as a human-readable summary.
fn describe(changes : Array[@ddl.Change]) -> String {
  if changes.is_empty() {
    "no schema changes"
  } else {
    changes.map(c => "  " + c.summary()).join("\n")
  }
}
