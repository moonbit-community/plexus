///|
/// Schema version recorded in every snapshot file.
///
/// Incremented when the JSON format changes so incompatible snapshots are
/// rejected with a clear error.
pub const SNAPSHOT_VERSION = "1"

///|
/// Database schema state at a point in time.
///
/// Committed alongside each migration so subsequent `generate` runs can diff
/// against it offline without a database connection.
#derive(Debug, Eq)
pub struct Snapshot {
  version : String
  dialect : @plexus.Dialect
  /// Sorted alphabetically by table name so reordering source files does not
  /// produce diffs.
  tables : Array[TableDef]
}

///|
#derive(Debug, Eq)
pub struct TableDef {
  name : String
  /// Column definitions in declaration order (used directly in `CREATE TABLE`).
  columns : Array[ColumnDef]
  /// Sorted alphabetically by index name.
  indexes : Array[IndexDef]
}

///|
/// Column definition with its SQL type resolved for the snapshot's dialect.
///
/// Stores dialect-specific SQL types so diffs reflect the actual database
/// schema.
#derive(Debug, Eq)
pub struct ColumnDef {
  name : String
  ty : String
  not_null : Bool
  primary_key : Bool
  autoincrement : Bool
  unique : Bool
  /// Raw SQL expression, emitted verbatim after `DEFAULT`.
  default_sql : String?
  references : ForeignKey?
}

///|
#derive(Debug, Eq)
pub struct ForeignKey {
  table : String
  column : String
  on_delete : String?
  on_update : String?
}

///|
#derive(Debug, Eq)
pub struct IndexDef {
  name : String
  columns : Array[String]
  unique : Bool
}

///|
#derive(Debug)
pub(all) suberror DdlError {
  /// Two entities map to the same table name.
  DuplicateTable(table~ : String)
  /// Column's MoonBit type has no built-in SQL mapping and no explicit
  /// `sql_type`.
  UnknownColumnType(table~ : String, column~ : String, ty~ : String)
  /// Requested dialect is not supported for this operation.
  UnsupportedDialect(dialect~ : String, reason~ : String)
  /// Schema change cannot be applied safely to a table with existing rows.
  UnsafeChange(table~ : String, reason~ : String)
  /// Snapshot file is invalid or unreadable.
  BadSnapshot(reason~ : String)
}

///|
/// Return an empty snapshot used as the baseline for the first migration.
pub fn Snapshot::empty(dialect : @plexus.Dialect) -> Snapshot {
  { version: SNAPSHOT_VERSION, dialect, tables: [], }
}

///|
pub fn Snapshot::table(self : Snapshot, name : String) -> TableDef? {
  match self.tables.search_by(t => t.name == name) {
    Some(i) => Some(self.tables[i])
    None => None
  }
}

///|
pub fn TableDef::column(self : TableDef, name : String) -> ColumnDef? {
  match self.columns.search_by(c => c.name == name) {
    Some(i) => Some(self.columns[i])
    None => None
  }
}

///|
pub fn TableDef::index(self : TableDef, name : String) -> IndexDef? {
  match self.indexes.search_by(i => i.name == name) {
    Some(i) => Some(self.indexes[i])
    None => None
  }
}

///|
/// Return the canonical dialect name used in config files and snapshots.
pub fn dialect_name(d : @plexus.Dialect) -> String {
  match d {
    Sqlite => "sqlite"
    Postgres => "postgres"
  }
}

///|
/// Parse a dialect name, raising `UnsupportedDialect` if unknown.
pub fn dialect_of_name(name : String) -> @plexus.Dialect raise DdlError {
  match name {
    "sqlite" => Sqlite
    "postgres" | "postgresql" | "pg" => Postgres
    _ =>
      raise UnsupportedDialect(
        dialect=name,
        reason="known dialects are `sqlite` and `postgres`",
      )
  }
}

///|
/// Format `DdlError` as a user-facing message for `plexus-cli`.
pub impl Show for DdlError with fn output(self, logger) {
  logger.write_string(
    match self {
      DuplicateTable(table~) => "two entities both map to table `\{table}`"
      UnknownColumnType(table~, column~, ty~) =>
        "\{table}.\{column}: no built-in SQL type for `\{ty}`; add `#plexus.column(sql_type=\"...\")` to say what it stores"
      UnsupportedDialect(dialect~, reason~) => "dialect `\{dialect}`: \{reason}"
      UnsafeChange(table~, reason~) => "table `\{table}`: \{reason}"
      BadSnapshot(reason~) => "snapshot: \{reason}"
    },
  )
}
