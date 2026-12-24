# 6. 执行与事务

[← 聚合](05-aggregate.md) · [仓储 →](07-repository.md)

前面几章介绍了如何构造与 SQL 方言无关的查询，本章接着说明如何将生成的 SQL 文本与有序参数交给数据库驱动执行。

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

`Executor` 负责执行 SQL 语句，它接收 SQL 文本和参数，并声明对应的方言；`Driver` 在此基础上补充了事务控制方法。

`run`、`one` 和 `first` 只依赖 `Executor`。事务内的查询同样通过这一接口执行，因此执行语句的代码无需关心提交或回滚，事务状态统一由 `Tx` 管理。

每个驱动实例对应一条数据库连接，连接池可在这一层之外管理多条连接。参数 `columns~` 用于指明每行预期返回的列数：能够自行从结果集获取列数的驱动可以忽略它，SQLite 驱动则据此确定读取范围。

### 异步接口

SQLite 驱动是同步调用的，而 PostgreSQL 驱动需要等待异步 I/O。由于 MoonBit 的异步函数只能在异步上下文中调用，trait 将这些方法统一声明为 `async`；同步驱动仍可直接用普通 `fn` 实现。

`run`、`one`、`first` 和 `transaction` 都是异步函数，可在 `async fn main`、`async test` 或其他异步函数中调用。本项目使用标准库的 `moonbitlang/core/async`，仓库中的数据库驱动与异步测试均以 `native` 为构建和验证目标。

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
| `first` | 第一行（若存在） | |
| DML 的 `run` | 受影响的行数 | |

对于映射到领域实体的表，查询会直接返回领域值：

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

事务体是一个可 `raise` 的异步函数，直接使用 MoonBit 原生的错误处理机制：

```moonbit
let db = @plexus.Tx::new(driver)

@plexus.transaction(db, conn => {
  let removed = @plexus.delete(orders(), o => o.id.eq(2)).run(conn)
  let added = @plexus.insert(orders(), Submitted(id=2, items=1, submitted_at=at)).run(conn)
  (removed, added)
})
```

`transaction` 负责管理 begin、commit 和 rollback，当事务体提前抛出错误时会自动尝试回滚：

```mermaid
flowchart LR
    B["begin"] --> BODY["body(conn)"]
    BODY -->|"返回"| C["commit"] --> R1["结果"]
    BODY -->|"raise"| RB["rollback"] --> R2["重新抛出原错误"]
    B -->|"raise"| R3["直接传播错误<br/>无需回滚"]
```

- 事务体正常返回时执行 COMMIT；抛出错误时执行 ROLLBACK，并将原错误重新抛出。
- 即使回滚过程本身失败，仍会保留并抛出原错误。
- 如果 `begin` 阶段就失败了，事务尚未开启，不会发送 ROLLBACK。

测试覆盖了上述三种情况，对应的调用记录分别为 `["BEGIN", "EXEC", "EXEC", "COMMIT"]`、`["BEGIN", "EXEC", "ROLLBACK"]` 和 `[]`。

### Tx 如何支持嵌套

`Tx` 持有底层驱动以及当前的事务嵌套深度，使同一条连接上的多个操作可以共享同一笔事务。只有最外层的 `transaction` 会发送 `BEGIN` 和 `COMMIT`，内层只直接运行事务体。这样一来，多个各自要求原子性的操作就能合并到同一笔事务中：

```moonbit
@plexus.transaction(db, _ => {
  tickets.save(a)   // save 使用事务封装自己的操作
  users.save(b)     // 这两个操作都加入外层事务
})
// => ["BEGIN", "QUERY", "EXEC", "QUERY", "EXEC", "COMMIT"]
```

当 `save` 单独调用时，它自身就是最外层，会自动开启并提交事务。由于仓储在初始化时已经持有了 `Tx`，调用方无需在每次操作时显式传递事务参数。

**每条连接共享同一个 `Tx`**：共用同一条连接的仓储应当共享同一个 `Tx` 实例。若为同一条连接创建两个独立的 `Tx`，它们可能连续发送两次 `BEGIN`，导致 SQLite 拒绝第二次请求。

### 内层失败与回滚

嵌套事务不使用保存点（savepoint），因此内层事务无法单独撤销自己的写入。一旦内层事务失败，整个事务就会被标记为**仅可回滚（rollback-only）**；即使外层捕获了该错误并正常返回，最外层在结束时依然会拒绝提交：

```mermaid
flowchart LR
    N["内层事务体抛出错误"] --> P["标记为仅可回滚<br/>保存原因"] --> U["重新抛出"]
    U -->|"外层事务体捕获错误<br/>正常返回"| X["ROLLBACK<br/>抛出 RollbackOnly(cause~)"]
    U -->|"直接传播错误"| Y["ROLLBACK<br/>重新抛出原错误"]
```

`RollbackOnly` 会携带导致回滚的原始错误，防止一笔事务被部分提交。该回滚标记仅作用于当前事务，下一笔事务开始时会重置。

**不要在并发任务间共享 `Tx`**：`Tx` 只跟踪单条连接在当前调用链中的嵌套层级，并发任务应各自使用独立的连接和 `Tx`。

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

Plexus 按发生阶段区分三类错误：

- **`DbError`**：连接失败或数据库执行阶段的错误（如查询失败、行数不符、事务仅可回滚等）。
- **[`StatementError`](03-dml.md)**：生成 SQL 阶段发现的语句构造错误，在发往数据库之前就会抛出。
- **`DecodeError`**：读取结果时，数据库返回的值无法解码为实体声明的类型。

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

在 PostgreSQL 驱动中，`Client` 负责接收语句，`ClientExecutor` 负责驱动底层协议。`with_connection` 会启动执行器、等待连接就绪，并在回调结束后自动关闭连接。

驱动的核心职责是在 `SqlValue` 与 PostgreSQL 协议值之间完成双向转换：

- **发送参数**：服务端会告知各占位符的期望类型，驱动据此按目标位宽编码 `VInt(Int64)`。
- **读取结果**：行描述信息提供每列的类型，驱动据此构造对应的 `SqlValue` 变体，再由 Plexus 解码器按构造器直接匹配取值，避免猜测类型导致静默错误。
- **未内置映射的类型**：对于日期、时间戳、UUID 等 `SqlValue` 尚未直接覆盖的 PostgreSQL 类型，驱动会报错并给出类型名；遇到这类列时，可在查询中显式转换（例如 `submitted_at::text`）。

### SQLite 如何读取列

早期版本的 `moonbit-community/sqlite3` 只能按调用方指定的类型读取值，无法得知值的实际存储类型，也无法区分 NULL（例如按 `Int` 读取 NULL 会得到 `0`）。为此，Plexus 曾通过 `RowShape` 让 SELECT 为每个表达式成对生成 `typeof(e), e` 两列，再由驱动将两列折叠还原。

`0.2.0` 版本引入了能同时表达类型与 NULL 的 `Value`：

```moonbit
pub(all) enum Value { Null; Integer(Int64); Real(Double); Text(String); Blob(Bytes) }
```

`Value` 实现了 `Bind` 和 `Column`，在读写两侧都能保留 SQLite 的存储类别，因此不再需要成对生成 SELECT 列，也移除了 `RowShape`（`query` 仍接收 `columns~` 以确定结果列数）。

读取结果反映的是值在 SQLite 中的实际存储类别。例如，声明为 `INTEGER` 的列若存入了文本，驱动读出的依然是文本。写入时，驱动会将 `VNull` 直接绑定为 `Value::Null`，而不再像早期那样靠省略参数让 SQLite 默认补 NULL。

### 无数据库测试

`@fake.FakeDb` 实现了相同的 trait，并会记录收到的所有执行请求：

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

预设的 `results` 或 `counts` 耗尽后，驱动会分别返回空结果集和 0 行，因此测试只需为关心的语句准备返回值即可。借助 `fail(message, after~)` 可以定点注入一次失败，例如让事务中的第二条写入出错，再验证是否触发了回滚。`begin`、`commit` 和 `rollback` 既不计入次数，也不会触发注入的错误，以确保测试能观察到预期的原始错误。

---

[← 聚合](05-aggregate.md) · [仓储 →](07-repository.md)
