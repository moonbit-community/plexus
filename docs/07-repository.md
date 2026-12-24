# 7. The Repository pattern

[← Execution](06-execution.md) · [Schema →](08-schema.md)

plexus does not provide a built-in repository abstraction. Repositories are
ordinary application code; this chapter shows how to structure them on top of
plexus.

> The code here illustrates the repository pattern. For the two entities in
> `e2etests/annotated_schema`, see the [design notes](09-design.md).

## Defining a repository trait and adapter

Because MoonBit trait methods cannot introduce their own type parameters, you
cannot define a generic `Repository[T, ID]` trait. Instead, define one trait per
aggregate using domain-specific methods such as `unassigned`:

```moonbit
// Port: the domain's vocabulary. No dependency on plexus.
pub(open) trait TicketRepository {
  async fn find(Self, Int) -> Ticket?
  async fn save(Self, Ticket) -> Unit
  async fn unassigned(Self) -> Array[Ticket]
}

// Adapter: generic over the driver, holding a Tx over one as its connection.
struct SqlTickets[D] {
  db : @plexus.Tx[D]
}

pub fn[D] SqlTickets::new(db : @plexus.Tx[D]) -> SqlTickets[D] {
  { db, }
}

pub impl[D : @plexus.Driver] TicketRepository for SqlTickets[D] with fn find(self, id) {
  (ticket_query() |> @plexus.Query::filter(j => j.ticket.id.eq(id))).first(self.db)
}
```

**The `impl` must be marked `pub`.** Without it, callers outside the package
receive a `"no impl is defined"` error.

Store `Tx[D]` rather than `D` on the adapter so `save` can bracket its own
transaction without knowing whether a caller has already opened one (see
[chapter 6](06-execution.md)).

## Aggregates across multiple tables

Consider an aggregate split across phase tables: one table holds the entity's
invariant fields, and each subsequent table stores the facts established in that
phase. Every column is `NOT NULL`, and the foreign-key chain enforces phase
order.

```
tickets(id, subject)
ticket_assignments(ticket_id -> tickets.id, assignee)
ticket_closures(ticket_id -> ticket_assignments.ticket_id, resolution)
```

`find` loads the aggregate in a single query with two left joins:

```moonbit
pub struct TicketJoin {
  ticket     : TicketCols
  assignment : @plexus.Nullable[AssignmentCols, AssignmentRow]
  closure    : @plexus.Nullable[ClosureCols, ClosureRow]
}

pub fn ticket_query() -> @plexus.Query[TicketJoin, Ticket] {
  @plexus.from(TicketRow::table())
  |> @plexus.Query::left_join(AssignmentRow::table(), (t, a) => t.id.eq_col(a.ticket_id))
  |> @plexus.Query::left_join(ClosureRow::table(), (c, cl) => c.0.id.eq_col(cl.ticket_id))
  |> @plexus.Query::map_cols(c => { ticket: c.0.0, assignment: c.0.1, closure: c.1 })
  |> @plexus.Query::map(j => TicketRow::all(j.ticket)
    .zip(j.assignment.row())
    .zip(j.closure.row())
    .map(assemble))
}
```

`map_cols` keeps the tuple nesting in one place, so downstream code reads
`j.assignment` instead of `c.0.1`.

Which phase rows are present determines the ticket's state, with no
discriminator column required:

```moonbit
fn assemble(
  parts : ((TicketRow, AssignmentRow?), ClosureRow?),
) -> Ticket raise @plexus.DecodeError {
  let ((base, assignment), closure) = parts
  match (assignment, closure) {
    (None, None) => Open(id=base.id, subject=base.subject)
    (Some(a), None) => Assigned(id=base.id, subject=base.subject, assignee=a.assignee)
    (Some(a), Some(c)) =>
      Closed(id=base.id, subject=base.subject, assignee=a.assignee, resolution=c.resolution)
    // The FK chain makes a closure without an assignment impossible in the
    // database. The type cannot say so, hence the branch.
    (None, Some(_)) => raise @plexus.Malformed("ticket \{base.id}: closed but never assigned")
  }
}
```

| Rows returned | Aggregate rebuilt |
|---|---|
| base only | `Open(id=1, subject="printer on fire")` |
| base + assignment | `Assigned(..., assignee="dana")` |
| all three | `Closed(..., resolution="unplugged it")` |

You can also query by the absence of a phase row, for example to find unassigned
tickets:

```moonbit
|> @plexus.Query::filter(j => j.assignment.col(a => a.ticket_id).is_none())
// -> WHERE ta."ticket_id" IS NULL
```

## Saving aggregates

Because phase rows represent immutable facts, saving is additive: read the
current state and insert only the missing rows.

```moonbit
pub impl[D : @plexus.Driver] TicketRepository for SqlTickets[D] with fn save(self, ticket) {
  @plexus.transaction(self.db, conn => {
    let id = ticket.id()
    let before = self.find(id)
    if before is None {
      @plexus.insert(TicketRow::table(), { id, subject: ticket.subject() }).run(conn) |> ignore
    }
    let recorded_assignee = match before { Some(t) => t.assignee(); None => None }
    if ticket.assignee() is Some(assignee) && recorded_assignee is None {
      @plexus.insert(AssignmentRow::table(), { ticket_id: id, assignee }).run(conn) |> ignore
    }
    let recorded_resolution = match before { Some(t) => t.resolution(); None => None }
    if ticket.resolution() is Some(resolution) && recorded_resolution is None {
      @plexus.insert(ClosureRow::table(), { ticket_id: id, resolution }).run(conn) |> ignore
    }
  })
}
```

| Operation | Statements issued |
|---|---|
| save a new `Open` | `INSERT INTO "tickets" ("id", "subject")` |
| `Open` to `Assigned` | `INSERT INTO "ticket_assignments" ("ticket_id", "assignee")` |
| failure part way | `["BEGIN", "QUERY", "EXEC", "ROLLBACK"]` |

The base row is never rewritten. Mapping between an aggregate's state
transitions and its underlying tables depends on domain rules, so `save` is
written by hand rather than generated.

## Wiring repositories together

```moonbit
let db = @plexus.Tx::new(@sqlite.Sqlite::open("app.db"))
let tickets = SqlTickets::new(db)
let users = SqlUsers::new(db)

@plexus.transaction(db, _ => {
  tickets.save(a)
  users.save(b)
})   // one BEGIN, one COMMIT
```

**Share one `Tx` per connection:** both repositories share one `Tx` and
therefore one nesting counter. Giving two repositories separate `Tx` values
over the same connection causes them to send `BEGIN` twice, which SQLite
rejects. Nothing needs to be recreated inside the transaction; the same
repository instances work inside and outside transaction blocks.

## Testing

Because the adapter is generic over `D : @plexus.Driver`, unit tests can pass
`FakeDb` directly without setting up a database or fixtures and assert on the
logged statements:

```moonbit
let db = @fake.FakeDb::new(counts=[1, 1])
let repo = SqlTickets::new(@plexus.Tx::new(db))
repo.save(Open(id=1, subject="printer on fire"))
db.log  // ["BEGIN", "QUERY", "EXEC", "COMMIT"]
```

---

[← Execution](06-execution.md) · [Schema →](08-schema.md)
