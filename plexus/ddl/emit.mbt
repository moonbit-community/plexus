///|
/// Render the SQL statements needed to migrate from `before` to `after`.
///
/// Dispatches on the target snapshot's dialect and rejects snapshots with
/// mismatched dialects.
pub fn statements(
  before : Snapshot,
  after : Snapshot,
) -> Array[String] raise DdlError {
  guard before.dialect == after.dialect else {
    raise UnsupportedDialect(
      dialect=dialect_name(after.dialect),
      reason="the previous snapshot is for \{dialect_name(before.dialect)}",
    )
  }
  match after.dialect {
    Sqlite => sqlite_statements(before, after)
    Postgres =>
      raise UnsupportedDialect(
        dialect="postgres",
        reason="the type mapping is in place but the DDL emitter is not written yet",
      )
  }
}

///|
/// Quote a SQL identifier with double quotes, doubling any embedded quotes.
///
/// Both SQLite and PostgreSQL accept standard double-quoted identifiers,
/// matching `sql/emit.mbt`.
pub fn ident(name : String) -> String {
  let buf = StringBuilder()
  buf.write_string("\"")
  for c in name {
    if c == '"' {
      buf.write_string("\"\"")
    } else {
      buf.write_char(c)
    }
  }
  buf.write_string("\"")
  buf.to_string()
}

///|
/// Statement separator written inside generated migration files.
///
/// Uses an explicit marker instead of splitting on `;`, since default
/// expressions or trigger bodies can contain semicolons.
pub const BREAKPOINT = "--> statement-breakpoint"

///|
/// Render SQL statements into a `.sql` migration file body.
pub fn migration_sql(statements : Array[String]) -> String {
  let buf = StringBuilder()
  for i, s in statements {
    if i > 0 {
      buf.write_string("\{BREAKPOINT}\n")
    }
    buf.write_string(s)
    buf.write_string("\n")
  }
  buf.to_string()
}

///|
/// Split a migration file back into individual SQL statements.
///
/// Inverse of `migration_sql`, shared by migration runners and round-trip
/// tests.
pub fn split_migration(text : String) -> Array[String] {
  let out = []
  let current = StringBuilder()
  let mut empty = true
  for line in text.split("\n") {
    if line.trim() == BREAKPOINT {
      if !empty {
        out.push(current.to_string().trim().to_owned())
      }
      current.reset()
      empty = true
    } else {
      current.write_stringview(line)
      current.write_string("\n")
      if !line.trim().is_empty() {
        empty = false
      }
    }
  }
  if !empty {
    out.push(current.to_string().trim().to_owned())
  }
  out
}
