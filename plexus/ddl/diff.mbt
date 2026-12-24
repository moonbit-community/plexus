///|
/// One schema change between two snapshots.
///
/// Renames are intentionally omitted: source files cannot distinguish a
/// renamed column from a dropped column plus a new one, and guessing wrong
/// would silently lose data. Emitting a drop and an add makes the change
/// visible in the generated SQL before execution.
#derive(Debug, Eq)
pub(all) enum Change {
  CreateTable(TableDef)
  DropTable(String)
  AddColumn(table~ : String, column~ : ColumnDef)
  DropColumn(table~ : String, column~ : String)
  AlterColumn(table~ : String, before~ : ColumnDef, after~ : ColumnDef)
  CreateIndex(table~ : String, index~ : IndexDef)
  DropIndex(table~ : String, index~ : String)
}

///|
/// Compare two snapshots and return changes in execution order.
///
/// New tables are created before columns are altered so new foreign keys can
/// reference tables added in the same migration.
pub fn diff(before : Snapshot, after : Snapshot) -> Array[Change] {
  let changes : Array[Change] = []
  // Drop indexes first because some engines forbid dropping or altering an
  // indexed column.
  for t in after.tables {
    if before.table(t.name) is Some(old) {
      for idx in old.indexes {
        if t.index(idx.name) != Some(idx) {
          changes.push(DropIndex(table=t.name, index=idx.name))
        }
      }
    }
  }
  for t in after.tables {
    if before.table(t.name) is None {
      changes.push(CreateTable(t))
    }
  }
  for t in before.tables {
    if after.table(t.name) is None {
      changes.push(DropTable(t.name))
    }
  }
  for t in after.tables {
    guard before.table(t.name) is Some(old) else { continue }
    for c in t.columns {
      match old.column(c.name) {
        None => changes.push(AddColumn(table=t.name, column=c))
        Some(prev) =>
          if prev != c {
            changes.push(AlterColumn(table=t.name, before=prev, after=c))
          }
      }
    }
    for c in old.columns {
      if t.column(c.name) is None {
        changes.push(DropColumn(table=t.name, column=c.name))
      }
    }
  }
  for t in after.tables {
    guard before.table(t.name) is Some(old) else { continue }
    for idx in t.indexes {
      if old.index(idx.name) != Some(idx) {
        changes.push(CreateIndex(table=t.name, index=idx))
      }
    }
  }
  changes
}

///|
/// Return a one-line summary of a change for `status` output and migration
/// names.
pub fn Change::summary(self : Change) -> String {
  match self {
    CreateTable(t) => "create table \{t.name}"
    DropTable(name) => "drop table \{name}"
    AddColumn(table~, column~) => "add column \{table}.\{column.name}"
    DropColumn(table~, column~) => "drop column \{table}.\{column}"
    AlterColumn(table~, before=_, after~) =>
      "alter column \{table}.\{after.name}"
    CreateIndex(table=_, index~) => "create index \{index.name}"
    DropIndex(table=_, index~) => "drop index \{index}"
  }
}

///|
/// Derive a filename slug from the migration's changes so migration history
/// reads as a changelog in `git log`. Falls back to `migration` when `changes`
/// is empty.
pub fn auto_name(changes : Array[Change]) -> String {
  guard changes.length() > 0 else { return "migration" }
  let head = slug(changes[0].summary())
  if changes.length() == 1 {
    head
  } else {
    "\{head}_and_\{changes.length() - 1}_more"
  }
}

///|
/// Convert a string to a lowercase, underscore-separated filename slug.
fn slug(s : String) -> String {
  let buf = StringBuilder()
  let mut written = false
  let mut pending_sep = false
  for c in s {
    if c.is_ascii_alphabetic() || c.is_ascii_digit() {
      if pending_sep && written {
        buf.write_char('_')
      }
      pending_sep = false
      written = true
      buf.write_char(c.to_ascii_lowercase())
    } else {
      pending_sep = true
    }
  }
  buf.to_string()
}

///|
/// Order tables so each table appears after any table it references.
///
/// SQLite resolves foreign keys lazily, but ordering referenced tables first
/// makes migration files easier to read and matches the order required by
/// stricter dialects.
///
/// Reference cycles are kept in their input order; mutually referencing tables
/// are valid, and this function only orders output.
pub fn creation_order(tables : Array[TableDef]) -> Array[TableDef] {
  let out : Array[TableDef] = []
  let visiting : Array[String] = []
  fn visit(t : TableDef) -> Unit {
    if out.search_by(o => o.name == t.name) is Some(_) ||
      visiting.contains(t.name) {
      return
    }
    visiting.push(t.name)
    for c in t.columns {
      if c.references is Some(r) && r.table != t.name {
        if tables.search_by(o => o.name == r.table) is Some(i) {
          visit(tables[i])
        }
      }
    }
    let _ = visiting.pop()
    out.push(t)
  }

  for t in tables {
    visit(t)
  }
  out
}
