# plexus

适用于 MoonBit 的轻量、类型安全 SQL 工具包。

[English](README.md) | **简体中文**

用 MoonBit 结构体定义表行，代码生成器就会自动产出列句柄、投影、解码器和编码器。在此基础上，你可以组装类型安全的查询和 DML 语句，交给任意实现了 `Driver` 的驱动执行。行类型与领域实体保持分离，两者之间的映射由你自行编写。查询管道的设计参考了 [Acadia](https://acadia.engineering/)。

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

如果 `users` 表里有 alice（30 岁）、bob（17 岁）、carol（42 岁）和已被软删除的 dave（25 岁），上面的查询会返回 `["alice", "carol"]`。因为 `map` 把投影缩减成了单列，返回类型就是 `Array[String]`。后面的文档章节也都沿用同样的方式：给出表定义、查询管道、生成的 SQL 以及返回结果。

## 特性概览

- **纯值查询，无 ORM 隐式行为**：查询本身只是普通的值，先组装再单独执行；不引入 ORM 常见的标识映射、延迟加载或变更跟踪。
- **编译期列类型检查**：列引用通过 `Column[T]` 携带幻影类型 `T`，在编译期就能拦住类型错误，比如拿 `Column[Int]` 去和字符串比较，或者对 `Column[String]` 求和。
- **与驱动解耦的 SQL 生成**：语句构建器只产出 SQL 文本和有序参数列表，不绑定特定数据库。只要实现了 `Driver` 就能执行，`plexus/driver` 内置了 SQLite、PostgreSQL 以及用于测试的记录驱动。
- **可读的源码级代码生成**：代码生成器输出普通的 MoonBit 源码，方便直接阅读和做 diff，运行时不需要反射。
- **离线模式比对与迁移**：`plexus-cli` 可以复用同一份结构体注解，在离线状态下对比上次快照并生成 SQL 迁移文件。

## 安装

```bash
moon add moonbit-community/plexus
```

核心库位于模块的根包，默认以 `@plexus` 导入（如 `@plexus.Column`、`@plexus.Table`、`@plexus.from`、`@plexus.SqlValue`）。生成的代码也会引用 `@plexus`，因此请保留默认别名。

## 快速开始

在你的项目根目录下创建一个面向 `native` 目标的可执行包（例如放在 `src/` 下）：

```moonbit
// src/moon.pkg
import {
  "moonbit-community/plexus",
  "moonbit-community/plexus/driver/sqlite",
}

pkgtype(kind: "executable")

supported_targets = "native"
```

### 1. 定义行类型

在 `src/entities.mbt` 中用带注解的结构体描述一张表里单行数据的扁平结构：

```moonbit
// src/entities.mbt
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

### 2. 生成代码并建表

先在 plexus 仓库根目录执行 `moon install ./plexus-cli` 从源码安装 CLI（注册表模块名为 `moonbit-community/plexus-cli`），并确认本机已安装 `sqlite3` 命令行工具。然后在你的项目根目录执行：

```bash
plexus-cli codegen
plexus-cli ddl | sqlite3 app.db
```

`plexus-cli codegen` 在没有 `plexus.json` 时默认扫描 `src/`，生成 `src/entities.g.mbt`。其中包含 `UserCols`、`User::cols()`、`User::all(cols)`、`User::binding()`、`User::table()`、`User::table_of(to_domain, from_domain)` 和 `User::primary_key_name()`。

`plexus-cli ddl | sqlite3 app.db` 会在新的 `app.db` 中创建 `users` 表。如需生成版本化的 SQL 迁移脚本，可运行 `plexus-cli generate`，详见[模式与迁移](docs/zh/08-schema.md)。

### 3. 构建并执行查询

创建 `src/main.mbt`：

```moonbit
// src/main.mbt
async fn main {
  @sqlite.with_connection("app.db", driver => {
    let db = @plexus.Tx::new(driver)
    let adults = (@plexus.from(User::table())
      |> @plexus.Query::filter(u => u.age.gte(18))).run(db)
    println(adults.length())
  })
}
```

然后在项目根目录以 `native` 目标运行：

```bash
moon run --target native src
```

数据库为空时，首次运行会打印 `0`。

## 核心类型

整个库围绕下面这组核心类型展开，其余 API 都是它们之上的组合操作。

```mermaid
classDiagram
    class Table~Cols,R~ {
        cols : Cols
        all : Selection~R~
        write : Binding~R~
    }
    class Selection~Out~ {
        exprs : Array~RawExpr~
        read : Row to Out
    }
    class Binding~In~ {
        columns : Array~String~
        write : In to values
    }
    class Query~Cols,A~ {
        cols : Cols
        projection / wheres / group / order
        decode : Row to A
    }
    class Reducer~Out~ {
        aggregates only
    }
    class Column~T~ {
        tbl : String
        name : String
    }
    class Expr~T~ {
        raw : RawExpr
    }
    class Tx~D~ {
        db : D
        depth : Int
    }
    class RawExpr {
        Col / Lit / Bin
        Unary / InList / Agg
    }

    Table --> Selection : all
    Table --> Binding : write
    Table --> Query : from
    Query --> Reducer : reduce / group_by
    Column --> Expr : expr
    Expr --> RawExpr : raw
    Selection --> RawExpr : exprs
    Tx --> Query : run / one / first
```

| 类型 | 用途 | 章节 |
|---|---|---|
| `Table[Cols, R]` | 表示一张表及其单行读写方式 | [表](docs/zh/01-table.md) |
| `Selection[Out]` | 指定要读取的列以及解码方式 | [表](docs/zh/01-table.md) |
| `Binding[In]` | 指定要写入的列以及编码方式 | [表](docs/zh/01-table.md) |
| `Column[T]` / `Expr[T]` | 带类型的列引用与 SQL 表达式 | [查询](docs/zh/02-query.md) |
| `Query[Cols, A]` | 正在构建的 `SELECT` 查询，结果行类型为 `A` | [查询](docs/zh/02-query.md) |
| `Insert` / `Update[Cols]` / `Delete[Cols]` | 正在构建的写入语句 | [DML](docs/zh/03-dml.md) |
| `Nullable[C, R]` | 外连接右侧的可空包装 | [连接](docs/zh/04-join.md) |
| `Reducer[Out]` | 仅包含聚合函数的多行汇总 | [聚合](docs/zh/05-aggregate.md) |
| `Executor` / `Driver` / `Tx[D]` | 语句执行与事务管理 | [执行](docs/zh/06-execution.md) |

`Expr[T]` 和 `Column[T]` 中的 `T` 是幻影类型，不会出现在最终 SQL 中，只在编译期负责校验表达式类型。

## 文档目录

| 章节 | 内容 |
|---|---|
| [1. 表](docs/zh/01-table.md) | 表定义、代码生成，以及行类型与领域实体的分离 |
| [2. 查询](docs/zh/02-query.md) | `Query` 与表达式语言 |
| [3. DML](docs/zh/03-dml.md) | `Insert`、`Update` 和 `Delete` |
| [4. 连接](docs/zh/04-join.md) | 内连接、外连接以及命名连接后的列结构 |
| [5. 聚合](docs/zh/05-aggregate.md) | `Reducer`、`reduce` 和 `group_by` |
| [6. 执行](docs/zh/06-execution.md) | `Executor`、`Driver`、`Tx`、事务和驱动 |
| [7. 仓储](docs/zh/07-repository.md) | 在 Plexus 之上组织仓储层 |
| [8. 模式与迁移](docs/zh/08-schema.md) | 用 `plexus-cli` 从同一组注解生成 DDL 与迁移 |
| [9. 设计笔记](docs/zh/09-design.md) | 类型设计的考量与当前局限 |

## 开发

在仓库根目录执行以下命令，可同时覆盖 `moon.work` 中的三个模块：

```bash
moon check      # 类型检查
moon test       # 运行测试
moon fmt        # 格式化代码
moon info       # 更新 .mbti 接口文件
```

如果需要对文档中的代码示例做类型检查，可以把它保存为 `plexus/` 某个 MoonBit 包下的 `.mbt.md` 文件。

## 许可证

Apache-2.0。Plexus 基于 Aya 迁移而来，包含包名与命令调整、依赖升级以及简体中文文档。[上游项目](https://github.com/Allianaab2m/aya-orm)
