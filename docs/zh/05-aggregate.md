# 5. 聚合

[← 连接](04-join.md) · [执行 →](06-execution.md)

## 类型

```moonbit
type Reducer[Out]   // 抽象型
```

`Reducer` 与 `Selection` 具有相同的结构，都包含一组表达式和按位置读取结果的解码器。`Reducer` 使用独立的抽象类型来限制可表达的内容。

`Reducer` 只能由聚合表达式构造。`Query::reduce` 和 `Query::group_by` 要求传入 `Reducer`，使投影无法混入 SQL 不允许的未分组普通列。

## 聚合函数

```moonbit
pub fn count() -> Reducer[Int]
pub fn[T] count_of(Column[T]) -> Reducer[Int]
pub fn[T : SqlDecode + SqlOrd] min(Column[T]) -> Reducer[T?]
pub fn[T : SqlDecode + SqlOrd] max(Column[T]) -> Reducer[T?]
pub fn[T : SqlDecode + SqlNum] sum(Column[T]) -> Reducer[T?]
pub fn[T : SqlNum]             avg(Column[T]) -> Reducer[Double?]
```

| 函数 | SQL | 零行输入的结果 |
|---|---|---|
| `count()` | `COUNT(*)` | `0` |
| `count_of(c)` | `COUNT(c)`，跳过 NULL | `0` |
| `min(c)` / `max(c)` | `MIN(c)` / `MAX(c)` | `None` |
| `sum(c)` | `SUM(c)` | `None` |
| `avg(c)` | `AVG(c)` | `None` |

计数返回 `Int`，其他聚合函数返回可选值。这与 SQL 的语义一致。空输入上的 `COUNT(*)` 为 0，`MIN` 为 NULL。

`avg` 对所有列类型均返回 `Double?`，因为整数的平均值也可能有小数。

`sum` 和 `avg` 要求 `SqlNum`，`min` 和 `max` 要求 `SqlOrd`。这些标记 trait 通过类型约束限制允许的操作，例如 `Column[String]` 无法用于求和。

## 组合聚合

```moonbit
pub fn[A, B] Reducer::zip(Reducer[A], Reducer[B]) -> Reducer[(A, B)]
pub fn[A, B] Reducer::map(Reducer[A], (A) -> B raise DecodeError) -> Reducer[B]
```

Acadia 提供 `map2` 到 `map9`。用 `zip` 和 `map` 组合，同样可以处理这些元数。

## 汇总全部结果

```moonbit
pub fn[C, A, S] Query::reduce(Query[C, A], (C) -> Reducer[S]) -> Query[C, S]
```

投影只包含聚合表达式，因此结果只有一行。列句柄 `C` 仍可访问，结果类型 `A` 则变为汇总类型 `S`。

**`users`**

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

结果只有一行，类型为 `((Int, Int?), Int?)`。

| COUNT(*) | MIN(age) | MAX(age) |
|---------:|---------:|---------:|
| 3 | 17 | 42 |

解码结果为 `((3, Some(17)), Some(42))`。连续调用 `zip` 产生嵌套元组，可用 `map` 将它转换成自定义类型。过滤排除了 dave，因此计数为 3。

用 `one` 执行此查询，因为它始终返回一行。

## 分组

```moonbit
pub fn[C, A, K : SqlDecode, S] Query::group_by(
  Query[C, A],
  (C) -> Column[K],      // 分组键
  (C) -> Reducer[S],     // 要約
) -> Query[C, (K, S)]
```

投影中唯一的非聚合项是分组键，因此生成的聚合查询符合 SQL 的分组规则。返回的每行都是 `(K, S)`。

```moonbit
@plexus.from(users())
|> @plexus.Query::group_by(u => u.name, u => @plexus.count().zip(@plexus.avg(u.age)))
```

```sql
SELECT u."name", COUNT(*), AVG(u."age")
  FROM "users" AS u
 GROUP BY u."name"
```

用 `run` 执行分组查询，每个不同的键对应一行结果。

连接后的分组键可能重复。以下示例用[连接](04-join.md)一章的两张表统计各作者的发帖数。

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

结果类型为 `Array[(String, Int)]`。

| name | COUNT(p."id") |
|------|--------------:|
| alice | 2 |
| carol | 1 |

内连接没有为 bob 生成结果行，因此也没有可统计的分组。要让结果包含发帖数为 0 的 bob，可以使用外连接，再通过包装后的列句柄选择计数列。未匹配行的右侧列全是 NULL，而 `count_of` 跳过 NULL。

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

过滤、限制和连接可以与分组一起使用。`filter` 生成分组前的 WHERE 条件，`limit` 限制返回的分组数。

---

[← 连接](04-join.md) · [执行 →](06-execution.md)
