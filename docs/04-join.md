# 4. JOIN

[← DML](03-dml.md) · [Aggregation →](05-aggregate.md)

Joining widens a query's `Cols` parameter so that subsequent filters,
projections, and ordering clauses have access to both tables' column handles.

## The types

```moonbit
pub fn[C1, C2, R2, A] Query::join(
  Query[C1, A], Table[C2, R2], (C1, C2) -> Expr[Bool],
) -> Query[(C1, C2), A]

pub fn[C1, C2, R2, A] Query::left_join(
  Query[C1, A], Table[C2, R2], (C1, C2) -> Expr[Bool],
) -> Query[(C1, Nullable[C2, R2]), A]
```

Notice that **`A` stays unchanged**. A join adds a table to the `FROM` clause
without changing the projection or decoded result type.

### A worked example

Both examples in this chapter read against these two tables.

`users`:

| id | name | age | deleted_at |
|---:|------|----:|------------|
| 1 | alice | 30 | *NULL* |
| 2 | bob | 17 | *NULL* |
| 3 | carol | 42 | *NULL* |

`posts`:

| id | author_id | title |
|---:|----------:|-------|
| 10 | 1 | hello |
| 11 | 1 | draft |
| 12 | 3 | notes |

`bob` has no posts, which is where inner joins and left joins differ.

```moonbit
@plexus.from(User::table())
|> @plexus.Query::join(Post::table(), (u, p) => u.id.eq_col(p.author_id))
|> @plexus.Query::filter(c => c.0.age.gte(18) & c.1.title.ne("draft"))
|> @plexus.Query::map(c => @plexus.sel2(c.0.name, c.1.title))
|> @plexus.Query::order_by(c => [c.1.id.desc()])
```

```sql
SELECT u."name", p."title"
  FROM "users" AS u
  JOIN "posts" AS p ON u."id" = p."author_id"
 WHERE u."age" >= ? AND p."title" <> ?
 ORDER BY p."id" DESC
-- parameters: [18, "draft"]
```

**Result (`Array[(String, String)]`):**

| name | title |
|------|-------|
| carol | notes |
| alice | hello |

The join produces three rows (alice/hello, alice/draft, and carol/notes), and
the filter removes alice/draft. Because this is an inner join, `bob` is omitted
completely. `ORDER BY p."id" DESC` places carol before alice.

## Working with joined column tuples

Like Acadia's joins (`intersect : … -> Rows (a, b)`), plexus represents joined
column handles as tuples. Unlike Elm, MoonBit does not support tuple
destructuring directly in lambda parameters (`\((a, b), c) -> …`), so plexus
provides `split2` and `map_cols` to keep `.0.0` indexing out of your query code.

### Two tables: `split2`

```moonbit
pub fn[A, B, R] split2((A, B) -> R) -> ((A, B)) -> R
```

It turns a function of two named arguments into the single-argument function the
combinators expect.

```moonbit
|> @plexus.Query::filter(@plexus.split2((u, p) => u.age.gte(18) & p.title.ne("draft")))
|> @plexus.Query::map(@plexus.split2((_u, p) => @plexus.sel(p.title)))
```

The helper intentionally stops at two tables. Once three or more tables are
involved, positional `_` placeholders become hard to read, and a named struct
works better.

### Three or more tables: `map_cols`

```moonbit
pub fn[C, D, A] Query::map_cols(Query[C, A], (C) -> D) -> Query[D, A]
```

Chained joins nest tuples to the left, as `((C1, C2), C3)`. Instead of repeating
nested tuple indexing at every step, call `map_cols` once to pack the handles
into a named struct or flat tuple. This only changes the handle type and leaves
the generated SQL untouched.

```moonbit
pub struct TicketJoin {
  ticket     : TicketCols
  assignment : @plexus.Nullable[AssignmentCols, AssignmentRow]
  closure    : @plexus.Nullable[ClosureCols, ClosureRow]
}

|> @plexus.Query::map_cols(c => { ticket: c.0.0, assignment: c.0.1, closure: c.1 })
|> @plexus.Query::filter(j => j.ticket.id.eq(id))
```

The tuple indexing is confined to that one `map_cols` call, and later
combinators can use field names like `j.assignment`.

If you prefer not to define a struct, a `typealias` can still simplify the type
signature:

```moonbit
pub typealias ((UserCols, PostCols), TagCols) as UserPostTag
```

## LEFT JOIN and `Nullable`

```moonbit
type Nullable[C, R]                                     // abstract: no exposed representation

pub fn[C, R, T] Nullable::col(Nullable[C, R], (C) -> Column[T]) -> Column[T?]
pub fn[C, R]    Nullable::row(Nullable[C, R])                   -> Selection[R?]
```

A left join wraps the right-hand table in `Nullable[C, R]`. Because `Nullable`
is opaque, you cannot extract a non-nullable `Column[T]` from it by mistake.
There are two ways to read from it:

```moonbit
c.1.col(p => p.title)   // Column[String?]   -- when you want one column
c.1.row()               // Selection[Post?]  -- when you want the whole row
```

`row()` usually matches the semantics of an outer join better than projecting
individual nullable columns. Rather than treating each column as independently
nullable, it models the joined row as either present (`Some`, with all fields
keeping their declared types) or absent (`None`).

```moonbit
@plexus.from(User::table())
|> @plexus.Query::left_join(Post::table(), (u, p) => u.id.eq_col(p.author_id))
|> @plexus.Query::map(c => @plexus.sel(c.0.name).zip(c.1.row()))
```

```sql
SELECT u."name", p."id", p."title"
  FROM "users" AS u
  LEFT JOIN "posts" AS p ON u."id" = p."author_id"
```

`row()` expands to the joined table's whole projection, which is why the SELECT
list has three columns for a two-part result.

**Result (`Array[(String, Post?)]`):**

| name | `Post?` |
|------|---------|
| alice | `Some({ id: 10, title: "hello" })` |
| alice | `Some({ id: 11, title: "draft" })` |
| bob | `None` |
| carol | `Some({ id: 12, title: "notes" })` |

Unlike the inner join, the left join keeps `bob` with `None` on the right, and
the `Post?` type forces callers to handle the missing row.

**Note:** the `ON` condition receives the joined table's raw columns rather than
`Nullable`, because SQL evaluates the join predicate before outer-join null
padding. The `Nullable` wrapper applies to everything after the join.

### How "no match" is detected

`Selection::optional` treats the right-hand row as absent when every column in
its projection is `NULL`. This works reliably only when the projection includes
at least one column that is `NOT NULL` in the database—`Table::all` does not
guarantee this on its own. If every projected column can be `NULL`, a real
matched row whose values are all `NULL` will also be decoded as `None`.

When you want to check a specific column instead of scanning the whole
projection, use `Selection::optional_on` with a reliable non-nullable
discriminator column (such as a primary key):

```moonbit
pub fn[Out] Selection::optional_on(Selection[Out], key~ : Int) -> Selection[Out?]
```

`key` indexes into that projection's own columns, counting from zero.

### Filtering for unmatched rows

Accessing a column through `Nullable::col` produces a `Column[T?]`, which you
can test with `is_none()` to find unmatched rows:

```moonbit
|> @plexus.Query::filter(j => j.assignment.col(a => a.ticket_id).is_none())
// -> WHERE ta."ticket_id" IS NULL
```

## Aliases

Every table in a query must have a distinct alias so column references like
`u."id"` stay unambiguous. If two tables share an alias, `Query::to_sql` raises
`DuplicateAlias(tbl~)`.

Because aliases are fixed per table (`#plexus.table(alias="u")`) rather than
assigned per query, self-joins are not supported yet. See
[design notes](09-design.md) for background.

---

[← DML](03-dml.md) · [Aggregation →](05-aggregate.md)
