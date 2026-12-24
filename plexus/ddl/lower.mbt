///|
/// Lower parsed entity definitions into a dialect-specific snapshot.
///
/// Dialect type mappings (such as `Int64` and `Bool`) are resolved here so
/// downstream diffing compares SQL types directly.
pub fn snapshot_of(
  specs : Array[@gen.EntitySpec],
  dialect~ : @plexus.Dialect,
) -> Snapshot raise DdlError {
  let tables : Array[TableDef] = []
  for spec in specs {
    if tables.search_by(t => t.name == spec.table) is Some(_) {
      raise DuplicateTable(table=spec.table)
    }
    tables.push(table_of(spec, dialect))
  }
  tables.sort_by((x, y) => lex_compare(x.name, y.name))
  { version: SNAPSHOT_VERSION, dialect, tables, }
}

///|
fn table_of(
  spec : @gen.EntitySpec,
  dialect : @plexus.Dialect,
) -> TableDef raise DdlError {
  let columns : Array[ColumnDef] = []
  for f in spec.fields {
    columns.push(column_of(f, spec.table, dialect))
  }
  let indexes = spec.indexes.map(i => IndexDef::{
    name: i.name,
    columns: i.columns,
    unique: i.unique,
  })
  indexes.sort_by((x, y) => lex_compare(x.name, y.name))
  { name: spec.table, columns, indexes, }
}

///|
fn column_of(
  f : @gen.FieldSpec,
  table : String,
  dialect : @plexus.Dialect,
) -> ColumnDef raise DdlError {
  let ty = match f.sql_type {
    Some(t) => t
    None =>
      match infer_sql_type(f.ty, dialect) {
        Some(t) => t
        None => raise UnknownColumnType(table~, column=f.column, ty=f.ty)
      }
  }
  {
    name: f.column,
    ty,
    // Primary keys are always marked NOT NULL so the database schema matches
    // the non-optional MoonBit field type.
    not_null: !f.nullable || f.is_primary,
    primary_key: f.is_primary,
    autoincrement: f.autoincrement,
    unique: f.unique,
    default_sql: f.default_sql,
    references: f.references.map(r => ForeignKey::{
      table: r.table,
      column: r.column,
      on_delete: r.on_delete,
      on_update: r.on_update,
    }),
  }
}

///|
/// Infer the SQL column type for a built-in MoonBit type.
///
/// Only types supported by `SqlValue` are mapped; wrapper types must declare
/// their column type explicitly via `#plexus.column(sql_type="...")`.
pub fn infer_sql_type(ty : String, dialect : @plexus.Dialect) -> String? {
  let base = if ty.has_suffix("?") {
    ty[:ty.length() - 1].to_owned()
  } else {
    ty
  }
  match (base, dialect) {
    ("Int" | "Int32" | "Int64" | "Bool", Sqlite) => Some("INTEGER")
    ("Double", Sqlite) => Some("REAL")
    ("String", Sqlite) => Some("TEXT")
    ("Bytes", Sqlite) => Some("BLOB")
    ("Int" | "Int32", Postgres) => Some("INTEGER")
    ("Int64", Postgres) => Some("BIGINT")
    ("Bool", Postgres) => Some("BOOLEAN")
    ("Double", Postgres) => Some("DOUBLE PRECISION")
    ("String", Postgres) => Some("TEXT")
    ("Bytes", Postgres) => Some("BYTEA")
    _ => None
  }
}

///|
/// Lexicographical string comparison.
///
/// MoonBit's `Compare for String` uses shortlex order (length first), which
/// sorts `users` before `accounts`. Alphabetical order keeps snapshot diffs
/// predictable.
fn lex_compare(a : String, b : String) -> Int32 {
  let n = if a.length() < b.length() { a.length() } else { b.length() }
  for i in 0..<n {
    let order = a[i].compare(b[i])
    if order != 0 {
      return order
    }
  }
  a.length().compare(b.length())
}
