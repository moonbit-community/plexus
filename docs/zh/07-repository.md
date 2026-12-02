# 7. 仓储模式

[← 执行](06-execution.md) · [模式与迁移 →](08-schema.md)

仓储是由应用编写的代码。本章展示如何用 Plexus 实现仓储。

> 下列代码用于说明模式。关于 `e2etests/annotated_schema` 中的两个实体，见[设计笔记](09-design.md)。

## 以 MoonBit trait 定义接口

MoonBit trait 的方法无法引入自己的类型参数，因此这里为每个领域聚合定义专用接口。例如，「未分配」可以用 `unassigned` 明确表达，调用方无需拼装通用的 `find_by(criteria)` 条件。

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

`impl` 需要标记为 `pub`，以便包外调用方使用该实现。

仓储字段使用 `Tx[D]`，这样 `save` 既可以单独管理事务，也可以加入已有事务。参见[执行与事务](06-execution.md)。

## 将领域聚合分布到多张表中

可以为跨多个阶段的领域聚合建立一张基础表和多张阶段表。基础表保存实体的固定数据，阶段表只保存该阶段确定的事实。所有列都使用 NOT NULL，并用外键链保证阶段的顺序。

```
tickets(id, subject)
ticket_assignments(ticket_id -> tickets.id, assignee)
ticket_closures(ticket_id -> ticket_assignments.ticket_id, resolution)
```

`find` 通过一条语句完成，其中包含两次外连接。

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

`map_cols` 在一处展开嵌套元组，后续可以使用 `j.assignment` 这样的具名字段。

根据哪些阶段行存在，就可以确定聚合的状态，无需额外的状态列。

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

例如，查询未分配的工单可以检查是否缺少分配阶段的行。

```moonbit
|> @plexus.Query::filter(j => j.assignment.col(a => a.ticket_id).is_none())
// -> WHERE ta."ticket_id" IS NULL
```

## 保存领域聚合

阶段行记录已经发生的事实。保存时，先读取现有信息，再插入缺少的阶段行。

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

状态变化只追加对应的阶段行。如何将领域聚合映射到这些表，取决于应用的业务规则。

## 组装仓储

```moonbit
let db = @plexus.Tx::new(@sqlite.Sqlite::open("app.db"))
let tickets = SqlTickets::new(db)
let users = SqlUsers::new(db)

@plexus.transaction(db, _ => {
  tickets.save(a)
  users.save(b)
})   // BEGIN 1 回、COMMIT 1 回
```

同一条连接上的仓储共享一个 `Tx`，从而共享事务的嵌套深度。独立的 `Tx` 可能导致同一条连接收到两次 BEGIN，SQLite 会拒绝第二次。事务内可以直接使用组装好的仓储实例。

## 测试

适配器接受任何实现 `@plexus.Driver` 的 `D`，所以测试可以直接传入记录调用的测试驱动，检查应用发出的语句。测试无需数据库或测试数据装载。

```moonbit
let db = @fake.FakeDb::new(counts=[1, 1])
let repo = SqlTickets::new(@plexus.Tx::new(db))
repo.save(Open(id=1, subject="printer on fire"))
db.log  // ["BEGIN", "QUERY", "EXEC", "COMMIT"]
```

---

[← 执行](06-execution.md) · [模式与迁移 →](08-schema.md)
