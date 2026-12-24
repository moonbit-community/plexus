# 2. 构建查询

[← 表](01-table.md) · [DML →](03-dml.md)

`Query` 是一个**不可变的数据值**，构建查询本身不会触发任何数据库操作。你可以调用 `to_sql` 查看生成的 SQL 文本和绑定参数，也可以直接调用 `run`、`one` 或 `first` 执行查询（详见[执行](06-execution.md)），无需手动先调用 `to_sql`。

## 类型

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

其中两个类型参数的含义如下：

- `Cols` 是组合操作可以访问的列句柄类型，初始为单表的 `Cols` 结构体，加入连接后会演变为元组。
- `A` 是单行查询结果的类型，默认是表的实体类型，后续可通过 `map`、`reduce` 或 `group_by` 改变。

所有组合操作都是不可变的，每次调用都会返回一个新的 `Query` 值。

## 组合操作

```moonbit
pub fn[C, R] from(Table[C, R]) -> Query[C, R]

pub fn[C, A]       Query::filter(Query[C, A], (C) -> Expr[Bool])        -> Query[C, A]
pub fn[C, A]       Query::order_by(Query[C, A], (C) -> Array[OrderKey]) -> Query[C, A]
pub fn[C, A]       Query::limit(Query[C, A], Int)                       -> Query[C, A]
pub fn[C, R, O]    Query::map(Query[C, R], (C) -> Selection[O])         -> Query[C, O]
pub fn[C, D, A]    Query::map_cols(Query[C, A], (C) -> D)               -> Query[D, A]
```

像 `filter` 这类接收回调的组合操作，传入的是当前查询的列句柄；`join` 会扩展 `C` 的范围（`limit` 则直接接受整数）。闭包依然可以捕获外部作用域的其他列，请自行确保所引用的表都在当前查询里。

| 组合操作 | 影响 | 保持不变 |
|---|---|---|
| `filter` | 向 `wheres` 追加条件，并用 `AND` 连接 | 其余部分 |
| `order_by` | 替换 `order`（以最后一次调用为准） | 其余部分 |
| `limit` | 设置 `limit_n` | 其余部分 |
| `map` | 更改 `projection` 和 `decode`，从而改变 `A` | `cols`（即 `C`） |
| `map_cols` | 更改 `cols`，从而改变 `C` | 已构建的 SQL |
| `join` / `left_join` | 更改 `joins` 和 `cols` | `projection`、`decode` |
| `reduce` / `group_by` | 更改 `projection`、`group` 和 `decode` | `cols` |

**注意区分 `map` 与 `map_cols`**：`map` 决定查询最终返回的数据和结果类型 `A`，`map_cols` 则只调整列句柄的组织方式 `C`，不会改变已经构建好的 SQL。具体用法见[连接](04-join.md)。

### 示例

本节示例均基于以下 `users` 表：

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
-- 参数 [18, 20]
```

**查询结果（`Array[String]`）：**

| name |
|------|
| alice |
| carol |

`age >= 18` 过滤掉了 `bob`，`deleted_at IS NULL` 过滤掉了 `dave`。因为 `map` 把投影收窄为单列，结果行类型也从 `User` 变成了 `String`；如果去掉 `map`，同样的过滤条件会返回包含全部列的 `Array[User]`。

## 表达式

```moonbit
pub struct Column[T] { tbl : String; name : String }
pub struct Expr[T](RawExpr)
```

这两个类型都带有编译期类型参数 `T`（幻影类型），用于在编译阶段做类型检查，例如 `u.age.eq("eighteen")` 会直接报错。

考虑到比较表达式的左侧通常是列，常见比较方法直接定义在 `Column[T]` 上。如果需要拼装更复杂的表达式，可以调用 `Column::expr()` 将列转为 `Expr[T]`。

| `Column[T]` / `Expr[T]` 的操作 | SQL | 类型约束 |
|---|---|---|
| `eq(v)` / `ne(v)` | `= ?` / `<> ?` | `T : SqlEncode` |
| `gt(v)` / `gte(v)` / `lt(v)` / `lte(v)` | `> ?` 等 | `T : SqlEncode + SqlOrd` |
| `eq_col(other)` | `a."x" = b."y"` | |
| `in_([v, ..])` | `IN (?, ?)` | `T : SqlEncode` |
| `is_none()` / `is_some()` | `IS NULL` / `IS NOT NULL` | 接收方的类型参数为 `T?` |
| `asc()` / `desc()` | `ORDER BY … ASC` | `T : SqlOrd` |
| `a & b` / `a \| b` | `AND` / `OR` | 两侧都是 `Expr[Bool]` |

`Expr[Bool]` 借助 `BitAnd` 和 `BitOr` 实现了 `&` 与 `|` 运算符，遵循 MoonBit 的优先级规则，SQL 生成器会自动补齐所需的括号。

```moonbit
|> @plexus.Query::filter(u => (u.age.gte(18) | u.name.eq("root")) & u.deleted_at.is_none())
```

```sql
 WHERE (u."age" >= ? OR u."name" = ?) AND u."deleted_at" IS NULL
-- 参数 [18, "root"]
```

对于上面的示例表，最终匹配的是 **alice 和 carol**：bob 在 `OR` 两侧的条件都不满足，dave 则被软删除条件排除。

可空列同样支持比较和排序，因此像 `ORDER BY submitted_at DESC` 这样的查询可以直接用在 `T?` 类型的列上。

## 选择返回值

```moonbit
pub fn[T : SqlDecode] sel(Column[T]) -> Selection[T]
pub fn[A : SqlDecode, B : SqlDecode] sel2(Column[A], Column[B]) -> Selection[(A, B)]
pub fn[A : SqlDecode, B : SqlDecode, C : SqlDecode] sel3(Column[A], Column[B], Column[C]) -> Selection[(A, B, C)]
```

如果需要投影四列或更多列，可以用 `zip` 搭配 `into2` 或 `into3` 逐步组合：

```moonbit
|> @plexus.Query::map(u => @plexus.sel2(u.id, u.name).into2((id, name) => Summary::{ id, name }))
```

如果不调用 `map`，查询默认使用表的 `all` 投影，并按表的实体类型解码结果；对于通过领域类型定义的表，返回的也会直接是领域值。

## 生成 SQL

```moonbit
pub fn[C, A] Query::to_sql(
  Query[C, A],
  dialect? : Dialect,   // Sqlite（默认）| Postgres
) -> (String, Array[SqlValue]) raise StatementError
```

绑定参数的顺序与 SQL 文本中占位符的出现顺序一一对应：第 n 个占位符对应第 n 个参数，因此同一份查询既可以生成 `$1` 风格的编号占位符，也可以生成 `?` 风格的位置占位符。

`run`、`one` 和 `first` 在内部会根据执行器的方言自动调用 `to_sql`。如果想打印 SQL 日志，或者在不连接数据库的情况下写单元测试，也可以直接手动调用它。

SQL 生成阶段产生的错误统一归为 `StatementError`：

| 错误 | 说明 |
|---|---|
| `DuplicateAlias(tbl~)` | 同一查询中有两个表使用同一个别名 |
| 其他语句错误 | 参见 [DML](03-dml.md) |

---

[← 表](01-table.md) · [DML →](03-dml.md)
