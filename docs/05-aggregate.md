# 5. Aggregation

[← JOIN](04-join.md) · [Execution →](06-execution.md)

## The type

```moonbit
type Reducer[Out]   // abstract
```

Internally, a `Reducer` has the same structure as a `Selection`: a list of SQL
expressions paired with a positional row decoder. It is exposed as a separate
opaque type so that a `Reducer` itself contains only aggregate expressions.

## The aggregates

```moonbit
pub fn count() -> Reducer[Int]
pub fn[T] count_of(Column[T]) -> Reducer[Int]
pub fn[T : SqlDecode + SqlOrd] min(Column[T]) -> Reducer[T?]
pub fn[T : SqlDecode + SqlOrd] max(Column[T]) -> Reducer[T?]
pub fn[T : SqlDecode + SqlNum] sum(Column[T]) -> Reducer[T?]
pub fn[T : SqlNum]             avg(Column[T]) -> Reducer[Double?]
```

| | SQL | Over no rows |
|---|---|---|
| `count()` | `COUNT(*)` | `0` |
| `count_of(c)` | `COUNT(c)` (skips NULLs) | `0` |
| `min(c)` / `max(c)` | `MIN(c)` / `MAX(c)` | `None` |
| `sum(c)` | `SUM(c)` | `None` |
| `avg(c)` | `AVG(c)` | `None` |

`count` and `count_of` decode to `Int`, while the other aggregates decode to
`T?` (or `Double?`). This matches SQL semantics: `COUNT(*)` over an empty set
returns `0`, whereas `MIN`, `MAX`, `SUM`, and `AVG` return `NULL`.

`avg` returns `Double?` whatever the column's type, because an average of
integers is not generally an integer.

`sum` and `avg` require `SqlNum`, and `min` and `max` require `SqlOrd`. Both are
marker traits with no methods; they prevent invalid aggregates such as summing
a `Column[String]`.

## Composing

```moonbit
pub fn[A, B] Reducer::zip(Reducer[A], Reducer[B]) -> Reducer[(A, B)]
pub fn[A, B] Reducer::map(Reducer[A], (A) -> B raise DecodeError) -> Reducer[B]
```

Rather than providing `map2` through `map9` as Acadia does, plexus composes
multiple aggregates with `zip` and `map`.

## Reducing the whole result

```moonbit
pub fn[C, A, S] Query::reduce(Query[C, A], (C) -> Reducer[S]) -> Query[C, S]
```

`Query::reduce` replaces the projection with the aggregate expressions,
producing a single summary row. The result type `A` changes to `S`, while `C`
remains unchanged so the column handles stay in scope.

`users`:

| id | name | age | deleted_at |
|---:|------|----:|------------|
| 1 | alice | 30 | *NULL* |
| 2 | bob | 17 | *NULL* |
| 3 | carol | 42 | *NULL* |
| 4 | dave | 25 | 2026-01-09 |

```moonbit
@plexus.from(users())
|> @plexus.Query::filter(u => u.deleted_at.is_none())
|> @plexus.Query::reduce(u => @plexus.count().zip(@plexus.min(u.age)).zip(@plexus.max(u.age)))
```

```sql
SELECT COUNT(*), MIN(u."age"), MAX(u."age")
  FROM "users" AS u
 WHERE u."deleted_at" IS NULL
```

**Result (one row, `((Int, Int?), Int?)`):**

| COUNT(*) | MIN(age) | MAX(age) |
|---------:|---------:|---------:|
| 3 | 17 | 42 |

This decodes to `((3, Some(17)), Some(42))`. Chaining `zip` produces nested
tuples, which you can flatten into a custom struct or tuple with `map`. The
filter excludes `dave`, leaving 3 rows.

Execute a reduced query with **`one`**, since an ungrouped aggregate always
returns a single row.

## Grouping

```moonbit
pub fn[C, A, K : SqlDecode, S] Query::group_by(
  Query[C, A],
  (C) -> Column[K],      // the key
  (C) -> Reducer[S],     // the summary
) -> Query[C, (K, S)]
```

In the projection built by `group_by`, the grouping key is the only
non-aggregate column, matching standard `GROUP BY` rules. Each row decodes to a
`(K, S)` pair. **Avoid calling `Query::map` after `group_by`**: it keeps the
`GROUP BY` clause but replaces the projection—for example, grouping by `name`
and then selecting `age` can produce invalid SQL.

```moonbit
@plexus.from(users())
|> @plexus.Query::group_by(u => u.name, u => @plexus.count().zip(@plexus.avg(u.age)))
```

```sql
SELECT u."name", COUNT(*), AVG(u."age")
  FROM "users" AS u
 GROUP BY u."name"
```

Execute a grouped query with `run` to get one row per distinct key.

Grouping is more useful across a join, where keys repeat. For example, to count
each author's posts using the tables from [chapter 4](04-join.md):

```moonbit
@plexus.from(users())
|> @plexus.Query::join(posts(), (u, p) => u.id.eq_col(p.author_id))
|> @plexus.Query::group_by(
  @plexus.split2((u, _p) => u.name),
  @plexus.split2((_u, p) => @plexus.count_of(p.id)),
)
```

```sql
SELECT u."name", COUNT(p."id")
  FROM "users" AS u
  JOIN "posts" AS p ON u."id" = p."author_id"
 GROUP BY u."name"
```

**Result (`Array[(String, Int)]`):**

| name | COUNT(p."id") |
|------|--------------:|
| alice | 2 |
| carol | 1 |

`bob` does not appear because the inner join produces no rows for him. To
include him with a count of `0`, switch to `left_join` and count a column from
the `Nullable` wrapper. Since `count_of` ignores `NULL` values and unmatched
rows are padded with `NULL`, `bob` gets a count of `0`:

```moonbit
|> @plexus.Query::left_join(posts(), (u, p) => u.id.eq_col(p.author_id))
|> @plexus.Query::group_by(
  @plexus.split2((u, _p) => u.name),
  @plexus.split2((_u, p) => @plexus.count_of(p.col(x => x.id))),
)
```

| name | COUNT(p."id") |
|------|--------------:|
| alice | 2 |
| bob | 0 |
| carol | 1 |

Filters, limits, and joins compose normally with `group_by`: `filter` goes into
`WHERE` before grouping, and `limit` caps the number of groups returned.

---

[← JOIN](04-join.md) · [Execution →](06-execution.md)
