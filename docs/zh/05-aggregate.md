# 5. 聚合

[← 连接](04-join.md) · [执行 →](06-execution.md)

## 类型

```moonbit
type Reducer[Out]   // 抽象类型
```

`Reducer` 的内部结构与 `Selection` 相同，都包含一组 SQL 表达式和按位置读取结果的解码器。它被封装成独立的抽象类型，用来约束 `Reducer` 自身只包含聚合表达式。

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

与 SQL 语义保持一致，计数类函数返回 `Int`，其余聚合函数返回可选值：输入为空时，`COUNT(*)` 的结果是 `0`，而 `MIN` 等聚合的结果是 `NULL`。

整数求平均同样可能出现小数，因此 `avg` 对所有数值列都统一返回 `Double?`。

类型约束上，`sum` 和 `avg` 要求列类型实现 `SqlNum`，`min` 和 `max` 要求实现 `SqlOrd`。借助这两个标记 trait，像对 `Column[String]` 求和这类非法操作会在编译期被拦截。

## 组合聚合

```moonbit
pub fn[A, B] Reducer::zip(Reducer[A], Reducer[B]) -> Reducer[(A, B)]
pub fn[A, B] Reducer::map(Reducer[A], (A) -> B raise DecodeError) -> Reducer[B]
```

Acadia 提供了 `map2` 到 `map9` 等多元辅助函数，这里通过组合 `zip` 和 `map` 也能达到同样的效果。

## 汇总全部结果

```moonbit
pub fn[C, A, S] Query::reduce(Query[C, A], (C) -> Reducer[S]) -> Query[C, S]
```

全表聚合的投影里只有聚合表达式，查询始终返回单行结果。此时列句柄 `C` 保持不变，结果类型 `A` 替换为汇总类型 `S`。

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

**查询结果（单行，`((Int, Int?), Int?)`）：**

| COUNT(*) | MIN(age) | MAX(age) |
|---------:|---------:|---------:|
| 3 | 17 | 42 |

解码后得到 `((3, Some(17)), Some(42))`（过滤条件排除了 dave，因此计数为 3）。连续调用 `zip` 会产生嵌套元组，可以用 `map` 把它映射成更易读的自定义结构体。

由于这类查询必定只返回一行，直接用 **`one`** 执行即可。

## 分组

```moonbit
pub fn[C, A, K : SqlDecode, S] Query::group_by(
  Query[C, A],
  (C) -> Column[K],      // 分组键
  (C) -> Reducer[S],     // 聚合汇总
) -> Query[C, (K, S)]
```

在 `group_by` 构建的投影中，唯一的非聚合列就是分组键本身，符合常规 `GROUP BY` 规则，每行结果的格式为 `(K, S)`。**注意不要在 `group_by` 之后再调用 `Query::map`**：它会保留分组但替换投影，例如按 `name` 分组后再选择 `age`，就可能产生非法 SQL。

```moonbit
@plexus.from(users())
|> @plexus.Query::group_by(u => u.name, u => @plexus.count().zip(@plexus.avg(u.age)))
```

```sql
SELECT u."name", COUNT(*), AVG(u."age")
  FROM "users" AS u
 GROUP BY u."name"
```

分组查询使用 `run` 执行，每个不同的分组键对应一行结果。

连接后的结果集中，分组键可能会出现多次。下面沿用[连接](04-join.md)一章的两张表，统计每位作者的发帖数：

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

**查询结果（`Array[(String, Int)]`）：**

| name | COUNT(p."id") |
|------|--------------:|
| alice | 2 |
| carol | 1 |

由于内连接不会为 bob 产出记录，结果里自然也没有他的分组。如果想把发帖数为 0 的 bob 也统计进来，可以改用左连接，并通过包装后的列句柄选择计数列。未匹配行的右表列全为 NULL，`count_of` 会自动跳过 NULL，从而计为 0：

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

过滤、条数限制和连接都可以与分组搭配使用。其中 `filter` 对应分组前的 WHERE 条件，`limit` 则用于限制最终返回的分组数量。

---

[← 连接](04-join.md) · [执行 →](06-execution.md)
