# 4. 连接

[← DML](03-dml.md) · [聚合 →](05-aggregate.md)

连接扩展查询的 `Cols` 类型参数。后续的过滤、投影和排序都可以访问两张表的列句柄。

## 类型

```moonbit
pub fn[C1, C2, R2, A] Query::join(
  Query[C1, A], Table[C2, R2], (C1, C2) -> Expr[Bool],
) -> Query[(C1, C2), A]

pub fn[C1, C2, R2, A] Query::left_join(
  Query[C1, A], Table[C2, R2], (C1, C2) -> Expr[Bool],
) -> Query[(C1, Nullable[C2, R2]), A]
```

连接将表加入 FROM 子句，结果类型 `A` 仍由投影决定。

### 内连接示例

本章的示例使用以下两张表。

**`users`**

| id | name | age | deleted_at |
|---:|------|----:|------------|
| 1 | alice | 30 | *NULL* |
| 2 | bob | 17 | *NULL* |
| 3 | carol | 42 | *NULL* |

**`posts`**

| id | author_id | title |
|---:|----------:|-------|
| 10 | 1 | hello |
| 11 | 1 | draft |
| 12 | 3 | notes |

bob 没有发帖。内连接和外连接会对他的记录作不同处理。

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
-- 参数 [18, "draft"]
```

结果类型为 `Array[(String, String)]`。

| name | title |
|------|-------|
| carol | notes |
| alice | hello |

连接产生 alice/hello、alice/draft 和 carol/notes 三行，过滤条件移除 alice/draft。内连接找不到与 bob 匹配的帖子，因此结果里没有 bob。`ORDER BY p."id" DESC` 使 carol 排在 alice 前面。

## 分解列句柄元组

Acadia 的连接也会产生元组（`intersect : … -> Rows (a, b)`）。Elm 支持直接在 lambda 的参数位置用 `\((a, b), c) -> …` 解构。MoonBit 的 lambda 参数不支持这种写法，Plexus 提供了以下两个工具来集中处理 `.0.0` 这样的访问路径。

### 两张表使用 `split2`

```moonbit
pub fn[A, B, R] split2((A, B) -> R) -> ((A, B)) -> R
```

`split2` 将双参数函数适配为组合操作所需的单参数函数。

```moonbit
|> @plexus.Query::filter(@plexus.split2((u, p) => u.age.gte(18) & p.title.ne("draft")))
|> @plexus.Query::map(@plexus.split2((_u, p) => @plexus.sel(p.title)))
```

连接三张表后，解构容易出现占位的 `_`。这时为各表的列句柄命名通常更容易阅读。

### 三张表及以上使用 `map_cols`

```moonbit
pub fn[C, D, A] Query::map_cols(Query[C, A], (C) -> D) -> Query[D, A]
```

连续连接会产生向左嵌套的元组，如 `((C1, C2), C3)`。`map_cols` 可一次将它转换为具名结构体或扁平元组。转换只影响列句柄，保留之前构建的 SQL。

```moonbit
pub struct TicketJoin {
  ticket     : TicketCols
  assignment : @plexus.Nullable[AssignmentCols, AssignmentRow]
  closure    : @plexus.Nullable[ClosureCols, ClosureRow]
}

|> @plexus.Query::map_cols(c => { ticket: c.0.0, assignment: c.0.1, closure: c.1 })
|> @plexus.Query::filter(j => j.ticket.id.eq(id))
```

解构集中在一行，后续可直接写 `j.assignment`。

也可以用 `typealias` 为元组类型命名，简化函数签名。

```moonbit
pub typealias ((UserCols, PostCols), TagCols) as UserPostTag
```

## LEFT JOIN 与 `Nullable`

```moonbit
type Nullable[C, R]                                     // 抽象类型，内部表示私有

pub fn[C, R, T] Nullable::col(Nullable[C, R], (C) -> Column[T]) -> Column[T?]
pub fn[C, R]    Nullable::row(Nullable[C, R])                   -> Selection[R?]
```

外连接将右侧包装为抽象类型，以便保留由外连接引入的可空性。调用方有两种访问方式。

```moonbit
c.1.col(p => p.title)   // Column[String?]   -- 选择一列
c.1.row()               // Selection[Post?]  -- 选择整行
```

要保留右侧行作为整体的可空性，通常使用 `row()`。有匹配行时，`Some` 中的各字段保留表中声明的类型。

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

`row()` 会展开为连接表的完整投影，因此这个包含两项的结果在 SELECT 列表中占三列。

结果类型为 `Array[(String, Post?)]`。

| name | `Post?` |
|------|---------|
| alice | `Some({ id: 10, title: "hello" })` |
| alice | `Some({ id: 11, title: "draft" })` |
| bob | `None` |
| carol | `Some({ id: 12, title: "notes" })` |

外连接保留 bob，并将右侧解码为 `None`。要访问 `Post`，调用方必须处理该可选值。

`on` 条件接收连接表的原始列。数据库先计算连接条件，再用 NULL 为未匹配的行补齐右侧列。查询的后续操作接收包装后的列句柄。

### 判断是否匹配

`Selection::optional` 在右侧投影的每一列都是 NULL 时将该行判为缺失。只要投影包含数据库中保证非空的列，这种判断就是准确的。`Table::all` 包含这样的列。手动组装仅包含可空列的投影时，请指定用于判定的列。

```moonbit
pub fn[Out] Selection::optional_on(Selection[Out], key~ : Int) -> Selection[Out?]
```

`key` 是该投影中从 0 开始的列索引。

### 查询未匹配的行

外连接后的列句柄类型是 `Column[T?]`。可以通过右侧原先非空的列判断是否存在匹配。

```moonbit
|> @plexus.Query::filter(j => j.assignment.col(a => a.ticket_id).is_none())
// -> WHERE ta."ticket_id" IS NULL
```

## 别名

同一个查询中的表必须使用不同的别名，才能消除 `u."id"` 这类列引用的歧义。`Query::to_sql` 检测到重复别名时会抛出 `DuplicateAlias(tbl~)`。

别名由表定义固定，例如 `#plexus.table(alias="u")`。目前还无法为同一张表指定两个别名，因此暂不支持自连接。[设计笔记](09-design.md)

---

[← DML](03-dml.md) · [聚合 →](05-aggregate.md)
