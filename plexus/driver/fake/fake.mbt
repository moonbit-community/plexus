///|
/// In-memory test driver that records executed statements and replays scripted
/// results.
///
/// Exercises SQL generation, parameter ordering, row decoding, and transaction
/// bracketing without a real database. It does not interpret SQL; it returns
/// the scripted results in order.
///
/// Repositories written against `@plexus.Driver` can also use `FakeDb` for
/// unit tests.
pub struct FakeDb {
  /// What the driver was asked to do, in order.
  log : Array[String]
  /// The statements themselves, with their bound parameters.
  stmts : Array[(String, Array[@plexus.SqlValue])]
  /// Result sets returned by successive `query` calls.
  mut results : Array[Array[Array[@plexus.SqlValue]]]
  /// Row counts returned by successive `execute` calls.
  mut counts : Array[Int32]
  /// How many statements to let through before failing, and with what.
  mut fail_in : Int32?
  mut fail_message : String
  /// Which placeholder syntax the recorded SQL is built with.
  dialect : @plexus.Dialect
}

///|
/// Create a fake connection with optional scripted `results` for `query` and
/// `counts` for `execute`.
///
/// Each call consumes one entry; once exhausted, `query` returns `[]` and
/// `execute` returns `0`.
pub fn FakeDb::new(
  results~ : Array[Array[Array[@plexus.SqlValue]]] = [],
  counts~ : Array[Int32] = [],
  dialect~ : @plexus.Dialect = Sqlite,
) -> FakeDb {
  {
    log: [],
    stmts: [],
    results,
    counts,
    fail_in: None,
    fail_message: "",
    dialect,
  }
}

///|
/// Configure a statement to fail with `message` after `after` succeeding
/// statements.
///
/// The failure triggers once and then clears. `begin`, `commit`, and
/// `rollback` are not counted and do not trigger the failure so rollback
/// behavior can be tested cleanly.
pub fn FakeDb::fail(
  self : FakeDb,
  message : String,
  after~ : Int32 = 0,
) -> Unit {
  self.fail_in = Some(after)
  self.fail_message = message
}

///|
/// Trigger the armed failure if its countdown has reached zero.
fn FakeDb::check(self : FakeDb, sql : String) -> Unit raise @plexus.DbError {
  match self.fail_in {
    None => ()
    Some(0) => {
      self.fail_in = None
      raise @plexus.QueryFailed(sql~, message=self.fail_message)
    }
    Some(n) => self.fail_in = Some(n - 1)
  }
}

///|
/// Normalize a SQL statement onto a single line for readable test logs.
fn one_line(sql : String) -> String {
  let parts = sql.split("\n").map(s => s.trim().to_owned()).to_array()
  let buf = StringBuilder()
  for i, p in parts {
    if i > 0 {
      buf.write_string(" ")
    }
    buf.write_string(p)
  }
  buf.to_string()
}

///|
pub impl @plexus.Executor for FakeDb with fn query(self, sql, params, columns~) {
  ignore(columns)
  self.check(sql)
  self.log.push("QUERY")
  self.stmts.push((one_line(sql), params))
  if self.results.is_empty() {
    []
  } else {
    let head = self.results[0]
    self.results = self.results[1:].to_owned()
    head
  }
}

///|
pub impl @plexus.Executor for FakeDb with fn execute(self, sql, params) {
  self.check(sql)
  self.log.push("EXEC")
  self.stmts.push((one_line(sql), params))
  if self.counts.is_empty() {
    0
  } else {
    let head = self.counts[0]
    self.counts = self.counts[1:].to_owned()
    head
  }
}

///|
pub impl @plexus.Executor for FakeDb with fn dialect(self) {
  self.dialect
}

///|
pub impl @plexus.Driver for FakeDb with fn begin(self) {
  self.log.push("BEGIN")
}

///|
pub impl @plexus.Driver for FakeDb with fn commit(self) {
  self.log.push("COMMIT")
}

///|
pub impl @plexus.Driver for FakeDb with fn rollback(self) {
  self.log.push("ROLLBACK")
}
