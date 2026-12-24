# 1. 表与行类型

[← 自述文件](../../README_zh.md) · [查询 →](02-query.md)

`Table` 封装了读写一行数据所需的全部信息。`from`、`insert`、`update` 和 `delete` 都会从中获取列名、别名和编解码器，库的其他部分不需要关心底层模式定义。

## 类型

```moonbit
pub struct Table[Cols, R] {
  table_name : String        // 数据库中的表名
  tbl        : String        // FROM ... AS 中的别名
  cols       : Cols          // 带类型的列句柄
  all        : Selection[R]  // 读取时按声明顺序投影所有列
  write      : Binding[R]    // 写入时对应 all 的列
}

pub fn[C, R] Table::new(
  table_name~ : String,
  tbl~ : String,
  cols~ : C,
  all~ : Selection[R],
  write~ : Binding[R],
) -> Table[C, R]
```

`Cols` 是代码生成器生成的结构体（例如 `UserCols`），表的每一列对应其中一个 `Column[T]` 字段。`R` 表示单行数据的类型，可以直接使用生成的行类型，也可以映射为自定义的领域类型。

因为 `tbl` 是在表定义中固定的，**目前不支持自连接**。如果对同一张表做自连接，左右两侧会使用同一个别名，`Query::to_sql` 会直接抛出 `DuplicateAlias` 错误，防止生成有歧义的列引用。

## Selection 与 Binding

```moonbit
pub struct Selection[Out] {
  exprs : Array[RawExpr]                   // 要读取的列
  read  : (Row) -> Out raise DecodeError   // 按位置解码
}

pub struct Binding[In] {
  columns : Array[String]           // 要写入的列
  write   : (In) -> Array[SqlValue] // 按列的顺序编码
}
```

```mermaid
flowchart LR
    DB1[("DB")] -->|"Row"| SEL["Selection&lt;R&gt;<br/>exprs / read"]
    SEL --> R1["R"]
    R2["R"] --> BND["Binding&lt;R&gt;<br/>columns / write"]
    BND -->|"Array&lt;SqlValue&gt;"| DB2[("DB")]
```

`Selection` 把查询投影和解码器打包在一起，`Binding` 则把目标列名和编码器打包在一起，这样修改投影时不容易漏改对应的解码逻辑。由于 `read` 按列的位置顺序解码，代码生成器在遍历结构体字段时会同步生成 `exprs` 和 `read`，从而保证两边的列顺序严格一致。

同一个实体的 SELECT 和 INSERT 都基于同一组字段生成，各列的位置对应关系也保持一致。

### 组合操作

```moonbit
pub fn[Out] Selection::new(Array[RawExpr], (Row) -> Out raise DecodeError) -> Selection[Out]
pub fn[A, B] Selection::zip(Selection[A], Selection[B]) -> Selection[(A, B)]
pub fn[A, B] Selection::map(Selection[A], (A) -> B raise DecodeError) -> Selection[B]
pub fn[A, B, R] Selection::into2(Selection[(A, B)], (A, B) -> R) -> Selection[R]
pub fn[A, B, C, R] Selection::into3(Selection[(A, B, C)], (A, B, C) -> R) -> Selection[R]
pub fn[Out] Selection::optional(Selection[Out]) -> Selection[Out?]
pub fn[Out] Selection::optional_on(Selection[Out], key~ : Int) -> Selection[Out?]

pub fn[In] Binding::new(Array[String], (In) -> Array[SqlValue]) -> Binding[In]
pub fn[In] Binding::without(Binding[In], Array[String]) -> Binding[In]
pub fn[A, B] Binding::contramap(Binding[A], (B) -> A) -> Binding[B]
```

`Selection::map` 用于在读出数据时做协变转换，`Binding::contramap` 用于在写入数据前做逆变转换，两者配合就能把数据库行类型和业务领域类型衔接起来。`Binding::without` 会剔除指定的列，同时保留其余列的声明顺序，常用于跳过由数据库自动分配的自增主键。

**读取解码可能失败，而写入编码总是成功的（全函数）**：数据库里存储的字段组合未必满足 MoonBit 类型的约束，但任意合法的 MoonBit 值都可以展开成一行数据库记录。

## SQL 值与编解码

```moonbit
pub(all) enum SqlValue {
  VNull
  VInt(Int64)
  VDouble(Double)
  VText(String)
  VBool(Bool)
  VBytes(Bytes)
}

pub(open) trait SqlEncode { fn to_sql_value(Self) -> SqlValue }
pub(open) trait SqlDecode { fn decode(SqlValue, String) -> Self raise DecodeError }
pub(open) trait SqlOrd {}   // 标记支持比较和排序的类型
pub(open) trait SqlNum {}   // 标记支持 SQL 算术运算的类型
```

`Int`、`Double`、`String` 和 `Bool` 内置了 `SqlEncode` 和 `SqlDecode`。`T?` 会委托给 `T` 的实现。

`Int64` 目前只实现了 `SqlEncode`，`Bytes` 两者都未内置实现。尽管 `SqlValue` 和 [DDL 类型映射](08-schema.md#列类型) 支持它们，实体读写仍以这些 trait 为准。如需在实体中使用，可通过包装类型自行实现。

`SqlOrd` 和 `SqlNum` 是不含方法的标记 trait。它们用于在编译期拦截不合理的操作，例如对 `Column[Bool]` 调用 `gt`，或对 `Column[String]` 调用 `sum`。

只要类型 `T` 实现了编解码 trait，就能放进 `Column[T]`，因此行类型中可以直接使用包装类型或封闭枚举。

```moonbit
#derive(Debug, Eq)
pub(all) struct AccountId(Int)

pub impl @plexus.SqlEncode for AccountId with fn to_sql_value(self) {
  let AccountId(n) = self
  @plexus.SqlEncode::to_sql_value(n)
}

pub impl @plexus.SqlDecode for AccountId with fn decode(v, k) {
  AccountId(@plexus.SqlDecode::decode(v, k))
}
```

解码阶段同样可以校验领域约束。例如，遇到枚举范围之外的字符串时，可以直接 `raise @plexus.TypeMismatch(column=k, expected="Plan")` 将其拒绝。

## 生成读写代码

带注解的结构体用于描述单行记录的扁平结构；如果业务层需要更丰富的表达，可以通过映射单独定义领域类型。

```moonbit
#plexus.table(name="users", alias="u")
#derive(Debug, Eq)
pub(all) struct User {
  #plexus.id
  id : Int
  name : String
  age : Int
  deleted_at : String?
}
```

| 注解 | 参数 | 默认值 | 作用 |
|---|---|---|---|
| `#plexus.table` | `name=` | 必填 | 数据库中的表名 |
| | `alias=` | `name` 的首字符 | `FROM ... AS` 中的别名 |
| | `cols=` | `<类型名>Cols` | 生成的列句柄结构体名称 |
| `#plexus.id` | | | 主键。每个结构体最多标记一个字段 |
| `#plexus.column` | `name=` | 字段名 | 数据库中的列名 |

生成器会忽略不认识的注解名，因此后续引入新注解时，旧版生成器依然可以正常处理实体定义。除了基本映射外，`#plexus.column` 和 `#plexus.index` 还支持声明 SQL 类型、默认值、约束和外键等存储细节，详见[模式与迁移](08-schema.md)。

**声明行结构体时请使用 `pub(all)`**：调用方需要自行构造传给 `insert` 的结构体实例，而 `pub` 只开放包外的字段读取权限，不允许在包外构造。

```bash
plexus-cli codegen                                   # 为 plexus.json 中的所有实体生成代码
plexus-cli codegen src/app/entities.mbt -o src/app/entities.g.mbt   # 只为一个文件生成代码
```

| 生成项 | 类型 |
|---|---|
| `UserCols` | `struct { id : Column[Int], name : Column[String], .. }` |
| `User::cols()` | `-> UserCols` |
| `User::all(UserCols)` | `-> Selection[User]` |
| `User::binding()` | `-> Binding[User]` |
| `User::table()` | `-> Table[UserCols, User]` |
| `User::table_of(to, from)` | `-> Table[UserCols, D]` |
| `User::primary_key_name()` | `-> String?` |

生成的代码是普通的 MoonBit 源码，方便直接阅读、做 diff 审查，也会完整经过编译器检查。

在实际项目中，可以在 `moon.pkg` 的 `pre-build` 钩子里调用预先编译好的 `plexus-cli` 自动生成代码。由于在同一模块的钩子中调用 `moon run` 会导致构建循环触发，本仓库的示例统一通过命令行手动生成。

## 行类型与领域实体的映射

领域模型通常适合用枚举（和类型）来表达不同状态。以订单为例，数据库表里的 `submitted_at` 和 `tracking` 都必须允许为 NULL，但在领域类型里，可以精确约定只有在特定状态下才携带对应字段。

```moonbit
#plexus.table(name="orders", alias="o", cols="OrderCols")
pub(all) struct OrderRow {
  #plexus.id
  id : Int
  items : Int
  status : String
  submitted_at : String?
  tracking : String?
}

pub(all) enum Order {
  Draft(id~ : Int, items~ : Int)
  Submitted(id~ : Int, items~ : Int, submitted_at~ : String)
  Shipped(id~ : Int, items~ : Int, submitted_at~ : String, tracking~ : String)
}
```

状态与行字段之间的对应关系取决于具体业务规则，因此映射函数需要由应用自己编写：

```moonbit
pub fn Order::of_row(r : OrderRow) -> Order raise @plexus.DecodeError {
  match (r.status, r.submitted_at, r.tracking) {
    ("draft", _, _) => Draft(id=r.id, items=r.items)
    ("submitted", Some(at), _) => Submitted(id=r.id, items=r.items, submitted_at=at)
    ("shipped", Some(at), Some(t)) =>
      Shipped(id=r.id, items=r.items, submitted_at=at, tracking=t)
    _ =>
      raise @plexus.Malformed(
        "orders id=\{r.id}: status \{r.status} with submitted_at=\{r.submitted_at is Some(_)} tracking=\{r.tracking is Some(_)}",
      )
  }
}

pub fn Order::to_row(self : Order) -> OrderRow { ... }
```

接着用 `table_of` 把这两个映射函数组合起来，构造出以领域实体为行类型的 `Table`：

```moonbit
pub fn orders() -> @plexus.Table[OrderCols, Order] {
  OrderRow::table_of(Order::of_row, Order::to_row)
}
```

```mermaid
flowchart LR
    ROW["OrderRow<br/>生成的行类型"] -->|"of_row（可能失败）"| DOM["Order<br/>手写的领域类型"]
    DOM -->|"to_row（全函数）"| ROW
    ROW -.-|"Selection::map / Binding::contramap"| SEAM["Table&lt;OrderCols, Order&gt;"]
```

之后所有的查询和 DML 操作都可以直接使用 `Order`。过滤条件仍然针对数据库表的列编写，而查询返回的结果则直接解码为领域类型。

### 各行的转换结果

**`orders`**

| id | items | status | submitted_at | tracking |
|---:|------:|--------|--------------|----------|
| 1 | 3 | shipped | 2026-08-01 | ZZ123 |
| 2 | 1 | draft | *NULL* | *NULL* |
| 3 | 2 | shipped | 2026-08-01 | *NULL* |

执行 `@plexus.from(orders()).run(db)` 后，前两行会按预期解码：

| 行 | 解码结果 |
|---|---|
| 第 1 行 | `Shipped(id=1, items=3, submitted_at="2026-08-01", tracking="ZZ123")` |
| 第 2 行 | `Draft(id=2, items=1)` |

**第 3 行**是一条已发货但缺少运单号的异常记录。数据库表结构本身允许存入这样的行，但 `Order` 枚举中并不存在这种状态，因此 `of_row` 会落入最后一个分支并抛出错误：

```
Malformed("orders id=3: status shipped with submitted_at=true tracking=false")
```

这样一来，非法数据在进入领域层时就会立刻报错并指明问题行，确保 `Shipped` 分支里拿到的运单号一定是合法有效的。

写入方向的转换对所有领域值都有定义。执行 `@plexus.insert(orders(), Draft(id=4, items=2))` 时，五列都会写入，缺失的两个字段由 `to_row` 统一补为 NULL：

```sql
INSERT INTO "orders" ("id", "items", "status", "submitted_at", "tracking")
 VALUES (?, ?, ?, ?, ?)
-- 参数 [4, 2, "draft", NULL, NULL]
```

如果业务上不需要区分行类型和领域类型，直接使用生成的 `User::table()` 即可。

---

[← 自述文件](../../README_zh.md) · [查询 →](02-query.md)
