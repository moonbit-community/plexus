///|
/// A plexus connection backed by `moonbit-community/postgres`.
///
/// Everything plexus asks of a driver — run this text with these parameters,
/// tell me your placeholder syntax, bracket a transaction — the client already
/// does. What this adds is the two translations either side of it: plexus's
/// `SqlValue` to and from PostgreSQL's typed wire, and the client's error
/// vocabulary into plexus's.
pub struct Postgres {
  client : @client.Client
}

///|
/// Wrap an already-connected client.
///
/// Useful when the client comes from somewhere else — a pool, or a connection
/// the caller is also using directly. `with_connection` is the shorter path
/// when plexus is the only user.
pub fn Postgres::new(client : @client.Client) -> Postgres {
  { client, }
}

///|
/// The underlying client, for the things plexus does not model.
pub fn Postgres::client(self : Postgres) -> @client.Client {
  self.client
}

///|
/// A connection configuration with plexus's defaults filled in.
///
/// The client's own `Config::new` asks for an application name and a database
/// up front; both have obvious defaults here, and spelling them out at every
/// call site only obscures the two fields that actually vary.
pub fn config(
  host~ : String,
  user~ : String,
  database~ : String = "",
  password? : String,
  port~ : Int32 = 5432,
  ssl_mode? : @client.SslMode,
  application_name~ : String = "plexus",
) -> @client.Config {
  @client.Config::Config(
    host,
    port~,
    user~,
    database=if database.is_empty() { user } else { database },
    password?,
    ssl_mode?,
    application_name~,
  )
}

///|
/// Connect, run `body` against the connection, and close it again.
///
/// The client sends statements through a `Client`. Its `ClientExecutor`
/// drives the protocol in a background task. Wait for the connection before
/// calling `body` and close it on every exit.
pub async fn[A] with_connection(
  config : @client.Config,
  body : async (Postgres) -> A,
) -> A {
  let mut result = None
  @async.with_task_group(group => {
    let (client, executor) = @client.Client::create(config)
    defer client.close()
    // Startup errors are reported by ready(), and database operation errors
    // are reported by the client methods that were waiting for a result.
    group.spawn_bg(() => executor.run(), no_wait=true, allow_failure=true)
    client.ready() catch {
      e => raise @plexus.ConnectionFailed(Show::to_string(e))
    }
    result = Some(body(Postgres::new(client)))
  })
  result.unwrap()
}

///|
pub impl @plexus.Executor for Postgres with fn query(
  self,
  sql,
  parameters,
  columns~,
) {
  // The row description already says how wide a row is, so the hint plexus
  // passes for bindings that cannot say is not needed here.
  ignore(columns)
  let rows = self.client.query(sql, params=params(parameters)).collect() catch {
      e => raise as_db_error(sql, e)
    }
  rows.map(row => {
    let out = []
    for i in 0..<row.len() {
      out.push(cell(row, i, sql))
    }
    out
  })
}

///|
pub impl @plexus.Executor for Postgres with fn execute(self, sql, parameters) {
  let affected = self.client.execute(sql, params=params(parameters)) catch {
    e => raise as_db_error(sql, e)
  }
  guard affected <= @int.MAX_VALUE.to_uint64() else {
    raise @plexus.QueryFailed(
      sql~,
      message="affected row count exceeds Int range",
    )
  }
  affected.to_int()
}

///|
pub impl @plexus.Executor for Postgres with fn dialect(_self) {
  @plexus.Dialect::Postgres
}

///|
/// Transactions go out as plain statements rather than through the client's
/// own `Transaction` handle.
///
/// The handle is the better API in general — it is a value you cannot forget to
/// finish — but plexus's `transaction` combinator already provides that
/// guarantee one level up, and its `Driver` contract is three independent
/// calls. Sending the statements keeps the driver a translation layer instead
/// of making it hold transaction state of its own.
pub impl @plexus.Driver for Postgres with fn begin(self) {
  self.command("BEGIN")
}

///|
pub impl @plexus.Driver for Postgres with fn commit(self) {
  self.command("COMMIT")
}

///|
pub impl @plexus.Driver for Postgres with fn rollback(self) {
  self.command("ROLLBACK")
}

///|
async fn Postgres::command(
  self : Postgres,
  sql : String,
) -> Unit raise @plexus.DbError {
  self.client.batch_execute(sql) catch {
    e => raise as_db_error(sql, e)
  }
}
