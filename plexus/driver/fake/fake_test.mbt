///|
/// The execution layer's own test fixture: a table small enough to read, with
/// one nullable column so `IS NULL` has something to bind against.
struct UserCols {
  id : @plexus.Column[Int32]
  name : @plexus.Column[String]
  age : @plexus.Column[Int32]
}

///|
#derive(Debug, Eq)
struct User {
  id : Int32
  name : String
}

///|
fn users() -> @plexus.Table[UserCols, User] {
  let cols : UserCols = {
    id: @plexus.Column::new(tbl="u", name="id"),
    name: @plexus.Column::new(tbl="u", name="name"),
    age: @plexus.Column::new(tbl="u", name="age"),
  }
  @plexus.Table::new(
    table_name="users",
    tbl="u",
    cols~,
    all=@plexus.sel2(cols.id, cols.name).into2((id, name) => User::{ id, name, }),
    write=@plexus.Binding::new(["id", "name"], u => {
      [
        @plexus.SqlEncode::to_sql_value(u.id),
        @plexus.SqlEncode::to_sql_value(u.name),
      ]
    }),
  )
}

///|
async test "a query runs, decodes and returns every row" {
  let db = @fake.FakeDb::new(results=[
    [
      [@plexus.VInt(1), @plexus.VText("alice")],
      [@plexus.VInt(2), @plexus.VText("bob")],
    ],
  ])
  let rows = (@plexus.from(users())
  |> @plexus.Query::map(u => @plexus.sel2(u.id, u.name))).run(db)
  debug_inspect(
    rows,
    content=(
      #|[(1, "alice"), (2, "bob")]
    ),
  )
  debug_inspect(
    db.stmts,
    content=(
      #|[("SELECT u.\"id\", u.\"name\" FROM \"users\" AS u", [])]
    ),
  )
}

///|
async test "one requires exactly one row" {
  let q = @plexus.from(users())
    |> @plexus.Query::filter(u => u.id.eq(1))
    |> @plexus.Query::map(u => @plexus.sel(u.name))
  debug_inspect(
    q.one(@fake.FakeDb::new(results=[[[@plexus.VText("alice")]]])),
    content=(
      #|"alice"
    ),
  )
  try {
    let _ = q.one(@fake.FakeDb::new(results=[[]]))
    fail("expected NotFound")
  } catch {
    e =>
      debug_inspect(
        e,
        content=(
          #|NotFound(sql="SELECT u.\"name\"\n  FROM \"users\" AS u\n WHERE u.\"id\" = ?")
        ),
      )
  }
  try {
    let _ = q.one(
      @fake.FakeDb::new(results=[[[@plexus.VText("a")], [@plexus.VText("b")]]]),
    )
    fail("expected TooManyRows")
  } catch {
    e =>
      debug_inspect(
        e,
        content=(
          #|TooManyRows(
          #|  sql="SELECT u.\"name\"\n  FROM \"users\" AS u\n WHERE u.\"id\" = ?",
          #|  got=2,
          #|)
        ),
      )
  }
}

///|
async test "first tolerates an empty result" {
  let q = @plexus.from(users()) |> @plexus.Query::map(u => @plexus.sel(u.name))
  debug_inspect(q.first(@fake.FakeDb::new(results=[[]])), content="None")
  debug_inspect(
    q.first(@fake.FakeDb::new(results=[[[@plexus.VText("alice")]]])),
    content=(
      #|Some("alice")
    ),
  )
}

///|
async test "dml returns the affected row count" {
  let db = @fake.FakeDb::new(counts=[1, 3])
  inspect(
    @plexus.insert(users(), User::{ id: 1, name: "alice", }).run(db),
    content="1",
  )
  inspect(@plexus.delete(users(), u => u.age.lt(18)).run(db), content="3")
  debug_inspect(
    db.stmts,
    content=(
      #|[
      #|  (
      #|    "INSERT INTO \"users\" (\"id\", \"name\") VALUES (?, ?)",
      #|    [VInt(1), VText("alice")],
      #|  ),
      #|  ("DELETE FROM \"users\" AS u WHERE u.\"age\" < ?", [VInt(18)]),
      #|]
    ),
  )
}

///|
/// The dialect is the driver's to declare, and it is what decides the
/// placeholder syntax, so the same statement built against a Postgres fake
/// comes out numbered.
async test "the driver's dialect picks the placeholder syntax" {
  let db = @fake.FakeDb::new(counts=[1], dialect=Postgres)
  inspect(
    @plexus.insert(users(), User::{ id: 1, name: "alice", }).run(db),
    content="1",
  )
  debug_inspect(
    db.stmts,
    content=(
      #|[
      #|  (
      #|    "INSERT INTO \"users\" (\"id\", \"name\") VALUES ($1, $2)",
      #|    [VInt(1), VText("alice")],
      #|  ),
      #|]
    ),
  )
}

///|
async test "a transaction commits when the body returns" {
  let db = @fake.FakeDb::new(counts=[1, 1])
  let moved = @plexus.transaction(@plexus.Tx::new(db), conn => {
    let removed = @plexus.delete(users(), u => u.id.eq(2)).run(conn)
    let added = @plexus.insert(users(), User::{ id: 2, name: "bob", }).run(conn)
    removed + added
  })
  inspect(moved, content="2")
  debug_inspect(
    db.log,
    content=(
      #|["BEGIN", "EXEC", "EXEC", "COMMIT"]
    ),
  )
}

///|
async test "a transaction rolls back and re-raises when the body fails" {
  let db = @fake.FakeDb::new(counts=[1])
  try {
    let _ : Unit = @plexus.transaction(@plexus.Tx::new(db), conn => {
      let _ = @plexus.delete(users(), u => u.id.eq(2)).run(conn)
      // Something the caller decides is fatal, half way through.
      raise @plexus.DecodeError::Malformed("business rule violated")
    })
    fail("expected the body's error to propagate")
  } catch {
    e =>
      debug_inspect(
        e,
        content=(
          #|Malformed("business rule violated")
        ),
      )
  }
  debug_inspect(
    db.log,
    content=(
      #|["BEGIN", "EXEC", "ROLLBACK"]
    ),
  )
}

///|
async test "a driver failure inside a transaction also rolls back" {
  let db = @fake.FakeDb::new(counts=[1])
  db.fail("disk full")
  try {
    let _ : Int32 = @plexus.transaction(@plexus.Tx::new(db), conn => {
      @plexus.insert(users(), User::{ id: 1, name: "alice", }).run(conn)
    })
    fail("expected the driver error to propagate")
  } catch {
    e =>
      debug_inspect(
        e,
        content=(
          #|QueryFailed(
          #|  sql="INSERT INTO \"users\" (\"id\", \"name\")\n VALUES (?, ?)",
          #|  message="disk full",
          #|)
        ),
      )
  }
  debug_inspect(
    db.log,
    content=(
      #|["BEGIN", "ROLLBACK"]
    ),
  )
}

///|
/// The point of `Tx`: an inner scope joins the transaction that is already
/// open instead of asking the database to `BEGIN` twice. Two writes that each
/// insist on being atomic end up in one transaction when something wraps them.
async test "a nested transaction joins the enclosing one" {
  let db = @fake.FakeDb::new(counts=[1, 1])
  let tx = @plexus.Tx::new(db)
  @plexus.transaction(tx, _ => {
    // Each of these stands for a repository method that brackets its own work.
    @plexus.transaction(tx, conn => {
      @plexus.insert(users(), User::{ id: 1, name: "alice", }).run(conn)
      |> ignore
    })
    @plexus.transaction(tx, conn => {
      @plexus.insert(users(), User::{ id: 2, name: "bob", }).run(conn) |> ignore
    })
  })
  debug_inspect(
    db.log,
    content=(
      #|["BEGIN", "EXEC", "EXEC", "COMMIT"]
    ),
  )
}

///|
/// Run on its own, the very same scope is the outermost one and brackets
/// itself. A repository does not have to know which case it is in.
async test "an unnested transaction brackets itself" {
  let db = @fake.FakeDb::new(counts=[1])
  let tx = @plexus.Tx::new(db)
  @plexus.transaction(tx, conn => {
    @plexus.insert(users(), User::{ id: 1, name: "alice", }).run(conn) |> ignore
  })
  debug_inspect(
    db.log,
    content=(
      #|["BEGIN", "EXEC", "COMMIT"]
    ),
  )
  // And the `Tx` is back where it started, ready for the next one.
  inspect(tx.is_open(), content="false")
}

///|
/// A failure inside a nested scope propagates like any other, and the
/// outermost scope is still the only one that rolls back.
async test "a nested failure rolls the whole transaction back once" {
  let db = @fake.FakeDb::new(counts=[1])
  let tx = @plexus.Tx::new(db)
  try {
    let _ : Unit = @plexus.transaction(tx, _ => {
      @plexus.transaction(tx, conn => {
        @plexus.insert(users(), User::{ id: 1, name: "alice", }).run(conn)
        |> ignore
      })
      @plexus.transaction(tx, _ => {
        raise @plexus.DecodeError::Malformed("bad row")
      })
    })
    fail("expected the nested failure to propagate")
  } catch {
    e =>
      debug_inspect(
        e,
        content=(
          #|Malformed("bad row")
        ),
      )
  }
  debug_inspect(
    db.log,
    content=(
      #|["BEGIN", "EXEC", "ROLLBACK"]
    ),
  )
}

///|
/// Catching a nested scope's failure does not rescue it. Without a savepoint
/// there is no way to undo only that scope's writes, so the transaction is
/// rollback-only from then on and the outermost scope refuses to commit —
/// reporting the failure that made it impossible rather than the swallowing.
async test "swallowing a nested failure still forbids the commit" {
  let db = @fake.FakeDb::new(counts=[1])
  let tx = @plexus.Tx::new(db)
  try {
    let _ : Unit = @plexus.transaction(tx, conn => {
      @plexus.insert(users(), User::{ id: 1, name: "alice", }).run(conn)
      |> ignore
      @plexus.transaction(tx, _ => {
        raise @plexus.DecodeError::Malformed("bad row")
      }) catch {
        // "It is fine, carry on" — which it is not.
        _ => ()
      }
    })
    fail("expected the commit to be refused")
  } catch {
    e =>
      debug_inspect(
        e,
        content=(
          #|RollbackOnly(cause=Malformed("bad row"))
        ),
      )
  }
  debug_inspect(
    db.log,
    content=(
      #|["BEGIN", "EXEC", "ROLLBACK"]
    ),
  )
  // The poison is scoped to the transaction that was poisoned, not to the
  // connection: the next transaction starts clean.
  @plexus.transaction(tx, conn => {
    @plexus.insert(users(), User::{ id: 2, name: "bob", }).run(conn) |> ignore
  })
  debug_inspect(
    db.log,
    content=(
      #|["BEGIN", "EXEC", "ROLLBACK", "BEGIN", "EXEC", "COMMIT"]
    ),
  )
}

///|
/// If BEGIN itself fails there is no transaction to undo, so no ROLLBACK is
/// sent. Pinning this keeps a later refactor from "helpfully" adding one.
async test "a failed begin does not roll back" {
  let db = FailingBegin::{ log: [], }
  try {
    let _ : Int32 = @plexus.transaction(@plexus.Tx::new(db), conn => {
      @plexus.insert(users(), User::{ id: 1, name: "alice", }).run(conn)
    })
    fail("expected the begin error to propagate")
  } catch {
    e =>
      debug_inspect(
        e,
        content=(
          #|ConnectionFailed("no connection")
        ),
      )
  }
  debug_inspect(
    db.log,
    content=(
      #|[]
    ),
  )
}

///|
struct FailingBegin {
  log : Array[String]
}

///|
impl @plexus.Executor for FailingBegin with fn query(
  _self,
  _sql,
  _params,
  columns~,
) {
  ignore(columns)
  []
}

///|
impl @plexus.Executor for FailingBegin with fn execute(self, _sql, _params) {
  self.log.push("EXEC")
  0
}

///|
impl @plexus.Executor for FailingBegin with fn dialect(_self) {
  @plexus.Dialect::Sqlite
}

///|
impl @plexus.Driver for FailingBegin with fn begin(_self) {
  raise @plexus.ConnectionFailed("no connection")
}

///|
impl @plexus.Driver for FailingBegin with fn commit(self) {
  self.log.push("COMMIT")
}

///|
impl @plexus.Driver for FailingBegin with fn rollback(self) {
  self.log.push("ROLLBACK")
}

///|
/// A whole-table summary is exactly one row, so `one` is the natural way to
/// run it. A grouped query is many rows, so `run` is.
async test "summaries run through the execution layer" {
  let total = (@plexus.from(users())
  |> @plexus.Query::reduce(_ => @plexus.count())).one(
    @fake.FakeDb::new(results=[[[@plexus.VInt(7)]]]),
  )
  inspect(total, content="7")
  let per_name = (@plexus.from(users())
  |> @plexus.Query::group_by(u => u.name, _ => @plexus.count())).run(
    @fake.FakeDb::new(results=[
      [
        [@plexus.VText("alice"), @plexus.VInt(2)],
        [@plexus.VText("bob"), @plexus.VInt(1)],
      ],
    ]),
  )
  debug_inspect(
    per_name,
    content=(
      #|[("alice", 2), ("bob", 1)]
    ),
  )
}
