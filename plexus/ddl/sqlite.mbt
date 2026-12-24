///|
/// Generate SQLite DDL statements to migrate from `before` to `after`.
///
/// SQLite's `ALTER TABLE` only supports adding and dropping plain columns.
/// Type changes, new constraints, or dropping indexed columns require
/// rebuilding the table. This emitter checks each table up front and emits
/// either direct `ALTER TABLE` statements or a full table rebuild.
fn sqlite_statements(
  before : Snapshot,
  after : Snapshot,
) -> Array[String] raise DdlError {
  let changes = diff(before, after)
  let out : Array[String] = []
  let rebuilt : Array[String] = []

  // Determine which existing tables require a rebuild so index statements can
  // skip them.
  for t in after.tables {
    guard before.table(t.name) is Some(old) else { continue }
    let cs = column_changes(changes, t.name)
    check_column_changes(t.name, cs)
    if cs.length() > 0 && needs_rebuild(old, cs) {
      rebuilt.push(t.name)
    }
  }

  // 1. Drop changed or removed indexes on tables that are not being rebuilt
  // (rebuilt tables drop their indexes automatically).
  for c in changes {
    if c is DropIndex(table~, index~) && !rebuilt.contains(table) {
      out.push("DROP INDEX \{ident(index)};")
    }
  }

  // 2. Create new tables and their indexes before referencing columns are
  // modified.
  let created : Array[TableDef] = []
  for c in changes {
    if c is CreateTable(t) {
      created.push(t)
    }
  }
  for t in creation_order(created) {
    out.push(create_table_sql(t, name=t.name))
    for idx in t.indexes {
      out.push(create_index_sql(t.name, idx))
    }
  }

  // 3. Apply column changes to existing tables.
  for t in after.tables {
    guard before.table(t.name) is Some(old) else { continue }
    let cs = column_changes(changes, t.name)
    guard cs.length() > 0 else { continue }
    if rebuilt.contains(t.name) {
      for s in rebuild_table_sql(old, t) {
        out.push(s)
      }
    } else {
      for c in cs {
        match c {
          AddColumn(table~, column~) =>
            out.push("ALTER TABLE \{ident(table)} ADD \{column_sql(column)};")
          DropColumn(table~, column~) =>
            out.push(
              "ALTER TABLE \{ident(table)} DROP COLUMN \{ident(column)};",
            )
          _ => ()
        }
      }
    }
  }

  // 4. Drop removed tables.
  for c in changes {
    if c is DropTable(name) {
      out.push("DROP TABLE \{ident(name)};")
    }
  }

  // 5. Create new indexes and recreate all indexes for rebuilt tables.
  for c in changes {
    if c is CreateIndex(table~, index~) && !rebuilt.contains(table) {
      out.push(create_index_sql(table, index))
    }
  }
  for t in after.tables {
    if rebuilt.contains(t.name) {
      for idx in t.indexes {
        out.push(create_index_sql(t.name, idx))
      }
    }
  }
  out
}

///|
/// Filter changes to column-level operations for a single table.
fn column_changes(changes : Array[Change], table : String) -> Array[Change] {
  changes.filter(c => {
    match c {
      AddColumn(table=t, ..)
      | DropColumn(table=t, ..)
      | AlterColumn(table=t, ..) => t == table
      _ => false
    }
  })
}

///|
/// Reject column changes that fail on tables containing existing rows.
///
/// Adding a `NOT NULL` column or making an existing column `NOT NULL` requires
/// a default value so existing rows can be populated.
fn check_column_changes(
  table : String,
  cs : Array[Change],
) -> Unit raise DdlError {
  for c in cs {
    let col = match c {
      AddColumn(column~, ..) => column
      AlterColumn(after~, before~, ..) =>
        if before.not_null || !after.not_null {
          continue
        } else {
          after
        }
      _ => continue
    }
    if col.not_null && col.default_sql is None {
      raise UnsafeChange(
        table~,
        reason="column `\{col.name}` is NOT NULL with no default, so existing rows have no value to take; add `#plexus.column(default=\"...\")` or make the field optional",
      )
    }
  }
}

///|
/// Return true if the table's changes cannot be expressed with SQLite
/// `ALTER TABLE`.
fn needs_rebuild(old : TableDef, cs : Array[Change]) -> Bool {
  for c in cs {
    match c {
      AlterColumn(..) => return true
      // `ADD COLUMN` does not allow PRIMARY KEY or UNIQUE constraints.
      AddColumn(column~, ..) =>
        if column.primary_key || column.unique {
          return true
        }
      // `DROP COLUMN` cannot drop a column that is part of a key or index.
      DropColumn(column~, ..) =>
        if old.column(column) is Some(prev) {
          if prev.primary_key || prev.unique {
            return true
          }
          for idx in old.indexes {
            if idx.columns.contains(column) {
              return true
            }
          }
        }
      _ => ()
    }
  }
  false
}

///|
/// Rebuild a table with a new schema while preserving existing rows.
///
/// Copies columns present in both the old and new definitions. Newly added
/// `NOT NULL` columns rely on their default (enforced by
/// `check_column_changes`).
///
/// Columns that transitioned from nullable to `NOT NULL` are copied with
/// `coalesce(col, default)` so existing `NULL` values are backfilled before
/// hitting the new constraint.
fn rebuild_table_sql(old : TableDef, new_table : TableDef) -> Array[String] {
  let tmp = "__new_" + new_table.name
  let names = []
  let values = []
  for c in new_table.columns {
    guard old.column(c.name) is Some(prev) else { continue }
    names.push(ident(c.name))
    if c.not_null && !prev.not_null && c.default_sql is Some(d) {
      values.push("coalesce(\{ident(c.name)}, \{d})")
    } else {
      values.push(ident(c.name))
    }
  }
  let out = ["PRAGMA foreign_keys=OFF;", create_table_sql(new_table, name=tmp)]
  if names.length() > 0 {
    out.push(
      "INSERT INTO \{ident(tmp)} (\{names.join(", ")})\nSELECT \{values.join(", ")} FROM \{ident(old.name)};",
    )
  }
  out.push("DROP TABLE \{ident(old.name)};")
  out.push("ALTER TABLE \{ident(tmp)} RENAME TO \{ident(new_table.name)};")
  out.push("PRAGMA foreign_keys=ON;")
  out
}

///|
/// Emit a `CREATE TABLE` statement under `name` (which may differ from
/// `table.name` during a temporary table rebuild).
fn create_table_sql(table : TableDef, name~ : String) -> String {
  let buf = StringBuilder()
  buf.write_string("CREATE TABLE \{ident(name)} (\n")
  for i, c in table.columns {
    buf.write_string("  ")
    buf.write_string(column_sql(c))
    buf.write_string(if i == table.columns.length() - 1 { "\n" } else { ",\n" })
  }
  buf.write_string(");")
  buf.to_string()
}

///|
/// Emit a single column definition for `CREATE TABLE` or `ALTER TABLE ADD`.
fn column_sql(c : ColumnDef) -> String {
  let buf = StringBuilder()
  buf.write_string("\{ident(c.name)} \{c.ty}")
  if c.primary_key {
    buf.write_string(" PRIMARY KEY")
    if c.autoincrement {
      buf.write_string(" AUTOINCREMENT")
    }
  }
  if c.not_null {
    buf.write_string(" NOT NULL")
  }
  if c.unique && !c.primary_key {
    buf.write_string(" UNIQUE")
  }
  if c.default_sql is Some(d) {
    buf.write_string(" DEFAULT \{d}")
  }
  if c.references is Some(r) {
    buf.write_string(" REFERENCES \{ident(r.table)}(\{ident(r.column)})")
    if r.on_delete is Some(a) {
      buf.write_string(" ON DELETE \{a}")
    }
    if r.on_update is Some(a) {
      buf.write_string(" ON UPDATE \{a}")
    }
  }
  buf.to_string()
}

///|
fn create_index_sql(table : String, idx : IndexDef) -> String {
  let unique = if idx.unique { "UNIQUE " } else { "" }
  let cols = idx.columns.map(ident).join(", ")
  "CREATE \{unique}INDEX \{ident(idx.name)} ON \{ident(table)} (\{cols});"
}
