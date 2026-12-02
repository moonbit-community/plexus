# 3. DML 与数据写入

[← 查询](02-query.md) · [连接 →](04-join.md)

三类写入语句与 `Query` 一样，都从 `Table` 构建为值，调用 `run` 时才执行。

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

`Insert` 用表的 `Binding` 编码行数据之后，就不再需要列句柄，因此没有 `Cols` 参数。`Update` 和 `Delete` 保留该参数，用于通过与查询构建器相同的列句柄编写谓词和赋值表达式。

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

`update` 和 `delete` 要求在构造时提供谓词，以防漏写条件而修改整张表。需要操作所有行时，显式调用 `update_all` 或 `delete_all`。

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

初始数据如下。

| id | name | age | deleted_at |
|---:|------|----:|------------|
| 1 | alice | 30 | *NULL* |
| 2 | bob | 17 | *NULL* |
| 3 | carol | 42 | *NULL* |

`update(users(), u => u.id.eq(2)) |> set(u => u.name, "robert")` 的参数是 `["robert", 2]`，`run` 返回 `1`。

| id | name | age | deleted_at |
|---:|------|----:|------------|
| 1 | alice | 30 | *NULL* |
| 2 | **robert** | 17 | *NULL* |
| 3 | carol | 42 | *NULL* |

`delete(users(), u => u.age.lt(18))` 的参数是 `[18]`，`run` 返回 `1`。

| id | name | age | deleted_at |
|---:|------|----:|------------|
| 1 | alice | 30 | *NULL* |
| 3 | carol | 42 | *NULL* |

UPDATE 中虽然先传入了谓词，但 SQL 的 SET 位于 WHERE 前面，按文本顺序绑定的 `"robert"` 也就排在 `2` 前面。

`insert_many` 将多行合并成一条语句，为驱动生成一组有序的绑定参数。

`insert_except` 从表的绑定中移除指定的列，并保留其他列的声明顺序。典型用法是让数据库为实体的 `id` 字段分配自增主键。

## 添加条件和赋值

```moonbit
pub fn[C, T : SqlEncode] Update::set(Update[C], (C) -> Column[T], T) -> Update[C]
pub fn[C] Update::filter(Update[C], (C) -> Expr[Bool]) -> Update[C]
pub fn[C] Delete::filter(Delete[C], (C) -> Expr[Bool]) -> Delete[C]
```

`set` 通过表的列句柄选择要赋值的列，传入值的类型必须与列类型相匹配。额外的 `filter` 会用 AND 与构造语句时提供的条件连接。

## 生成 SQL

```moonbit
pub fn Insert::to_sql(Insert, dialect? : Dialect) -> (String, Array[SqlValue]) raise StatementError
pub fn[C] Update::to_sql(Update[C], dialect? : Dialect) -> (String, Array[SqlValue]) raise StatementError
pub fn[C] Delete::to_sql(Delete[C], dialect? : Dialect) -> (String, Array[SqlValue])
```

`Delete::to_sql` 不抛出错误。`delete_all` 明确允许生成不带谓词的 DELETE。

`Update` 先生成 SET 的参数，再生成 WHERE 的参数，与 SQL 的文本顺序保持一致。

## 语句错误

| 情况 | 错误 |
|---|---|
| 插入零行 | `EmptyInsert(table~)` |
| 行的值数与绑定的列数不符 | `ArityMismatch(table~, expected~, got~)` |
| UPDATE 缺少赋值 | `EmptyUpdate(table~)` |
| 同一查询的两个表使用相同的别名 | `DuplicateAlias(tbl~)` |

这四种 `StatementError` 都会在构建语句时发现。数据库返回的失败归为 `DbError`，详见[执行](06-execution.md)。

## 写入领域实体

`insert` 接收表的行类型 `R`。用 `table_of` 构建的表可以直接接收领域实体，再通过 `Binding::contramap` 将其转换为扁平行值。

```moonbit
@plexus.insert(orders(), Submitted(id=2, items=1, submitted_at="2026-08-01"))
```

```sql
INSERT INTO "orders" ("id", "items", "status", "submitted_at", "tracking")
 VALUES (?, ?, ?, ?, ?)
```

行中需要的 NULL 由 `Order::to_row` 统一填充。

---

[← 查询](02-query.md) · [连接 →](04-join.md)
