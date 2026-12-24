# 2. Queries

[← Table](01-table.md) · [DML →](03-dml.md)

A `Query` is an **immutable value**; constructing one does not touch the
database. You can call `to_sql` to inspect the generated SQL text and
parameters, or execute the query directly with `run`, `one`, or `first`
([chapter 6](06-execution.md))—no manual `to_sql` call is needed beforehand.

## The type

```moonbit
pub struct Query[Cols, A] {
  source      : String
  source_tbl  : String
  joins       : Array[Join]
  cols        : Cols
  projection  : Array[RawExpr]
  wheres      : Array[RawExpr]
  group       : Array[RawExpr]
  order       : Array[OrderKey]
  limit_n     : Int?
  decode      : (Row) -> A raise DecodeError
}
```

The type takes two parameters:

- `Cols` is the type of the column handles currently in scope. It starts as a
  single table's `Cols` struct and becomes a tuple as joins are added.
- `A` is the decoded row type. It starts as the table's entity type and changes
  when you call `map`, `reduce`, or `group_by`.

Every combinator returns a new `Query`; nothing is mutated in place.

## The combinators

```moonbit
pub fn[C, R] from(Table[C, R]) -> Query[C, R]

pub fn[C, A]       Query::filter(Query[C, A], (C) -> Expr[Bool])      -> Query[C, A]
pub fn[C, A]       Query::order_by(Query[C, A], (C) -> Array[OrderKey]) -> Query[C, A]
pub fn[C, A]       Query::limit(Query[C, A], Int)                     -> Query[C, A]
pub fn[C, R, O]    Query::map(Query[C, R], (C) -> Selection[O])       -> Query[C, O]
pub fn[C, D, A]    Query::map_cols(Query[C, A], (C) -> D)             -> Query[D, A]
```

Callback-based combinators like `filter` receive the column handles currently in
scope, and `join` widens `C` as tables are added. (`limit` takes an `Int`
directly.) A closure can still capture a `Column` from an outer scope, so make
sure any table you reference is in the query.

| Combinator | Changes | Leaves alone |
|---|---|---|
| `filter` | `wheres` (accumulates, ANDed) | everything else |
| `order_by` | `order` (replaces; the last call wins) | everything else |
| `limit` | `limit_n` | everything else |
| `map` | `projection`, `decode`, and so `A` | `cols`, and so `C` |
| `map_cols` | `cols`, and so `C` | the SQL built so far |
| `join` / `left_join` | `joins`, `cols` | `projection`, `decode` |
| `reduce` / `group_by` | `projection`, `group`, `decode` | `cols` |

**Note the difference between `map` and `map_cols`**: `map` changes the result
projection and decoded type `A`, while `map_cols` only reshapes the column
handles `C` without altering the generated SQL. See [chapter 4](04-join.md) for
how `map_cols` helps with multi-table joins.

### A worked example

The examples in this section use this table:

`users`:

| id | name | age | deleted_at |
|---:|------|----:|------------|
| 1 | alice | 30 | *NULL* |
| 2 | bob | 17 | *NULL* |
| 3 | carol | 42 | *NULL* |
| 4 | dave | 25 | 2026-01-09 |

```moonbit
@plexus.from(User::table())
|> @plexus.Query::filter(u => u.age.gte(18) & u.deleted_at.is_none())
|> @plexus.Query::map(u => @plexus.sel(u.name))
|> @plexus.Query::order_by(u => [u.name.asc()])
|> @plexus.Query::limit(20)
```

```sql
SELECT u."name"
  FROM "users" AS u
 WHERE u."age" >= ? AND u."deleted_at" IS NULL
 ORDER BY u."name" ASC
 LIMIT ?
-- parameters: [18, 20]
```

**Result (`Array[String]`):**

| name |
|------|
| alice |
| carol |

The filter excludes `bob` (`age >= 18`) and `dave` (`deleted_at IS NULL`).
Because `map` projects a single column, the query's result type `A` changes from
`User` to `String`. Removing the `map` call returns `Array[User]` with all
columns.

## The expression language

```moonbit
pub struct Column[T] { tbl : String; name : String }
pub struct Expr[T](RawExpr)
```

Both types carry a phantom type parameter `T`. It has no runtime representation
in SQL; it ensures that mismatched comparisons like `u.age.eq("eighteen")` fail
at compile time.

Comparison methods are defined directly on `Column[T]`, since columns are the
most common left-hand side. Call `Column::expr()` to lift a column into an
`Expr[T]` when you need a more general expression.

| On `Column[T]` and `Expr[T]` | SQL | Requires |
|---|---|---|
| `eq(v)` / `ne(v)` | `= ?` / `<> ?` | `T : SqlEncode` |
| `gt(v)` / `gte(v)` / `lt(v)` / `lte(v)` | `> ?` etc. | `T : SqlEncode + SqlOrd` |
| `eq_col(other)` | `a."x" = b."y"` | (none) |
| `in_([v, ..])` | `IN (?, ?)` | `T : SqlEncode` |
| `is_none()` / `is_some()` | `IS NULL` / `IS NOT NULL` | receiver is `T?` |
| `asc()` / `desc()` | `ORDER BY … ASC` | `T : SqlOrd` |
| `a & b` / `a \| b` | `AND` / `OR` | both `Expr[Bool]` |

`&` and `\|` implement `BitAnd` and `BitOr` on `Expr[Bool]`. MoonBit's operator
precedence applies, and the SQL emitter adds parentheses where needed.

```moonbit
|> @plexus.Query::filter(u => (u.age.gte(18) | u.name.eq("root")) & u.deleted_at.is_none())
```

```sql
 WHERE (u."age" >= ? OR u."name" = ?) AND u."deleted_at" IS NULL
-- parameters: [18, "root"]
```

Against the table above, `alice` and `carol` match; `bob` fails both sides of
the `OR`, and `dave` is excluded by the soft-delete check.

Nullable columns remain orderable and comparable, since SQL allows sorting
columns that contain `NULL` (such as `ORDER BY submitted_at DESC`).

## Projections

```moonbit
pub fn[T : SqlDecode] sel(Column[T]) -> Selection[T]
pub fn[A : SqlDecode, B : SqlDecode] sel2(Column[A], Column[B]) -> Selection[(A, B)]
pub fn[A : SqlDecode, B : SqlDecode, C : SqlDecode] sel3(Column[A], Column[B], Column[C]) -> Selection[(A, B, C)]
```

For more than three columns, compose selections with `zip`, `into2`, and
`into3`:

```moonbit
|> @plexus.Query::map(u => @plexus.sel2(u.id, u.name).into2((id, name) => Summary::{ id, name }))
```

Without `map`, a query projects `Table::all` and decodes directly into the
table's entity type. On a domain-typed table, queries return domain values
directly without exposing the underlying row type.

## Building the statement

```moonbit
pub fn[C, A] Query::to_sql(
  Query[C, A],
  dialect? : Dialect,   // Sqlite (default) | Postgres
) -> (String, Array[SqlValue]) raise StatementError
```

Parameters are always emitted in textual order, so placeholder *n* in the SQL
corresponds to element *n* in the parameter array. This makes `$1`-style
numbered placeholders and `?`-style positional placeholders interchangeable.

`run`, `one`, and `first` call `to_sql` automatically using the executor's
dialect. You can also call `to_sql` directly to log a query or test SQL
generation without a database.

SQL generation can fail with `StatementError`:

| | |
|---|---|
| `DuplicateAlias(tbl~)` | two tables in one query claim the same alias |
| the rest | see [DML](03-dml.md) |

---

[← Table](01-table.md) · [DML →](03-dml.md)
