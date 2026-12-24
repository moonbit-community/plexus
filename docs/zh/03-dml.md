# 3. DML 与数据写入

[← 查询](02-query.md) · [连接 →](04-join.md)

与 `Query` 一样，三类写入语句也都基于 `Table` 构建成纯数据值，直到调用 `run` 时才真正向数据库执行。

## 类型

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

`Insert` 在构造时会直接用表的 `Binding` 完成行数据编码，之后不再需要列句柄，因此没有 `Cols` 类型参数。`Update` 和 `Delete` 则保留了 `Cols`，方便沿用与查询构建器一致的方式来编写过滤条件和赋值表达式。

## 构造语句

```moonbit
pub fn[C, R] insert(Table[C, R], R) -> Insert
pub fn[C, R] insert_many(Table[C, R], Array[R]) -> Insert
pub fn[C, R] insert_except(Table[C, R], R, omit~ : Array[String]) -> Insert

pub fn[C, R] update(Table[C, R], (C) -> Expr[Bool]) -> Update[C]
pub fn[C, R] update_all(Table[C, R]) -> Update[C]

pub fn[C, R] delete(Table[C, R], (C) -> Expr[Bool]) -> Delete[C]
pub fn[C, R] delete_all(Table[C, R]) -> Delete[C]
```

为了避免漏写条件导致误改或误删整张表，`update` 和 `delete` 在构造时**强制要求传入过滤谓词**。如果确实要操作全表，请显式调用 `update_all` 或 `delete_all`。

```moonbit
@plexus.insert(User::table(), user)
@plexus.insert_except(User::table(), user, omit=["id"])  // 由数据库分配自增键
@plexus.insert_many(User::table(), [a, b, c])            // 生成一条语句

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

### 写入示例

假设表中的初始数据如下：

| id | name | age | deleted_at |
|---:|------|----:|------------|
| 1 | alice | 30 | *NULL* |
| 2 | bob | 17 | *NULL* |
| 3 | carol | 42 | *NULL* |

执行 `update(users(), u => u.id.eq(2)) |> set(u => u.name, "robert")` 时，生成的绑定参数为 `["robert", 2]`，`run` 返回受影响行数 `1`：

| id | name | age | deleted_at |
|---:|------|----:|------------|
| 1 | alice | 30 | *NULL* |
| 2 | **robert** | 17 | *NULL* |
| 3 | carol | 42 | *NULL* |

接着执行 `delete(users(), u => u.age.lt(18))`，绑定参数为 `[18]`，`run` 返回 `1`：

| id | name | age | deleted_at |
|---:|------|----:|------------|
| 1 | alice | 30 | *NULL* |
| 3 | carol | 42 | *NULL* |

**注意 `UPDATE` 的参数顺序**：构造 `update` 时虽然先传入了 `WHERE` 谓词，但最终 SQL 中 `SET` 位于 `WHERE` 之前。由于参数按文本顺序绑定，`"robert"` 会排在 `2` 前面。

`insert_many` 会把多行数据合并为一条 INSERT 语句，并按顺序展平为驱动所需的一组绑定参数。

`insert_except` 会从表的 `Binding` 中剔除指定列，并保持其余列的声明顺序。常见场景是跳过实体的 `id` 字段，交由数据库自动分配自增主键。

## 添加条件和赋值

```moonbit
pub fn[C, T : SqlEncode] Update::set(Update[C], (C) -> Column[T], T) -> Update[C]
pub fn[C] Update::filter(Update[C], (C) -> Expr[Bool]) -> Update[C]
pub fn[C] Delete::filter(Delete[C], (C) -> Expr[Bool]) -> Delete[C]
```

`set` 通过列句柄指定待更新的列，传入的值必须与该列的类型匹配。后续追加的 `filter` 会以 `AND` 连接到构造语句时提供的初始条件上。

## 生成 SQL

```moonbit
pub fn Insert::to_sql(Insert, dialect? : Dialect) -> (String, Array[SqlValue]) raise StatementError
pub fn[C] Update::to_sql(Update[C], dialect? : Dialect) -> (String, Array[SqlValue]) raise StatementError
pub fn[C] Delete::to_sql(Delete[C], dialect? : Dialect) -> (String, Array[SqlValue])
```

`Delete::to_sql` 不会抛出错误，因为无条件的 DELETE 已经由 `delete_all` 明确放行。

`Update` 会先收集 SET 子句的参数，再收集 WHERE 子句的参数，与生成的 SQL 文本顺序一致。

## 语句错误

| 情况 | 错误 |
|---|---|
| 插入零行 | `EmptyInsert(table~)` |
| 单行值数量与绑定列数不符 | `ArityMismatch(table~, expected~, got~)` |
| UPDATE 缺少赋值 | `EmptyUpdate(table~)` |
| 同一查询的两个表使用相同的别名 | `DuplicateAlias(tbl~)` |

以上四种 `StatementError` 都会在生成语句阶段被捕获；数据库执行期间返回的错误则归类为 `DbError`，详见[执行](06-execution.md)。

## 写入领域实体

`insert` 接收的参数类型与表的行类型 `R` 一致。因此通过 `table_of` 构造的表可以直接传入领域实体，底层会借助 `Binding::contramap` 自动将其转为扁平的数据库行：

```moonbit
@plexus.insert(orders(), Submitted(id=2, items=1, submitted_at="2026-08-01"))
```

```sql
INSERT INTO "orders" ("id", "items", "status", "submitted_at", "tracking")
 VALUES (?, ?, ?, ?, ?)
```

记录中需要留空的字段，由 `Order::to_row` 统一填充为 NULL。

---

[← 查询](02-query.md) · [连接 →](04-join.md)
