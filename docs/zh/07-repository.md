# 7. 仓储模式

[← 执行](06-execution.md) · [模式与迁移 →](08-schema.md)

仓储层由应用代码自行编写，本章通过示例介绍如何基于 Plexus 实现仓储模式。

> 以下代码用于演示实现模式；关于 `e2etests/annotated_schema` 中的两个实际实体，可参阅[设计笔记](09-design.md)。

## 以 MoonBit trait 定义接口

由于 MoonBit trait 的方法不支持各自引入独立的类型参数，这里为每个领域聚合定义专用接口。这样做也能直接用领域语言表达查询意图，例如用 `unassigned` 表示查询未分配的工单，调用方无需拼装通用的 `find_by(criteria)` 条件。

```moonbit
// 领域接口，使用领域词汇，可独立于 Plexus 定义。
pub(open) trait TicketRepository {
  async fn find(Self, Int) -> Ticket?
  async fn save(Self, Ticket) -> Unit
  async fn unassigned(Self) -> Array[Ticket]
}

// 适配器适用于任意驱动，持有该连接的 Tx。
struct SqlTickets[D] {
  db : @plexus.Tx[D]
}

pub fn[D] SqlTickets::new(db : @plexus.Tx[D]) -> SqlTickets[D] {
  { db, }
}

pub impl[D : @plexus.Driver] TicketRepository for SqlTickets[D] with fn find(self, id) {
  (ticket_query() |> @plexus.Query::filter(j => j.ticket.id.eq(id))).first(self.db)
}
```

**`impl` 必须标记为 `pub`**，否则包外调用方会收到 `"no impl is defined"` 错误。仓储结构体持有 `Tx[D]`，这样 `save` 既可独立开启事务，也能加入外层已有的事务（详见[执行与事务](06-execution.md)）。

## 将领域聚合拆分到多张表

对于经历多个生命周期阶段的领域聚合，可以将其拆分为一张基础表和若干张阶段表。基础表存放实体的固有字段，各阶段表只记录对应阶段确立的事实；所有列均声明为 NOT NULL，并通过外键链约束阶段的先后顺序：

```
tickets(id, subject)
ticket_assignments(ticket_id -> tickets.id, assignee)
ticket_closures(ticket_id -> ticket_assignments.ticket_id, resolution)
```

`find` 通过一条包含两次外连接的查询即可完成：

```moonbit
pub struct TicketJoin {
  ticket     : TicketCols
  assignment : @plexus.Nullable[AssignmentCols, AssignmentRow]
  closure    : @plexus.Nullable[ClosureCols, ClosureRow]
}

pub fn ticket_query() -> @plexus.Query[TicketJoin, Ticket] {
  @plexus.from(TicketRow::table())
  |> @plexus.Query::left_join(AssignmentRow::table(), (t, a) => t.id.eq_col(a.ticket_id))
  |> @plexus.Query::left_join(ClosureRow::table(), (c, cl) => c.0.id.eq_col(cl.ticket_id))
  |> @plexus.Query::map_cols(c => { ticket: c.0.0, assignment: c.0.1, closure: c.1 })
  |> @plexus.Query::map(j => TicketRow::all(j.ticket)
    .zip(j.assignment.row())
    .zip(j.closure.row())
    .map(assemble))
}
```

通过 `map_cols` 集中展开嵌套元组后，后续便能直接使用 `j.assignment` 这类具名字段。此时仅凭各阶段行是否存在就能判断聚合所处的状态，无需额外的状态列：

```moonbit
fn assemble(
  parts : ((TicketRow, AssignmentRow?), ClosureRow?),
) -> Ticket raise @plexus.DecodeError {
  let ((base, assignment), closure) = parts
  match (assignment, closure) {
    (None, None) => Open(id=base.id, subject=base.subject)
    (Some(a), None) => Assigned(id=base.id, subject=base.subject, assignee=a.assignee)
    (Some(a), Some(c)) =>
      Closed(id=base.id, subject=base.subject, assignee=a.assignee, resolution=c.resolution)
    // 外键保证数据库里的 closure 总有对应的 assignment。
    // 类型无法表达这个约束，因此仍需要处理这个分支。
    (None, Some(_)) => raise @plexus.Malformed("ticket \{base.id}: closed but never assigned")
  }
}
```

| 返回的行 | 重建后的聚合 |
|---|---|
| 只有基础行 | `Open(id=1, subject="printer on fire")` |
| 基础行和 assignment | `Assigned(..., assignee="dana")` |
| 三行齐全 | `Closed(..., resolution="unplugged it")` |

例如，要查询未分配的工单，只需检查分配阶段的行是否缺失：

```moonbit
|> @plexus.Query::filter(j => j.assignment.col(a => a.ticket_id).is_none())
// -> WHERE ta."ticket_id" IS NULL
```

## 保存领域聚合

各阶段行记录的是已经发生的事实。保存聚合时，先查出数据库中的当前状态，再补插缺失的阶段行即可：

```moonbit
pub impl[D : @plexus.Driver] TicketRepository for SqlTickets[D] with fn save(self, ticket) {
  @plexus.transaction(self.db, conn => {
    let id = ticket.id()
    let before = self.find(id)
    if before is None {
      @plexus.insert(TicketRow::table(), { id, subject: ticket.subject() }).run(conn) |> ignore
    }
    let recorded_assignee = match before { Some(t) => t.assignee(); None => None }
    if ticket.assignee() is Some(assignee) && recorded_assignee is None {
      @plexus.insert(AssignmentRow::table(), { ticket_id: id, assignee }).run(conn) |> ignore
    }
    let recorded_resolution = match before { Some(t) => t.resolution(); None => None }
    if ticket.resolution() is Some(resolution) && recorded_resolution is None {
      @plexus.insert(ClosureRow::table(), { ticket_id: id, resolution }).run(conn) |> ignore
    }
  })
}
```

| 操作 | 发出的语句 |
|---|---|
| 保存新的 `Open` | `INSERT INTO "tickets" ("id", "subject")` |
| 从 `Open` 转为 `Assigned` | `INSERT INTO "ticket_assignments" ("ticket_id", "assignee")` |
| 中途失败 | `["BEGIN", "QUERY", "EXEC", "ROLLBACK"]` |

当状态推进时，只需追加对应的阶段行。具体如何将领域聚合映射到这些表，则完全由应用的业务规则决定。

## 组装仓储

```moonbit
let db = @plexus.Tx::new(@sqlite.Sqlite::open("app.db"))
let tickets = SqlTickets::new(db)
let users = SqlUsers::new(db)

@plexus.transaction(db, _ => {
  tickets.save(a)
  users.save(b)
})   // 一次 BEGIN、一次 COMMIT
```

**每条连接共享同一个 `Tx`**：共用同一条连接的仓储应当共享同一个 `Tx` 实例，以便共享事务嵌套深度。如果各自持有独立的 `Tx`，同一条连接可能会连续收到两次 `BEGIN`，SQLite 会拒绝第二次请求。共享同一个 `Tx` 后，在事务回调里直接调用组装好的仓储实例即可，无需重新构造。

## 测试

由于仓储适配器接受任意实现了 `@plexus.Driver` 的类型 `D`，单元测试可以直接传入用于记录调用的测试驱动，验证应用发出的语句序列，无需启动真实数据库或准备测试数据：

```moonbit
let db = @fake.FakeDb::new(counts=[1, 1])
let repo = SqlTickets::new(@plexus.Tx::new(db))
repo.save(Open(id=1, subject="printer on fire"))
db.log  // ["BEGIN", "QUERY", "EXEC", "COMMIT"]
```

---

[← 执行](06-execution.md) · [模式与迁移 →](08-schema.md)
