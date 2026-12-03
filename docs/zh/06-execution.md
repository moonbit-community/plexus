# 6. 执行与事务

[← 聚合](05-aggregate.md) · [仓储 →](07-repository.md)

前面各章介绍了如何构建与 SQL 方言无关的查询。本章介绍如何把生成的 SQL 文本和有序参数交给驱动执行。

## Executor 与 Driver

```moonbit
pub(open) trait Executor {
  async fn query(Self, String, Array[SqlValue], columns~ : Int) -> Array[Array[SqlValue]] raise DbError
  async fn execute(Self, String, Array[SqlValue]) -> Int raise DbError
  fn dialect(Self) -> Dialect
}

pub(open) trait Driver : Executor {
  async fn begin(Self) -> Unit raise DbError
  async fn commit(Self) -> Unit raise DbError
  async fn rollback(Self) -> Unit raise DbError
}
```

`Executor` 提供执行语句所需的操作，接收 SQL 文本和参数，并声明使用的方言。`Driver` 在此基础上增加了事务控制。

`run`、`one` 和 `first` 只需要 `Executor`。事务内的查询也通过这一接口执行，所以语句执行代码不需要管理提交或回滚。事务状态由 `Tx` 管理。

每个驱动实例对应一条连接。连接池可以在此层之外管理多条连接。

`columns~` 指明每行预期返回的值数。能从结果获取列数的驱动可以忽略它。SQLite 驱动用它确定读取的范围。

### 异步接口

SQLite 驱动使用同步调用，PostgreSQL 驱动需要等待异步 I/O。MoonBit 的异步函数只能在异步上下文里调用，因此 trait 将方法声明为 `async`，同步驱动仍然可以用普通 `fn` 来实现这些方法。

`run`、`one`、`first` 和 `transaction` 均为异步函数，可从 `async fn main`、`async test` 或其他异步函数调用。

项目使用标准库的 `moonbitlang/core/async`。仓库中的数据库驱动和异步测试以 `native` 为构建和验证目标。

## 执行语句

```moonbit
pub async fn[E : Executor, C, A] Query::run(Query[C, A], E)   -> Array[A]
pub async fn[E : Executor, C, A] Query::one(Query[C, A], E)   -> A
pub async fn[E : Executor, C, A] Query::first(Query[C, A], E) -> A?

pub async fn[E : Executor]    Insert::run(Insert, E)    -> Int
pub async fn[E : Executor, C] Update::run(Update[C], E) -> Int
pub async fn[E : Executor, C] Delete::run(Delete[C], E) -> Int
```

| 操作 | 返回值 | 行数错误 |
|---|---|---|
| `run` | 全部结果行 | |
| `one` | 恰好一行 | 零行抛出 `NotFound(sql~)`，多行抛出 `TooManyRows(sql~, got~)` |
| `first` | 第一行，若存在 | |
| DML 的 `run` | 受影响的行数 | |

以领域实体定义的表直接返回领域值。

```moonbit
@plexus.from(orders()).run(db)
// => [Shipped(id=1, items=3, submitted_at="2026-08-01", tracking="ZZ123"),
//     Draft(id=2, items=1)]
```

## 事务

```moonbit
pub struct Tx[D] {
  db : D
  mut depth : Int        // 0 表示没有活动事务，下一个作用域执行 BEGIN
  mut failure : Error?   // 嵌套事务失败的原因
}

pub fn[D] Tx::new(D) -> Tx[D]
pub fn[D] Tx::driver(Tx[D]) -> D
pub fn[D] Tx::is_open(Tx[D]) -> Bool

pub async fn[D : Driver, A] transaction(Tx[D], async (Tx[D]) -> A) -> A
```

事务体是可以 `raise` 的异步函数，直接使用 MoonBit 的错误机制。

```moonbit
let db = @plexus.Tx::new(driver)

@plexus.transaction(db, conn => {
  let removed = @plexus.delete(orders(), o => o.id.eq(2)).run(conn)
  let added = @plexus.insert(orders(), Submitted(id=2, items=1, submitted_at=at)).run(conn)
  (removed, added)
})
```

事务组合操作会管理 begin、commit 和 rollback。事务体提前抛出错误时，连接会尝试回滚。

```mermaid
flowchart LR
    B["begin"] --> BODY["body(conn)"]
    BODY -->|"返回"| C["commit"] --> R1["结果"]
    BODY -->|"raise"| RB["rollback"] --> R2["重新抛出原错误"]
    B -->|"raise"| R3["直接传播错误<br/>无需回滚"]
```

- 事务体成功返回时执行 COMMIT。事务体抛出错误时执行 ROLLBACK，并重新抛出原错误。
- 回滚失败时仍然保留原错误。
- `begin` 失败时，事务尚未开启，因此不会发送 ROLLBACK。

测试覆盖这三种情况，对应的调用记录分别是 `["BEGIN", "EXEC", "EXEC", "COMMIT"]`、`["BEGIN", "EXEC", "ROLLBACK"]` 和 `[]`。

### Tx 如何支持嵌套

`Tx` 持有驱动及当前的事务嵌套深度。一条连接上的多个操作可以共享同一笔事务。

最外层发送 BEGIN 和 COMMIT。内层只运行自己的事务体，因此两个各自要求原子性的操作可以一起运行在同一笔事务中。

```moonbit
@plexus.transaction(db, _ => {
  tickets.save(a)   // save 使用事务封装自己的操作
  users.save(b)     // 这两个操作都加入外层事务
})
// => ["BEGIN", "QUERY", "EXEC", "QUERY", "EXEC", "COMMIT"]
```

同一个 `save` 单独运行时会成为最外层，并自行管理事务。仓储在组装时接收 `Tx`，调用方无需为每次操作额外传入事务参数。

使用同一条连接的仓储应当共享同一个 `Tx`。如果给同一条连接创建两个独立的 `Tx`，它们可能连续发送两次 BEGIN，SQLite 会拒绝第二次。

### 内层失败与回滚

嵌套事务不使用保存点。内层失败时，整个事务会被标记为只能回滚。即使外层捕获该错误后成功返回，最外层也会拒绝提交。

```mermaid
flowchart LR
    N["内层事务体抛出错误"] --> P["标记为仅可回滚<br/>保存原因"] --> U["重新抛出"]
    U -->|"外层事务体捕获错误<br/>正常返回"| X["ROLLBACK<br/>抛出 RollbackOnly(cause~)"]
    U -->|"直接传播错误"| Y["ROLLBACK<br/>重新抛出原错误"]
```

`RollbackOnly` 携带阻止提交的原始错误，避免一笔操作只提交成功的部分。回滚标记属于当前事务，下一笔事务会重新开始。

`Tx` 跟踪单条连接在同一调用链上的嵌套位置。并行任务应各用自己的连接和 `Tx`。

## 错误类型

```moonbit
pub(all) suberror DbError {
  ConnectionFailed(String)
  QueryFailed(sql~ : String, message~ : String)
  NotFound(sql~ : String)
  TooManyRows(sql~ : String, got~ : Int)
  RollbackOnly(cause~ : Error)
}
```

`DbError` 对应连接或数据库执行错误。[`StatementError`](03-dml.md) 对应生成 SQL 时发现的语句错误。`DecodeError` 表示存储的值无法解码为实体声明的类型。

## 内置驱动

| 包 | 依赖 |
|---|---|
| `@fake`（`plexus/driver/fake`） | 无数据库依赖。记录执行语句并返回预设结果 |
| `@sqlite`（`plexus/driver/sqlite`） | [`moonbit-community/sqlite3`](https://github.com/moonbit-community/sqlite3.mbt) |
| `@postgres`（`plexus/driver/postgres`） | [`moonbit-community/postgres`](https://github.com/moonbit-community/postgres.mbt) |

```moonbit
@sqlite.with_connection(":memory:", db => {
  let tickets = @plexus.from(TicketRow::table()).run(db)
  ...
})

@postgres.with_connection(
  @postgres.config(host="localhost", user="app", database="plexus"),
  db => {
    let tickets = @plexus.from(TicketRow::table()).run(db)
    ...
  },
)
```

PostgreSQL 的 `Client` 接收语句，`ClientExecutor` 驱动底层协议。`with_connection` 启动执行器，等待连接就绪，并在回调结束时关闭连接。

驱动在 `SqlValue` 和 PostgreSQL 的协议值之间转换。发送参数时，服务器为占位符指定类型，Plexus 根据目标宽度编码 `VInt(Int64)`。读取结果时，行描述提供每列的类型，驱动据此构造对应的 `SqlValue`。Plexus 的解码器根据构造器匹配值。对于日期、时间戳、UUID 等没有对应 `SqlValue` 的 PostgreSQL 类型，驱动会报告类型名。可以在查询中使用 `submitted_at::text` 等显式转换。

### SQLite 如何读取列

早期的 `moonbit-community/sqlite3` 只能按调用方指定的类型返回值，无法报告值的实际类型或保留 NULL。比如按 `Int` 读取 NULL 会得到 `0`。当时的解决办法是让 SELECT 为每个表达式生成 `typeof(e), e` 两列，再由驱动折叠结果。驱动通过 `RowShape` 请求这种投影。

`0.2.0` 引入了同时表示类型和 NULL 的 `Value`。

```moonbit
pub(all) enum Value { Null; Integer(Int64); Real(Double); Text(String); Blob(Bytes) }
```

`Value` 实现 `Bind` 和 `Column`，读写都能保留 SQLite 的存储类别，因此无需成对生成 SELECT 列，也无需 `RowShape`。`query` 仍接收 `columns~` 作为结果列数。

返回的是值实际使用的存储类别。比如声明为 `INTEGER` 的列若存入了文本，驱动会读出文本。

写入时，驱动将 `VNull` 绑定为 `Value::Null`。早期绑定只支持省略参数，由 SQLite 将未绑定的参数视为 NULL。

### 无数据库测试

`@fake.FakeDb` 实现同样的 trait，并记录收到的执行请求。

```moonbit
pub fn FakeDb::new(
  results? : Array[Array[Array[SqlValue]]],  // 按顺序返回给各次 query 调用
  counts? : Array[Int],                      // 按顺序返回给各次 execute 调用
  dialect? : Dialect,
) -> FakeDb

pub fn FakeDb::fail(FakeDb, String, after? : Int) -> Unit
```

```moonbit
let db = @fake.FakeDb::new(counts=[1, 1])
let repo = SqlTickets::new(@plexus.Tx::new(db))
repo.save(Open(id=1, subject="printer on fire"))
db.log  // ["BEGIN", "QUERY", "EXEC", "COMMIT"]
```

`results` 或 `counts` 耗尽后，驱动分别返回空结果集和 0 行。测试只需为关心的语句准备返回值。`fail(message, after~)` 可以注入一次失败，比如让事务中的第二条写入失败，再检查是否发出回滚。`begin`、`commit` 和 `rollback` 不计入故障次数，也不会触发注入的错误，以保留测试关注的原始错误。

---

[← 聚合](05-aggregate.md) · [仓储 →](07-repository.md)
