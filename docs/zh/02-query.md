# 2. 构建查询

[← 表](01-table.md) · [DML →](03-dml.md)

`Query` 是一个值，构建过程没有执行数据库操作。`to_sql` 将查询转换为 SQL 文本和参数，`run`、`one` 或 `first` 再将其发送到数据库。[执行](06-execution.md)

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

- **`Cols`** 表示组合操作能访问的列句柄。最初是单表的 `Cols` 结构体，添加连接后会变成元组。
- **`A`** 表示一行结果的类型。初始类型是表的实体类型，可以通过 `map`、`reduce` 或 `group_by` 更改。

所有组合操作都返回新的 `Query` 值。

## 组合操作

```moonbit
pub fn[C, R] from(Table[C, R]) -> Query[C, R]

pub fn[C, A]       Query::filter(Query[C, A], (C) -> Expr[Bool])        -> Query[C, A]
pub fn[C, A]       Query::order_by(Query[C, A], (C) -> Array[OrderKey]) -> Query[C, A]
pub fn[C, A]       Query::limit(Query[C, A], Int)                       -> Query[C, A]
pub fn[C, R, O]    Query::map(Query[C, R], (C) -> Selection[O])         -> Query[C, O]
pub fn[C, D, A]    Query::map_cols(Query[C, A], (C) -> D)               -> Query[D, A]
```

这些操作接收以列句柄为入参的函数，限定了谓词可访问的列。调用 `join` 扩展 `C` 之后，谓词才能引用新加入的表中的列。

| 组合操作 | 影响 |
|---|---|
| `filter` | 向 `wheres` 追加条件，并用 AND 连接 |
| `order_by` | 用本次调用的排序条件替换 `order` |
| `limit` | 设置 `limit_n` |
| `map` | 更改 `projection` 和 `decode`，从而更改 `A` |
| `map_cols` | 更改 `cols`，从而更改 `C` |
| `join` / `left_join` | 更改 `joins` 和 `cols` |
| `reduce` / `group_by` | 更改 `projection`、`group` 和 `decode` |

`map` 决定查询返回什么，`map_cols` 决定如何引用列，并保留已构建的 SQL。参见[连接](04-join.md)。

### 示例

以下示例都使用 `users` 表。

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

结果类型为 `Array[String]`。

| name |
|------|
| alice |
| carol |

`age >= 18` 排除了 `bob`，`deleted_at IS NULL` 排除了 `dave`。`map` 将投影缩减为一列，因此行类型由 `User` 变成 `String`。去掉 `map` 后，使用同样的过滤条件会返回包含所有列的 `Array[User]`。

## 表达式

```moonbit
pub struct Column[T] { tbl : String; name : String }
pub struct Expr[T](RawExpr)
```

这两个类型都携带幻影类型 `T`，只在编译期起作用。例如，它会让 `u.age.eq("eighteen")` 无法通过类型检查。

比较操作直接定义在 `Column[T]` 上，因为列通常出现在比较的左侧。需要组合更复杂的表达式时，可以调用 `Column::expr()` 得到 `Expr[T]`。

| `Column[T]` / `Expr[T]` 的操作 | SQL | 类型约束 |
|---|---|---|
| `eq(v)` / `ne(v)` | `= ?` / `<> ?` | `T : SqlEncode` |
| `gt(v)` / `gte(v)` / `lt(v)` / `lte(v)` | `> ?` 等 | `T : SqlEncode + SqlOrd` |
| `eq_col(other)` | `a."x" = b."y"` | |
| `in_([v, ..])` | `IN (?, ?)` | `T : SqlEncode` |
| `is_none()` / `is_some()` | `IS NULL` / `IS NOT NULL` | 接收方的类型参数为 `T?` |
| `asc()` / `desc()` | `ORDER BY … ASC` | `T : SqlOrd` |
| `a & b` / `a \| b` | `AND` / `OR` | 两侧都是 `Expr[Bool]` |

`Expr[Bool]` 通过 `BitAnd` 和 `BitOr` 实现 `&` 和 `|`，使用 MoonBit 的运算符优先级。SQL 生成器会补上需要的括号。

```moonbit
|> @plexus.Query::filter(u => (u.age.gte(18) | u.name.eq("root")) & u.deleted_at.is_none())
```

```sql
 WHERE (u."age" >= ? OR u."name" = ?) AND u."deleted_at" IS NULL
-- 参数 [18, "root"]
```

示例表中会保留 alice、bob 和 carol。`root` 匹配不到记录，`OR` 放宽了年龄条件，使 bob 入选，dave 仍被软删除条件排除。

可空列也支持比较和排序。这使 `ORDER BY submitted_at DESC` 等查询可以使用类型为 `T?` 的列。

## 选择返回值

```moonbit
pub fn[T : SqlDecode] sel(Column[T]) -> Selection[T]
pub fn[A : SqlDecode, B : SqlDecode] sel2(Column[A], Column[B]) -> Selection[(A, B)]
pub fn[A : SqlDecode, B : SqlDecode, C : SqlDecode] sel3(Column[A], Column[B], Column[C]) -> Selection[(A, B, C)]
```

四列或更多的投影可以用 `zip` 和 `into2` 或 `into3` 组合出来。

```moonbit
|> @plexus.Query::map(u => @plexus.sel2(u.id, u.name).into2((id, name) => Summary::{ id, name }))
```

省略 `map` 时，查询投影表的 `all`，并将结果解码为表的实体类型。使用领域类型定义的表会直接返回领域值。

## 生成 SQL

```moonbit
pub fn[C, A] Query::to_sql(
  Query[C, A],
  dialect? : Dialect,   // Sqlite (既定) | Postgres
) -> (String, Array[SqlValue]) raise StatementError
```

参数顺序遵循 SQL 文本的顺序。第 n 个占位符对应第 n 个参数，因此同一查询可以使用 `$1` 风格的编号占位符或 `?` 风格的位置占位符。

`run`、`one` 和 `first` 会按照执行器指定的方言调用 `to_sql`。需要记录 SQL 或在没有数据库的情况下编写测试时，可以直接调用它。

SQL 生成阶段的错误属于 `StatementError`。

| 错误 | 说明 |
|---|---|
| `DuplicateAlias(tbl~)` | 同一查询中有两个表使用同一个别名 |
| 其他语句错误 | 参见 [DML](03-dml.md) |

---

[← 表](01-table.md) · [DML →](03-dml.md)
