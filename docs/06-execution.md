# 6. Execution

[← Aggregation](05-aggregate.md) · [Repository →](07-repository.md)

Earlier chapters cover query construction, which produces SQL text and an
ordered parameter list independent of any database driver. This chapter covers
running those statements against a database.

## Executor and Driver

```moonbit
pub(open) trait Executor {
  async fn query(Self, String, Array[SqlValue], columns~ : Int) -> Array[Array[SqlValue]] raise DbError
  async fn execute(Self, String, Array[SqlValue]) -> Int raise DbError
  fn dialect(Self) -> Dialect
}

pub(open) trait Driver : Executor {
  async fn begin(Self) -> Unit raise DbError
  async fn commit(Self) -> Unit raise DbError
  async fn rollback(Self) -> Unit raise DbError
}
```

`Executor` provides what a statement needs to run: executing SQL text with
parameters and reporting the target `Dialect`. `Driver` extends `Executor` with
transaction lifecycle methods (`begin`, `commit`, and `rollback`).

Statement runners (`run`, `one`, and `first`) accept any `Executor`. Inside a
transaction, the `Tx` passed to the transaction body implements `Executor` so
statements can run against it while commit and rollback remain managed
automatically.

A driver represents a single connection. If you need connection pooling, manage
it outside the driver.

`columns~` is the expected number of projected columns. The SQLite driver uses
it to determine how many values to read from each row.

### Why the traits are `async`

Of the two SQL client libraries available in MoonBit, one is synchronous and the
other is asynchronous. MoonBit has no polymorphism over asyncness, and an
`async` function can only be called from another `async` function. A synchronous
trait could not wrap the asynchronous client, whereas an asynchronous trait can
wrap both: a synchronous driver can implement an `async` method with an ordinary
`fn`, because a body that never suspends is valid.

Because the traits are `async`, `run`, `one`, `first`, and `transaction` are
also `async`, so callers need an `async fn main` or an `async test`.

Plexus uses the standard library's `moonbitlang/core/async`. The database
drivers and asynchronous tests in this repository target `native`.

## Running statements

```moonbit
pub async fn[E : Executor, C, A] Query::run(Query[C, A], E)   -> Array[A]
pub async fn[E : Executor, C, A] Query::one(Query[C, A], E)   -> A
pub async fn[E : Executor, C, A] Query::first(Query[C, A], E) -> A?

pub async fn[E : Executor]    Insert::run(Insert, E)    -> Int
pub async fn[E : Executor, C] Update::run(Update[C], E) -> Int
pub async fn[E : Executor, C] Delete::run(Delete[C], E) -> Int
```

| Method | Returns | On unexpected row count |
|---|---|---|
| `run` | every row | none |
| `one` | exactly one | `NotFound(sql~)` at zero, `TooManyRows(sql~, got~)` above one |
| `first` | the first, if any | none |
| DML `run` | rows affected | none |

When querying a table mapped to a domain entity, `run` returns domain values:

```moonbit
@plexus.from(orders()).run(db)
// => [Shipped(id=1, items=3, submitted_at="2026-08-01", tracking="ZZ123"),
//     Draft(id=2, items=1)]
```

## Transactions

```moonbit
pub struct Tx[D] {
  db : D
  mut depth : Int        // 0 means nothing is open; the next scope must BEGIN
  mut failure : Error?   // what a nested scope failed with, if one did
}

pub fn[D] Tx::new(D) -> Tx[D]
pub fn[D] Tx::driver(Tx[D]) -> D
pub fn[D] Tx::is_open(Tx[D]) -> Bool

pub async fn[D : Driver, A] transaction(Tx[D], async (Tx[D]) -> A) -> A
```

Instead of using a transaction monad, plexus relies on MoonBit's error effect.
The transaction body is a regular function that can `raise` at any point.

```moonbit
let db = @plexus.Tx::new(driver)

@plexus.transaction(db, conn => {
  let removed = @plexus.delete(orders(), o => o.id.eq(2)).run(conn)
  let added = @plexus.insert(orders(), Submitted(id=2, items=1, submitted_at=at)).run(conn)
  (removed, added)
})
```

`begin`, `commit`, and `rollback` are wrapped in the `transaction` combinator
rather than called individually, so an error raised mid-body cannot leave a
transaction open.

```mermaid
flowchart LR
    B["begin"] --> BODY["body(conn)"]
    BODY -->|"returns"| C["commit"] --> R1["result"]
    BODY -->|"raises"| RB["rollback"] --> R2["re-raise the same error"]
    B -->|"raises"| R3["propagate as is<br/>no rollback"]
```

- Returning normally sends `COMMIT`; raising an error sends `ROLLBACK` and
  re-raises the same error.
- If `rollback` itself fails, the original error is still re-raised so the root
  cause is not lost.
- If `begin` fails, nothing was started, so no `ROLLBACK` is sent.

All three cases are covered by tests (`["BEGIN", "EXEC", "EXEC", "COMMIT"]`,
`["BEGIN", "EXEC", "ROLLBACK"]`, and `[]`).

### Nested transactions with `Tx`

`Tx` wraps a driver together with a depth counter that tracks how many nested
`transaction` scopes are currently active on that connection.

Only the outermost scope sends `BEGIN` and `COMMIT`. Inner scopes run their
bodies directly, so two operations that each bracket their own work can be
combined into a single transaction when called inside an outer scope:

```moonbit
@plexus.transaction(db, _ => {
  tickets.save(a)   // save brackets its own work...
  users.save(b)     // ...but here both join the enclosing transaction
})
// => ["BEGIN", "QUERY", "EXEC", "QUERY", "EXEC", "COMMIT"]
```

When called on its own, `save` is the outermost scope and sends `BEGIN` and
`COMMIT` itself. Because the repository does not need to know whether a
transaction is already open, no transaction handle has to be passed through
domain method arguments.

**Share one `Tx` per connection:** pass the same `Tx` instance to every
repository sharing a connection at wiring time. Creating two separate `Tx`
values over the same connection causes both to send `BEGIN`, which SQLite
rejects.

### Nested failures and rollback-only state

Because there are no savepoints underneath, an inner scope cannot undo its
writes independently. When a nested scope raises an error, it marks the whole
transaction as **rollback-only** and records the cause. If the enclosing scope
catches that error and returns normally, the outermost scope still rolls back
and raises `RollbackOnly(cause~)` instead of committing partial work:

```mermaid
flowchart LR
    N["nested body raises"] --> P["mark rollback-only<br/>keep the cause"] --> U["re-raise"]
    U -->|"the enclosing body catches it<br/>and returns normally"| X["ROLLBACK<br/>raise RollbackOnly(cause~)"]
    U -->|"it propagates"| Y["ROLLBACK<br/>re-raise the same error"]
```

`RollbackOnly` carries the original failure that prevented the commit. The
rollback-only state is scoped to the current transaction, so the next
transaction on the same connection starts clean.

**Do not share a `Tx` across concurrent tasks:** `Tx` tracks nesting depth for
one connection on one call stack, so concurrent tasks should each use their own
connection and `Tx`.

## Error types

```moonbit
pub(all) suberror DbError {
  ConnectionFailed(String)
  QueryFailed(sql~ : String, message~ : String)
  NotFound(sql~ : String)
  TooManyRows(sql~ : String, got~ : Int)
  RollbackOnly(cause~ : Error)
}
```

Plexus separates errors by stage:

- **`DbError`**: connection failures and database execution errors (failed queries, unexpected row counts, rollback-only transactions).
- **[`StatementError`](03-dml.md)**: malformed statements caught during SQL generation before any database call.
- **`DecodeError`**: a stored value from the database that does not match the type declared by the entity.

## Drivers

| Package | Backing library |
|---|---|
| `@fake` (`plexus/driver/fake`) | none (records statements and replays canned rows) |
| `@sqlite` (`plexus/driver/sqlite`) | [`moonbit-community/sqlite3`](https://github.com/moonbit-community/sqlite3.mbt) |
| `@postgres` (`plexus/driver/postgres`) | [`moonbit-community/postgres`](https://github.com/moonbit-community/postgres.mbt) |

```moonbit
@sqlite.with_connection(":memory:", db => {
  let tickets = @plexus.from(TicketRow::table()).run(db)
  ...
})

@postgres.with_connection(
  @postgres.config(host="localhost", user="app", database="plexus"),
  db => {
    let tickets = @plexus.from(TicketRow::table()).run(db)
    ...
  },
)
```

The PostgreSQL `Client` accepts statements while a `ClientExecutor` drives the
wire protocol. `with_connection` starts the executor, waits until the connection
is ready, and closes it when the callback exits.

A driver's main job is translating values on both sides of the wire:

- **Outgoing parameters:** the server reports each placeholder's expected type, so `VInt(Int64)` is encoded at whatever integer width the target column expects.
- **Incoming results:** the row description gives each column's type so the driver can construct the matching `SqlValue` variant. Plexus decoders match on the constructor directly, so guessing a type would silently produce wrong values.
- **Unmodeled PostgreSQL types:** types that plexus does not map directly (such as dates, timestamps, and UUIDs) are rejected by name; cast them in the query instead, for example `submitted_at::text`.

### SQLite value reading and binding

Earlier versions of `moonbit-community/sqlite3` returned whatever type you
requested for a column and provided no public way to check a column's storage
class or detect `NULL`. Reading a `NULL` column as an `Int` returned `0`. To
work around that, plexus previously rewrote SELECT lists as `typeof(e), e` pairs
and decoded them using a driver-declared `RowShape`.

`0.2.0` resolved both limitations with a single type:

```moonbit
pub(all) enum Value { Null; Integer(Int64); Real(Double); Text(String); Blob(Bytes) }
```

`Value` implements both `Bind` and `Column`, so the driver preserves SQLite's
storage class when reading and writing values. The SELECT list now has one
expression per projected column, and `query` uses `columns~` as the row width.

The reported storage class reflects the stored value rather than the column's
declared affinity. A column declared `INTEGER` that contains text reads back as
text.

For parameters, `VNull` is bound directly as `Value::Null` (previously it had to
be left unbound so SQLite would treat it as `NULL`).

### Testing without a database

`@fake.FakeDb` implements `Driver` and `Executor` in memory and logs every
operation it receives.

```moonbit
pub fn FakeDb::new(
  results? : Array[Array[Array[SqlValue]]],  // fed to successive `query` calls
  counts? : Array[Int],                      // fed to successive `execute` calls
  dialect? : Dialect,
) -> FakeDb

pub fn FakeDb::fail(FakeDb, String, after? : Int) -> Unit
```

```moonbit
let db = @fake.FakeDb::new(counts=[1, 1])
let repo = SqlTickets::new(@plexus.Tx::new(db))
repo.save(Open(id=1, subject="printer on fire"))
db.log  // ["BEGIN", "QUERY", "EXEC", "COMMIT"]
```

Reading past the end of `results` or `counts` returns an empty result set or a
row count of zero instead of failing, so tests only need to specify the outputs
they care about. `fail(message, after~)` schedules a one-shot error so a test
can fail a specific write inside a transaction and verify the rollback. `begin`,
`commit`, and `rollback` are neither counted nor failed by `fail`, so a failing
rollback does not obscure the error under test.

---

[← Aggregation](05-aggregate.md) · [Repository →](07-repository.md)
