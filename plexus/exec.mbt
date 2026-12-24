///|
/// Errors originating from the database or driver.
#derive(Debug)
pub(all) suberror DbError {
  /// The driver could not connect to the database.
  ConnectionFailed(String)
  /// The database rejected or failed a statement.
  QueryFailed(sql~ : String, message~ : String)
  /// `one` found no row where exactly one was required.
  NotFound(sql~ : String)
  /// `one` found more than one row.
  TooManyRows(sql~ : String, got~ : Int32)
  /// A nested transaction failed and the enclosing body continued anyway. The
  /// outermost scope rolled back instead of committing partial work and
  /// reports the original failure.
  RollbackOnly(cause~ : Error)
}

///|
/// Statement execution interface without transaction control.
///
/// `Tx` implements `Executor` so code inside a `transaction` body can run
/// statements while commit and rollback remain managed by `transaction`.
pub(open) trait Executor {
  /// Run a query and return its rows in projection order.
  ///
  /// `columns` is the expected column count so drivers know how many values to
  /// read from each row.
  async fn query(Self, String, Array[SqlValue], columns~ : Int32) -> Array[
    Array[SqlValue],
  ] raise DbError
  /// Run a statement and return the number of affected rows.
  async fn execute(Self, String, Array[SqlValue]) -> Int32 raise DbError
  /// SQL dialect (placeholder syntax) expected by this executor.
  fn dialect(Self) -> Dialect
}

///|
/// Database binding interface: an `Executor` with transaction lifecycle methods.
///
/// Everything above this trait is dialect-agnostic; plexus builds SQL text and
/// an ordered parameter list for the driver to run. A driver represents a
/// single connection (connection pooling belongs outside this trait).
///
/// Transaction methods live here instead of on `Executor` so only `Tx` calls
/// `begin`, `commit`, and `rollback`; values passed to user callbacks only
/// expose `Executor`.
pub(open) trait Driver: Executor {
  async fn begin(Self) -> Unit raise DbError
  async fn commit(Self) -> Unit raise DbError
  async fn rollback(Self) -> Unit raise DbError
}

///|
/// Wraps a `Driver` and tracks nested transaction depth on that connection.
///
/// Create one `Tx` per connection and pass it to every repository so nested
/// `transaction` calls join the enclosing transaction instead of sending a
/// second `BEGIN`.
///
/// ```moonbit nocheck
/// let db = @plexus.Tx::new(driver)
/// let tickets = SqlTickets::new(db)
/// let users = SqlUsers::new(db)
/// @plexus.transaction(db, _ => {
///   tickets.save(a) // both saves land in one transaction
///   users.save(b)
/// })
/// ```
///
/// `Tx` is not safe to share across concurrent tasks because `depth` tracks
/// call-stack nesting on a single connection.
pub struct Tx[D] {
  db : D
  /// Number of currently open `transaction` scopes. Zero means no transaction
  /// is active and the next call must send `BEGIN`.
  mut depth : Int32
  /// First error raised by a nested scope, if any. Cleared when the outermost
  /// scope finishes.
  mut failure : Error?
}

///|
/// Wrap a driver so transactions over it can nest.
pub fn[D] Tx::new(db : D) -> Tx[D] {
  { db, depth: 0, failure: None, }
}

///|
/// Returns the underlying driver for operations plexus does not model.
///
/// Inside a `transaction` body this accesses the same connection, which also
/// exposes `commit` and `rollback` directly; avoid calling them manually.
pub fn[D] Tx::driver(self : Tx[D]) -> D {
  self.db
}

///|
/// Whether a transaction is currently open on this connection.
pub fn[D] Tx::is_open(self : Tx[D]) -> Bool {
  self.depth > 0
}

///|
pub impl[D : Driver] Executor for Tx[D] with fn query(
  self,
  sql,
  params,
  columns~,
) {
  Executor::query(self.db, sql, params, columns~)
}

///|
pub impl[D : Driver] Executor for Tx[D] with fn execute(self, sql, params) {
  Executor::execute(self.db, sql, params)
}

///|
pub impl[D : Driver] Executor for Tx[D] with fn dialect(self) {
  Executor::dialect(self.db)
}

///|
/// Run `body` inside a transaction, committing on success and rolling back on
/// failure.
///
/// Exposing a scoped combinator ensures an early `raise` in `body` cannot
/// leave a transaction open.
///
/// Calls may nest. Only the outermost scope sends `BEGIN` and `COMMIT`; inner
/// scopes run inside the existing transaction. Because savepoints are not
/// used, a failure in an inner scope cannot be undone independently: it marks
/// the transaction rollback-only, and the outermost scope rolls back and
/// raises `RollbackOnly` even if the outer body caught the inner error.
pub async fn[D : Driver, A] transaction(
  tx : Tx[D],
  body : async (Tx[D]) -> A,
) -> A {
  if tx.depth > 0 {
    tx.join(body)
  } else {
    tx.outermost(body)
  }
}

///|
/// Run `body` inside an already-open transaction without sending `BEGIN` or
/// `COMMIT`. Depth is still incremented so deeply nested scopes stay tracked.
// `defer` handles depth cleanup on both normal and error exits. The `catch`
// block records the error to poison the transaction because `errdefer` cannot
// inspect the raised error; silence `fragile_catch_all` for this function.
#warnings("-fragile_catch_all")
async fn[D, A] Tx::join(self : Tx[D], body : async (Tx[D]) -> A) -> A {
  self.depth += 1
  defer {
    self.depth -= 1
  }
  body(self) catch {
    e => {
      // Record only the first failure that poisoned the transaction.
      if self.failure is None {
        self.failure = Some(e)
      }
      raise e
    }
  }
}

///|
/// Open a transaction, run `body`, and close it exactly once.
async fn[D : Driver, A] Tx::outermost(
  self : Tx[D],
  body : async (Tx[D]) -> A,
) -> A {
  Driver::begin(self.db)
  self.depth = 1
  self.failure = None
  let result = {
    errdefer {
      self.finish() |> ignore
      @async.protect_from_cancel(() => self.rollback_quietly())
    }
    body(self)
  }
  // Checked outside the block above so `errdefer` only covers `body` and a
  // `raise` here cannot trigger a second rollback.
  match self.finish() {
    // The body caught a nested scope's failure and returned normally. Roll back
    // instead of committing partial work.
    Some(cause) => {
      @async.protect_from_cancel(() => self.rollback_quietly())
      raise RollbackOnly(cause~)
    }
    None => {
      errdefer @async.protect_from_cancel(() => self.rollback_quietly())
      Driver::commit(self.db)
      result
    }
  }
}

///|
/// Reset the outermost scope and return any recorded failure.
fn[D] Tx::finish(self : Tx[D]) -> Error? {
  self.depth = 0
  let failure = self.failure
  self.failure = None
  failure
}

///|
/// Roll back, ignoring any rollback error so it does not mask the original
/// failure.
async fn[D : Driver] Tx::rollback_quietly(self : Tx[D]) -> Unit {
  Driver::rollback(self.db) catch {
    _ => ()
  }
}

///|
/// Build and execute the query, returning both the SQL text and the raw rows.
/// `one` uses the SQL text in its error values.
async fn[E : Executor, C, A] Query::fetch(
  self : Query[C, A],
  db : E,
) -> (String, Array[Array[SqlValue]]) {
  let (sql, params) = self.to_sql(dialect=Executor::dialect(db))
  let rows = Executor::query(db, sql, params, columns=self.projection.length())
  (sql, rows)
}

///|
/// Run the query and decode every row.
pub async fn[E : Executor, C, A] Query::run(
  self : Query[C, A],
  db : E,
) -> Array[A] {
  let (_, rows) = self.fetch(db)
  rows.map(row => (self.decode)(row[:]))
}

///|
/// Run the query and decode the single row it must return.
pub async fn[E : Executor, C, A] Query::one(self : Query[C, A], db : E) -> A {
  let (sql, rows) = self.fetch(db)
  match rows {
    [] => raise NotFound(sql~)
    [row] => (self.decode)(row[:])
    _ => raise TooManyRows(sql~, got=rows.length())
  }
}

///|
/// Run the query and decode the first row, if there is one.
pub async fn[E : Executor, C, A] Query::first(self : Query[C, A], db : E) -> A? {
  let (_, rows) = self.fetch(db)
  match rows {
    [] => None
    [row, ..] => Some((self.decode)(row[:]))
  }
}

///|
/// Run the insert, returning how many rows were added.
pub async fn[E : Executor] Insert::run(self : Insert, db : E) -> Int32 {
  let (sql, params) = self.to_sql(dialect=Executor::dialect(db))
  Executor::execute(db, sql, params)
}

///|
/// Run the update, returning how many rows were changed.
pub async fn[E : Executor, C] Update::run(self : Update[C], db : E) -> Int32 {
  let (sql, params) = self.to_sql(dialect=Executor::dialect(db))
  Executor::execute(db, sql, params)
}

///|
/// Run the delete, returning how many rows were removed.
pub async fn[E : Executor, C] Delete::run(self : Delete[C], db : E) -> Int32 {
  let (sql, params) = self.to_sql(dialect=Executor::dialect(db))
  Executor::execute(db, sql, params)
}
