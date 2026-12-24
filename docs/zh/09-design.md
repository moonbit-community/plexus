# 9. 设计笔记

[← 模式与迁移](08-schema.md) · [自述文件](../../README_zh.md)

本章记录 Plexus 核心类型的演变过程、主要 API 设计原则、安全检查以及当前局限。

## 类型的演变

```mermaid
flowchart LR
    S0["⓪ 按列名读取 Row"] --> S1["① 改为按位置读取"]
    S1 --> S2["② 代码生成"]
    S2 --> S3["③ DML"]
    S3 --> S4["④ JOIN"]
    S4 --> S5["⑤ 行类型与领域类型"]
    S5 --> S6["⑥ 外连接的可空性"]
    S6 --> S7["⑦ 执行"]
    S7 --> S8["⑧ 为连接列命名"]
    S8 --> S9["⑨ 聚合"]
    S9 --> S10["⑩ 实际数据库驱动"]
    S10 --> S11["⑪ 带类型的结果行"]
    S11 --> S12["⑫ 嵌套事务"]
    S12 --> S13["⑬ SQLite 绑定支持存储类别"]

    S0 -.- D0["Table 持有解码器<br/>row.get(name)"]
    S1 -.- D1["引入 Selection<br/>将投影和解码器放在一起"]
    S2 -.- D2["公开 Selection::new<br/>生成代码可以构造投影"]
    S3 -.- D3["引入 Binding<br/>Table 增加 write"]
    S4 -.- D4["Query 增加 joins<br/>Cols 使用元组"]
    S5 -.- D5["Binding::contramap<br/>table_of 连接行类型与领域类型"]
    S6 -.- D6["抽象类型 Nullable<br/>通过 col 或 row 访问"]
    S7 -.- D7["Driver trait<br/>transaction 组合操作"]
    S8 -.- D8["用 split2 分解元组<br/>用 map_cols 命名"]
    S9 -.- D9["Reducer 仅接受聚合表达式<br/>用 zip 合并投影"]
    S10 -.- D10["Driver 改为异步<br/>驱动移至 src/driver"]
    S11 -.- D11["RowShape::Typed<br/>为每列生成 typeof(e), e"]
    S12 -.- D12["拆分为 Executor 和 Driver<br/>Tx 跟踪嵌套深度"]
    S13 -.- D13["移除 RowShape<br/>@sqlite3.Value 保留存储类别"]

    classDef note fill:#f6f8fa,stroke:#d0d7de,color:#24292f
    class D0,D1,D2,D3,D4,D5,D6,D7,D8,D9,D10,D11,D12,D13 note
```

| 阶段 | 变更 | 原因 |
|---|---|---|
| ⓪ | `Table { cols, decoder }`，`Row` 将列名映射到值 | 初始设计 |
| ① | `Row = ArrayView[SqlValue]`，`Selection[Out]` 持有投影和解码器，`Table { .., all }` | 让投影和解码保持同一顺序 |
| ② | 公开 `Selection::new` | 允许其他包中的生成代码构造投影 |
| ③ | 增加 `Binding[In]` 和 `Table` 的 `write` 字段 | 为 INSERT 提供从值到行的编码 |
| ④ | 增加 `Query` 的 `joins` 字段，`Query::join` 令 `Cols` 成为元组 | 支持多表查询 |
| ⑤ | 增加 `Binding::contramap`，生成 `table_of`，使用 `#plexus.table` 注解 | 由应用定义行类型与领域类型之间的映射 |
| ⑥ | `left_join` 返回抽象类型 `Nullable[C, R]`，增加 `Selection::optional` | 用类型保留外连接的可空性 |
| ⑦ | 增加 `Driver`、`transaction` 和 `run`、`one`、`first` | 执行生成的 SQL |
| ⑧ | 增加 `split2` 和 `Query::map_cols` | 处理 MoonBit lambda 参数无法直接解构的问题 |
| ⑨ | 增加 `Reducer[Out]`、`Query::reduce` 和 `group_by` | 让 `Reducer` 本身只包含聚合表达式 |
| ⑩ | 将 `Driver`、`run`、`one`、`first` 和 `transaction` 改为 `async`，将驱动放入 `src/driver` | 支持异步 PostgreSQL 客户端 |
| ⑪ | 给 `Driver` 增加 `RowShape`，给 `query` 增加 `columns~` | 早期 SQLite 绑定无法报告结果列的类型和 NULL |
| ⑫ | 将 `Driver` 拆分为 `Executor` 与 `Driver : Executor`，引入 `Tx[D]` | 多个仓储共享事务，只在最外层发出 BEGIN 和 COMMIT |
| ⑬ | 移除 `RowShape`、`Executor::row_shape` 和 `to_sql(shape~)` | `moonbit-community/sqlite3@0.2.0` 引入 `Value` 后，驱动可以直接读写 SQLite 的存储类别 |

## API 设计原则

### 把数据与编解码方式放在一起

`Selection` 将列与解码器绑定，`Binding` 将列与编码器绑定，`Reducer` 将聚合表达式与结果解码器绑定。代码生成器基于同一组字段一次性生成投影和解码器，避免修改时遗漏其中一侧。

### 在类型层约束合法状态

抽象类型 `Reducer` 限制其本身只包含聚合表达式，抽象类型 `Nullable` 则保留了外连接引入的可空性。对于“已发货但缺少运单号”这类非法行组合，会在行类型映射为领域类型时抛出错误。

### 写入操作必须显式指定条件

`update` 和 `delete` 将过滤谓词作为必填参数，防止因遗漏条件而误改整张表；若确实需要操作全表，则必须显式调用 `update_all` 或 `delete_all`。

## 错误处理

| 情况 | 行为 |
|---|---|
| 插入零行 | 抛出 `EmptyInsert` |
| UPDATE 缺少赋值 | 抛出 `EmptyUpdate` |
| 列数与值数不匹配 | 抛出 `ArityMismatch` |
| 连接中的别名重复，例如自连接 | 抛出 `DuplicateAlias` |
| 更新或删除所有行 | 显式调用 `update_all` 或 `delete_all` |
| `one` 得到零行或多行 | 分别抛出 `NotFound` 或 `TooManyRows` |
| 事务体失败 | 执行 ROLLBACK 并重新抛出原错误 |
| 嵌套事务失败但外层继续运行 | 执行 ROLLBACK 并抛出包含原错误的 `RollbackOnly` |
| 按与实际存储类型不符的类型读取列 | 抛出 `TypeMismatch` |
| SQLite 列值为 NULL | 驱动用 `@sqlite3.Value` 保留 NULL 及其他存储类别 |

## 待实现功能

- **动态别名与自连接**：目前 `Cols` 中的 `Column` 持有固定别名；要支持每次使用指定不同别名，需要让 `Table` 通过 `(String) -> Cols` 动态构造列句柄。
- **表的权限类型参数**：`Table[Sec, Cols, R]` 对应 Acadia 中的 `Table Unrestricted Food`。权限类型目前仍是设想，生成器会忽略 `security`。
- **生成 PostgreSQL DDL**：类型映射已经就绪，且 PostgreSQL 的 `ALTER TABLE` 支持更多操作，对应的生成逻辑会比 SQLite 更简单。
- **执行迁移**：基于 `Executor` 运行 `.sql` 文件的 `migrate` 子命令尚未实现。
- **复合主键与多列唯一约束**：`#plexus.id` 目前只能标记单个字段。
- **子查询与 CTE**：`RawExpr` 尚未提供嵌套 SELECT 的构造器。
- **`RETURNING`**：当前 DML 语句仅返回受影响的行数。

## 示例

`e2etests/annotated_schema` 包含两个实体示例以及据此生成的 SQLite 迁移文件：

| 文件与实体 | 展示内容 |
|---|---|
| `entities.mbt` 中的 `User` | 直接使用生成的表 |
| `orders.mbt` 中的 `OrderRow` 和 `Order` | 通过 `table_of` 映射行类型与领域和类型 |

其他特性的用法可参考对应的测试文件：连接、`Nullable`、`map_cols` 和 `split2` 见 `plexus/join_test.mbt`；聚合见 `plexus/reducer_test.mbt`；嵌套事务见 `plexus/driver/fake/fake_test.mbt` 以及基于真实 SQLite 数据库的 `plexus/driver/sqlite/sqlite_test.mbt`。

## 生成器

生成器使用 `moonbitlang/parser` 解析 MoonBit 源码，并从 `Attribute.raw` 读取注解原文（详见[解析器文档](https://mooncakes.io/docs/moonbitlang/parser)）。对于自定义命名空间，注解的 `parsed` 字段为空，而 `name()` 会去掉命名空间前缀，例如 `#plexus.id` 和 `#morm.id` 都会返回 `"id"`。

生成器本身的输入和输出均为字符串，文件 I/O 统一交由 CLI 处理，这样就能独立测试解析、转换和代码生成的完整链路。

---

[← 模式与迁移](08-schema.md) · [自述文件](../../README_zh.md)
