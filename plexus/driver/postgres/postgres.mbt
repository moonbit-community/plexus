///|
/// Plexus driver backed by `moonbit-community/postgres`.
///
/// Translates between `SqlValue` and PostgreSQL's typed wire protocol, and
/// maps client errors into `@plexus.DbError`.
pub struct Postgres {
  client : @client.Client
}

///|
/// Wrap an existing connected `@client.Client` (for example from a pool or
/// shared connection). Use `with_connection` when plexus owns the connection
/// lifecycle.
pub fn Postgres::new(client : @client.Client) -> Postgres {
  { client, }
}

///|
/// Return the underlying `@client.Client`.
pub fn Postgres::client(self : Postgres) -> @client.Client {
  self.client
}

///|
/// Build a `@client.Config` with plexus defaults (`database` defaults to
/// `user`, `application_name` defaults to `"plexus"`).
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
/// Connect to PostgreSQL, run `body`, and close the connection when `body`
/// exits.
///
/// Spawns the client's `ClientExecutor` in a background task and waits for
/// `client.ready()` before invoking `body`.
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
  // PostgreSQL row descriptions include the column count, so `columns` is
  // unused here.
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
/// Implements transactions via plain `BEGIN`, `COMMIT`, and `ROLLBACK`
/// statements.
///
/// Plexus's `transaction` combinator manages transaction lifetime at a higher
/// level, and the `Driver` trait expects three separate methods, so sending
/// statements directly avoids holding transaction handle state in the driver.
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
