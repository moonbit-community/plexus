# 4. 连接

[← DML](03-dml.md) · [聚合 →](05-aggregate.md)

连接操作会扩展查询的 `Cols` 类型参数，使后续的过滤、投影和排序都能同时访问参与连接的多张表的列句柄。

## 类型

```moonbit
pub fn[C1, C2, R2, A] Query::join(
  Query[C1, A], Table[C2, R2], (C1, C2) -> Expr[Bool],
) -> Query[(C1, C2), A]

pub fn[C1, C2, R2, A] Query::left_join(
  Query[C1, A], Table[C2, R2], (C1, C2) -> Expr[Bool],
) -> Query[(C1, Nullable[C2, R2]), A]
```

连接只是把新表加入 FROM 子句，查询的**结果类型 `A` 保持不变**，依然由投影决定。

### 内连接示例

本章示例使用以下两张表：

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

注意 bob 还没有发过帖子，内连接和外连接对他的处理方式会有所不同。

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

**查询结果（`Array[(String, String)]`）：**

| name | title |
|------|-------|
| carol | notes |
| alice | hello |

连接后先得到 alice/hello、alice/draft 和 carol/notes 三条记录，过滤条件会剔除 alice/draft；由于内连接无法为 bob 匹配到帖子，结果中不包含 bob。最后按 `ORDER BY p."id" DESC` 排序，carol 排在 alice 之前。

## 分解列句柄元组

Acadia 的连接同样会产生元组（`intersect : … -> Rows (a, b)`），而 Elm 支持在 lambda 参数位直接用 `\((a, b), c) -> …` 解构。MoonBit 的 lambda 参数目前不支持嵌套解构，为此 Plexus 提供了两个辅助方式，避免在查询里反复写 `.0.0` 这样的嵌套索引。

### 两张表使用 `split2`

```moonbit
pub fn[A, B, R] split2((A, B) -> R) -> ((A, B)) -> R
```

`split2` 可以把双参数函数适配成组合操作所需的单参数函数，省去手写 `c.0` 和 `c.1`：

```moonbit
|> @plexus.Query::filter(@plexus.split2((u, p) => u.age.gte(18) & p.title.ne("draft")))
|> @plexus.Query::map(@plexus.split2((_u, p) => @plexus.sel(p.title)))
```

不过连接到三张及以上的表时，元组解构里会出现不少占位用的 `_`，此时把各表的列句柄整理成具名结构体往往更清晰。

### 三张表及以上使用 `map_cols`

```moonbit
pub fn[C, D, A] Query::map_cols(Query[C, A], (C) -> D) -> Query[D, A]
```

连续连接会产生向左嵌套的元组（例如 `((C1, C2), C3)`）。用 `map_cols` 可以一次性把它映射成具名结构体或扁平元组。这个操作只改变列句柄的组织形式，不会改动已经构建好的 SQL：

```moonbit
pub struct TicketJoin {
  ticket     : TicketCols
  assignment : @plexus.Nullable[AssignmentCols, AssignmentRow]
  closure    : @plexus.Nullable[ClosureCols, ClosureRow]
}

|> @plexus.Query::map_cols(c => { ticket: c.0.0, assignment: c.0.1, closure: c.1 })
|> @plexus.Query::filter(j => j.ticket.id.eq(id))
```

这样解构逻辑只集中在一处，后续步骤可以直接使用 `j.assignment` 这样的具名字段。

如果更习惯直接用元组，也可以通过 `typealias` 给嵌套元组起个别名，简化函数签名：

```moonbit
pub typealias ((UserCols, PostCols), TagCols) as UserPostTag
```

## LEFT JOIN 与 `Nullable`

```moonbit
type Nullable[C, R]                                     // 抽象类型，内部表示私有

pub fn[C, R, T] Nullable::col(Nullable[C, R], (C) -> Column[T]) -> Column[T?]
pub fn[C, R]    Nullable::row(Nullable[C, R])                   -> Selection[R?]
```

左连接会把右侧表的列句柄包装成抽象类型 `Nullable`，借此在类型层面体现外连接带来的可空性。访问右侧数据有两种方式：

```moonbit
c.1.col(p => p.title)   // Column[String?]   -- 选择一列
c.1.row()               // Selection[Post?]  -- 选择整行
```

如果希望把右侧整行作为一个整体来判空，通常使用 `row()`。当右侧存在匹配行时，`Some` 内部的各个字段仍保持原表声明的非空类型：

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

`row()` 会展开为右表的完整列投影，因此结果虽然只有两个元组元素，但在 SQL 的 SELECT 列表里占了三列。

**查询结果（`Array[(String, Post?)]`）：**

| name | `Post?` |
|------|---------|
| alice | `Some({ id: 10, title: "hello" })` |
| alice | `Some({ id: 11, title: "draft" })` |
| bob | `None` |
| carol | `Some({ id: 12, title: "notes" })` |

外连接保留了 bob，并把右侧解码为 `None`。调用方在读取 `Post` 时必须先处理这个可选值。

**注意**：`on` 条件回调中拿到的是右表未经包装的原始列句柄，因为数据库会先计算连接条件，再对未匹配的行用 NULL 补齐右侧列。查询的后续组合操作拿到的才是包装后的 `Nullable`。

### 判断是否匹配

`Selection::optional` 会在右侧投影的所有列均为 NULL 时将该行判为缺失。只有当投影里至少包含一个数据库层面非空的列时，这种判定才可靠——`Table::all` 本身并不保证这一点。如果投影中的所有列都允许为 NULL，真实匹配但各列恰好全为 NULL 的行也会被当作 `None`。

如果你想指定某一列来判定行是否存在，可以使用 `Selection::optional_on`，但所选的列本身必须是可靠的非空判定列（例如主键）：

```moonbit
pub fn[Out] Selection::optional_on(Selection[Out], key~ : Int) -> Selection[Out?]
```

其中 `key` 是该投影中从 0 开始计数的列索引。

### 查询未匹配的行

经过外连接包装后，右表列的类型变为 `Column[T?]`。要筛出没有匹配到的左表记录，只需检查右表某个原本非空的列是否为 NULL：

```moonbit
|> @plexus.Query::filter(j => j.assignment.col(a => a.ticket_id).is_none())
// -> WHERE ta."ticket_id" IS NULL
```

## 别名

同一条查询里涉及的所有表必须拥有互不相同的别名，这样 `u."id"` 之类的列引用才不会产生歧义。一旦 `Query::to_sql` 发现重复别名，就会抛出 `DuplicateAlias(tbl~)`。

目前表别名是在表定义中固定的（如 `#plexus.table(alias="u")`），尚不能为同一张表指定多个别名，因此暂不支持自连接，相关讨论见[设计笔记](09-design.md)。

---

[← DML](03-dml.md) · [聚合 →](05-aggregate.md)
