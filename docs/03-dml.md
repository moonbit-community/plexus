# 3. DML

[← Query](02-query.md) · [JOIN →](04-join.md)

Write operations use three statement types (`Insert`, `Update`, and `Delete`).
Like `Query`, each is built as a value from a `Table` and does not touch the
database until `run` is called.

## The types

```moonbit
pub struct Insert {
  table_name : String
  columns    : Array[String]
  rows       : Array[Array[SqlValue]]
}

pub struct Update[Cols] {
  table_name : String
  tbl        : String
  cols       : Cols
  sets       : Array[(String, RawExpr)]
  wheres     : Array[RawExpr]
}

pub struct Delete[Cols] {
  table_name : String
  tbl        : String
  cols       : Cols
  wheres     : Array[RawExpr]
}
```

`Insert` does not carry `Cols`, because rows are encoded immediately through the
table's `Binding` and no further column expressions are needed. `Update` and
`Delete` keep `Cols` so their predicates and assignments use the same typed
column handles as queries.

## Constructors

```moonbit
pub fn[C, R] insert(Table[C, R], R) -> Insert
pub fn[C, R] insert_many(Table[C, R], Array[R]) -> Insert
pub fn[C, R] insert_except(Table[C, R], R, omit~ : Array[String]) -> Insert

pub fn[C, R] update(Table[C, R], (C) -> Expr[Bool]) -> Update[C]
pub fn[C, R] update_all(Table[C, R]) -> Update[C]

pub fn[C, R] delete(Table[C, R], (C) -> Expr[Bool]) -> Delete[C]
pub fn[C, R] delete_all(Table[C, R]) -> Delete[C]
```

`update` and `delete` **require a predicate argument up front** so you cannot
accidentally omit a `WHERE` clause and modify the entire table. When you
intentionally want to affect every row, call `update_all` or `delete_all`.

```moonbit
@plexus.insert(User::table(), user)
@plexus.insert_except(User::table(), user, omit=["id"])  // let the database assign the key
@plexus.insert_many(User::table(), [a, b, c])            // one statement, not three

@plexus.update(User::table(), u => u.id.eq(7))
|> @plexus.Update::set(u => u.name, "bob")

@plexus.delete(User::table(), u => u.age.lt(18))
```

```sql
INSERT INTO "users" ("id", "name", "age", "deleted_at")
 VALUES (?, ?, ?, ?)

UPDATE "users" AS u
    SET "name" = ?
  WHERE u."id" = ?

DELETE FROM "users" AS u
  WHERE u."age" < ?
```

### Examples

Starting from:

| id | name | age | deleted_at |
|---:|------|----:|------------|
| 1 | alice | 30 | *NULL* |
| 2 | bob | 17 | *NULL* |
| 3 | carol | 42 | *NULL* |

`update(users(), u => u.id.eq(2)) |> set(u => u.name, "robert")` binds
parameters `["robert", 2]` and `run` returns `1`:

| id | name | age | deleted_at |
|---:|------|----:|------------|
| 1 | alice | 30 | *NULL* |
| 2 | **robert** | 17 | *NULL* |
| 3 | carol | 42 | *NULL* |

`delete(users(), u => u.age.lt(18))` binds parameters `[18]` and `run` returns
`1`:

| id | name | age | deleted_at |
|---:|------|----:|------------|
| 1 | alice | 30 | *NULL* |
| 3 | carol | 42 | *NULL* |

**Parameter order in `UPDATE`:** `"robert"` precedes `2` even though the
predicate was passed to the constructor first, because `SET` appears before
`WHERE` in the generated SQL and parameters always follow textual order.

`insert_many` generates a single multi-row `INSERT` statement with all
parameters in one ordered list, which drivers can bind in a single execution.

`insert_except` drops named columns from the table's binding while keeping
declaration order. The usual reason is an auto-increment primary key: the entity
carries an `id` field, but the `INSERT` must let the database assign it.

## Refining

```moonbit
pub fn[C, T : SqlEncode] Update::set(Update[C], (C) -> Column[T], T) -> Update[C]
pub fn[C] Update::filter(Update[C], (C) -> Expr[Bool]) -> Update[C]
pub fn[C] Delete::filter(Delete[C], (C) -> Expr[Bool]) -> Delete[C]
```

`set` picks the target column from the table's handles, so the compiler checks
that the value's type matches the column's type. Additional `filter` calls are
combined with `AND` alongside the initial predicate.

## Building the statement

```moonbit
pub fn Insert::to_sql(Insert, dialect? : Dialect) -> (String, Array[SqlValue]) raise StatementError
pub fn[C] Update::to_sql(Update[C], dialect? : Dialect) -> (String, Array[SqlValue]) raise StatementError
pub fn[C] Delete::to_sql(Delete[C], dialect? : Dialect) -> (String, Array[SqlValue])
```

`Delete::to_sql` does not raise an error because even a `DELETE` without a
predicate (`delete_all`) is valid SQL.

In `Update::to_sql`, `SET` precedes `WHERE` in the SQL text, so assignment
parameters are emitted before predicate parameters.

## Statement errors

| Situation | Error |
|---|---|
| INSERT built with no rows | `EmptyInsert(table~)` |
| a row supplying a different number of values than the binding has columns | `ArityMismatch(table~, expected~, got~)` |
| UPDATE built without any assignment | `EmptyUpdate(table~)` |
| two tables in one query claiming the same alias | `DuplicateAlias(tbl~)` |

All four cases raise `StatementError` before any database call is made. Errors
returned by the database itself are reported as `DbError`; see
[chapter 6](06-execution.md).

## Writing to a domain-typed table

`insert` accepts values of the table's row type `R`. For a table built with
`table_of`, you pass domain values directly and `Binding::contramap` converts
them to row values.

```moonbit
@plexus.insert(orders(), Submitted(id=2, items=1, submitted_at="2026-08-01"))
```

```sql
INSERT INTO "orders" ("id", "items", "status", "submitted_at", "tracking")
 VALUES (?, ?, ?, ?, ?)
```

`Order::to_row` supplies the required `NULL` values in one place instead of
repeating them at every call site.

---

[← Query](02-query.md) · [JOIN →](04-join.md)
