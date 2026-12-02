# 1. 表与行类型

[← 自述文件](../../README_zh.md) · [查询 →](02-query.md)

`Table` 包含读写一行数据所需的信息。`from`、`insert`、`update` 和 `delete` 都从 `Table` 获取列名、别名和编解码器，库的其他部分无需访问模式定义。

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

`Cols` 是由生成器生成的结构体，例如 `UserCols`。每一列对应一个类型为 `Column[T]` 的字段。`R` 表示一行数据的类型，可以是生成的行类型，也可以是通过映射构造的领域类型。

`tbl` 在表定义中固定，因此目前无法自连接。两侧会使用同一个别名，`Query::to_sql` 会抛出 `DuplicateAlias`，以避免生成含有歧义的列引用。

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

`Selection` 将投影和解码器放在一起，`Binding` 将列名和编码器放在一起。这样可以避免修改投影时遗漏对应的解码逻辑。`read` 按位置解码。生成器遍历同一组字段，一次生成 `exprs` 和 `read`，保证列顺序一致。

同一实体的 SELECT 和 INSERT 都来自同一组字段，所以各位置的含义一致。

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

`Selection::map` 是协变操作，转换读出的值。`Binding::contramap` 是逆变操作，转换待写入的值。两者一起衔接行类型和领域类型。`Binding::without` 删除指定的列并保留其余列的声明顺序，常用于由数据库分配的自增键。

读取可能失败，写入编码是全函数。数据库存储的字段组合可能违反 MoonBit 类型的约束，而合法的 MoonBit 值总能展开成一行数据。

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

库已经为 `Int`、`Int64`、`Double`、`String`、`Bool` 和 `T?` 提供了实现。`SqlOrd` 和 `SqlNum` 是无方法的标记 trait，用类型约束禁止诸如对 `Column[Bool]` 调用 `gt`、对 `Column[String]` 调用 `sum` 的操作。

`Column[T]` 支持任意可编解码的 `T`。可以直接在行类型中使用包装类型或封闭枚举。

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

解码时也可以强制执行领域约束。例如，可用 `raise @plexus.TypeMismatch(column=k, expected="Plan")` 拒绝枚举值范围之外的字符串。

## 生成读写代码

带注解的结构体描述单行记录的扁平结构。应用可以通过映射使用单独的领域类型。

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

生成器忽略未知的注解名，因此添加新注解后，旧版生成器仍能处理实体。`#plexus.column` 和 `#plexus.index` 还可以指定 SQL 类型、默认值、约束和外键等存储细节。参见[模式与迁移](08-schema.md)。

请使用 `pub(all)` 声明行结构体。调用方需要自行构造传给 `insert` 的值，而 `pub` 只允许包外代码读取字段。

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

生成结果是普通 MoonBit 源码，可以阅读、比较差异，并由编译器检查。

应用可以在 `moon.pkg` 的 `pre-build` 钩子中调用预先构建的 `plexus-cli`。在同一模块的钩子里调用 `moon run` 会反复触发构建，因此本仓库的示例通过命令手动生成。

## 行类型与领域实体的映射

领域模型可以用和类型表达状态。例如，数据库中的 `submitted_at` 和 `tracking` 都需要允许 NULL，而领域类型可以要求某个状态下的字段一定存在。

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

映射需要由应用编写，因为如何对应各个状态取决于业务规则。

```moonbit
pub fn Order::of_row(r : OrderRow) -> Order raise @plexus.DecodeError {
  match (r.status, r.submitted_at, r.tracking) {
    ("draft", _, _) => Draft(id=r.id, items=r.items)
    ("submitted", Some(at), _) => Submitted(id=r.id, items=r.items, submitted_at=at)
    ("shipped", Some(at), Some(t)) =>
      Shipped(id=r.id, items=r.items, submitted_at=at, tracking=t)
    _ => raise @plexus.Malformed("orders id=\{r.id}: illegal stored state")
  }
}

pub fn Order::to_row(self : Order) -> OrderRow { ... }
```

`table_of` 使用这两个映射函数构造以领域实体为行类型的表。

```moonbit
pub fn orders() -> @plexus.Table[OrderCols, Order] {
  OrderRow::table_of(Order::of_row, Order::to_row)
}
```

```mermaid
flowchart LR
    ROW["OrderRow<br/>生成的行类型"] -->|"of_row（可能失败）"| DOM["Order<br/>手写的领域类型"]
    DOM -->|"to_row (全域)"| ROW
    ROW -.-|"Selection::map / Binding::contramap"| SEAM["Table&lt;OrderCols, Order&gt;"]
```

此后查询与 DML 都使用 `Order`。过滤条件依然引用数据库的行字段，查询结果由领域类型决定。

### 各行的转换结果

**`orders`**

| id | items | status | submitted_at | tracking |
|---:|------:|--------|--------------|----------|
| 1 | 3 | shipped | 2026-08-01 | ZZ123 |
| 2 | 1 | draft | *NULL* | *NULL* |
| 3 | 2 | shipped | 2026-08-01 | *NULL* |

执行 `@plexus.from(orders()).run(db)` 时，前两行的解码结果如下。

| 行 | 解码结果 |
|---|---|
| 第 1 行 | `Shipped(id=1, items=3, submitted_at="2026-08-01", tracking="ZZ123")` |
| 第 2 行 | `Draft(id=2, items=1)` |

第 3 行是已发货却缺少运单号的记录。表允许这种记录，而 `Order` 没有对应状态，因此 `of_row` 会进入最后一个分支并抛出错误。

```
Malformed("orders id=3: status shipped with submitted_at=true tracking=false")
```

错误在数据进入领域模型时报告，并指出出错的行。这保证了 `Shipped` 中的运单号来自有效记录。

反向转换对每个领域值都有定义。`@plexus.insert(orders(), Draft(id=4, items=2))` 写入全部五列，由 `to_row` 在一处填入两个 NULL。

```sql
INSERT INTO "orders" ("id", "items", "status", "submitted_at", "tracking")
 VALUES (?, ?, ?, ?, ?)
-- 参数 [4, 2, "draft", NULL, NULL]
```

行类型和领域类型一致时，可以直接使用生成的 `User::table()`。

---

[← 自述文件](../../README_zh.md) · [查询 →](02-query.md)
