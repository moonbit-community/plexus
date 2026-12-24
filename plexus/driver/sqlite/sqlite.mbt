///|
/// Plexus driver backed by `moonbit-community/sqlite3`.
///
/// Translates between `SqlValue` and `@sqlite3.Value` (preserving SQLite
/// storage classes and `NULL`), manages native handles, and maps `SqliteError`
/// into `@plexus.DbError`.
pub struct Sqlite {
  conn : @sqlite3.Connection
}

///|
/// Open a SQLite database file, or `":memory:"` for an in-memory database.
pub fn Sqlite::open(path : String) -> Sqlite raise @plexus.DbError {
  { conn: @sqlite3.Connection::open(path), } catch {
    e => raise @plexus.ConnectionFailed("cannot open \{path}: \{describe(e)}")
  }
}

///|
/// Close the connection, releasing the database handle.
pub fn Sqlite::close(self : Sqlite) -> Unit raise @plexus.DbError {
  self.conn.close() catch {
    e => raise @plexus.ConnectionFailed(describe(e))
  }
}

///|
/// Close the connection, ignoring a failure to do so.
fn Sqlite::close_quietly(self : Sqlite) -> Unit {
  self.close() catch {
    _ => ()
  }
}

///|
/// Return the underlying `@sqlite3.Connection`.
pub fn Sqlite::connection(self : Sqlite) -> @sqlite3.Connection {
  self.conn
}

///|
/// Open a SQLite database, run `body`, and close the connection unconditionally
/// on exit.
pub async fn[A] with_connection(path : String, body : async (Sqlite) -> A) -> A {
  let db = Sqlite::open(path)
  // Ignore close errors inside `defer` so they cannot mask an error raised by
  // `body`.
  defer db.close_quietly()
  body(db)
}

///|
pub impl @plexus.Executor for Sqlite with fn dialect(_self) {
  @plexus.Dialect::Sqlite
}

///|
pub impl @plexus.Executor for Sqlite with fn query(self, sql, params, columns~) {
  let stmt = self.prepare(sql)
  // Finalize the prepared statement on exit to free native memory, ignoring
  // finalize errors so they do not mask the original error.
  defer discard(stmt)
  bind_all(stmt, params, sql)
  let rows = []
  while (stmt.step() catch {
          e => raise @plexus.QueryFailed(sql~, message=describe(e))
        }) {
    let row = []
    // Return the projected columns in the order expected by the decoder.
    for i in 0..<columns {
      row.push(cell(stmt, i, sql))
    }
    rows.push(row)
  }
  rows
}

///|
pub impl @plexus.Executor for Sqlite with fn execute(self, sql, params) {
  let stmt = self.prepare(sql)
  defer discard(stmt)
  bind_all(stmt, params, sql)
  run_once(stmt, sql)
  self.changes(sql)
}

///|
pub impl @plexus.Driver for Sqlite with fn begin(self) {
  self.command("BEGIN")
}

///|
pub impl @plexus.Driver for Sqlite with fn commit(self) {
  self.command("COMMIT")
}

///|
pub impl @plexus.Driver for Sqlite with fn rollback(self) {
  self.command("ROLLBACK")
}

///|
/// Read a column cell according to SQLite's actual stored value class.
///
/// SQLite is dynamically typed (e.g. an `INTEGER` column can store text), so
/// reading the value's storage class reflects what is actually stored.
fn cell(
  stmt : @sqlite3.Statement,
  index : Int32,
  sql : String,
) -> @plexus.SqlValue raise @plexus.DbError {
  let value : @sqlite3.Value = stmt.column(index~) catch {
    e => raise @plexus.QueryFailed(sql~, message=describe(e))
  }
  match value {
    Null => VNull
    Integer(n) => VInt(n)
    Real(d) => VDouble(d)
    Text(s) => VText(s)
    Blob(b) => VBytes(b)
  }
}

///|
/// Bind parameters using SQLite's 1-based parameter indices.
fn bind_all(
  stmt : @sqlite3.Statement,
  params : Array[@plexus.SqlValue],
  sql : String,
) -> Unit raise @plexus.DbError {
  for i, v in params {
    stmt.bind(index=i + 1, storage_class(v)) catch {
      e => raise @plexus.QueryFailed(sql~, message=describe(e))
    }
  }
}

///|
/// Convert a `SqlValue` to its corresponding `@sqlite3.Value` storage class.
fn storage_class(v : @plexus.SqlValue) -> @sqlite3.Value {
  match v {
    VNull => Null
    VInt(n) => Integer(n)
    VDouble(d) => Real(d)
    VText(s) => Text(s)
    // SQLite has no boolean type; store 0 or 1, which `SqlDecode for Bool`
    // reads back from `VInt`.
    VBool(b) => Integer(if b { 1 } else { 0 })
    VBytes(b) => Blob(b)
  }
}

///|
/// Return the number of rows modified by the last write statement via
/// `SELECT changes()` on the same connection (`sqlite3_changes` is not exposed
/// by the binding).
fn Sqlite::changes(self : Sqlite, sql : String) -> Int32 raise @plexus.DbError {
  let stmt = self.prepare("SELECT changes()")
  defer discard(stmt)
  let has_row = stmt.step() catch {
    e => raise @plexus.QueryFailed(sql~, message=describe(e))
  }
  if !has_row {
    raise @plexus.QueryFailed(sql~, message="SELECT changes() returned no row")
  }
  let n : Int64 = stmt.column(index=0) catch {
    e => raise @plexus.QueryFailed(sql~, message=describe(e))
  }
  n.to_int()
}

///|
/// Run a statement that takes no parameters and returns no rows.
fn Sqlite::command(self : Sqlite, sql : String) -> Unit raise @plexus.DbError {
  let stmt = self.prepare(sql)
  defer discard(stmt)
  run_once(stmt, sql)
}

///|
/// Execute a statement expected to return no rows.
///
/// Raises `QueryFailed` if a row is returned so `execute` does not silently
/// return a stale `changes()` count for a `SELECT`.
fn run_once(
  stmt : @sqlite3.Statement,
  sql : String,
) -> Unit raise @plexus.DbError {
  let has_row = stmt.step() catch {
    e => raise @plexus.QueryFailed(sql~, message=describe(e))
  }
  if has_row {
    raise @plexus.QueryFailed(
      sql~,
      message="a statement run for its effect returned a row",
    )
  }
}

///|
fn Sqlite::prepare(
  self : Sqlite,
  sql : String,
) -> @sqlite3.Statement raise @plexus.DbError {
  self.conn.prepare(sql) catch {
    e => raise @plexus.QueryFailed(sql~, message=describe(e))
  }
}

///|
/// Finalize a statement and ignore any error.
///
/// `sqlite3_finalize` repeats the most recent step error, which has already
/// been handled on the failure path.
fn discard(stmt : @sqlite3.Statement) -> Unit {
  stmt.finalize() catch {
    _ => ()
  }
}

///|
/// Format a `SqliteError` with its message and error codes (captured by the
/// binding at failure time).
fn describe(e : Error) -> String {
  match e {
    @sqlite3.SqliteError(code~, extended~, msg~) => {
      let classification = match extended {
        Some(extended) =>
          "code=\{@debug.to_string(code)}, extended=\{@debug.to_string(extended)}"
        None => "code=\{@debug.to_string(code)}"
      }
      "\{msg} (\{classification})"
    }
    other => "\{other}"
  }
}
