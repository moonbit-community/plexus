# plexus

适用于 MoonBit 的轻量、类型安全的 SQL 工具包。

[English](README.md) | **简体中文**

定义一个行类型，生成器就会为它生成列句柄、投影、解码器和编码器。你可以用这些生成的代码构建类型安全的查询和 DML，再交给任意实现了 `Driver` 的驱动执行。行类型和领域实体各自独立，由应用代码负责两者之间的映射。查询管道的设计参考了 [Acadia](https://acadia.engineering/)。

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

假设 `users` 表中有 alice（30 岁）、bob（17 岁）、carol（42 岁）以及已被软删除的 dave（25 岁），查询会返回 `["alice", "carol"]`。`map` 把投影缩减为一列，因此返回类型是 `Array[String]`。后续章节也会给出表结构、查询管道、生成的 SQL 和返回结果。

## 特性

- **查询构建与执行分离。** 查询本身是一个值，组装完成后可以单独执行。项目的范围限于 SQL 查询构建，不包含 ORM 的标识映射、延迟加载或变更跟踪。
- **列具有类型。** `Column[T]` 携带幻影类型 `T`。例如，`Column[Int]` 的比较条件不能接收字符串，`Column[String]` 也不能求和。
- **支持不同数据库。** Plexus 生成 SQL 文本和有序参数列表，由驱动执行。`src/driver` 提供 SQLite、PostgreSQL 和记录调用的测试驱动。
- **生成可读的 MoonBit 源码。** 生成结果可以直接阅读和比较差异，运行时无需反射。
- **从同一份定义生成数据库模式。** `plexus-kit` 将实体与上一次的快照比较后写出迁移，无需连接数据库。

## 安装

```bash
moon add moonbit-community/plexus
```

```moonbit
// moon.pkg
import {
  "moonbit-community/plexus",
  "moonbit-community/plexus/driver/sqlite",
}
```

核心库是模块的根包，默认别名为 `@plexus`，例如 `@plexus.Column`、`@plexus.Table`、`@plexus.from` 和 `@plexus.SqlValue`。生成代码也使用这个别名，请保留默认别名。

数据库驱动使用 `native` 目标。Plexus 使用 MoonBit 标准库中的 `moonbitlang/core/async`。

## 快速开始

**1. 定义行类型。** 带注解的结构体描述一行记录的扁平结构。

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

**2. 生成代码。**

使用 `moon install moonbit-community/plexus/kit/plexus-kit` 安装 CLI，也可以在本仓库中执行 `moon install ./src/kit/plexus-kit` 从源码安装。

```bash
plexus-kit codegen
```

生成结果包含 `UserCols`、`User::cols()`、`User::all()`、`User::binding()`、`User::table()`、`User::table_of()` 和 `User::primary_key_name()`。同一组注解也可以生成建表语句。参见[模式与迁移](docs/zh/08-schema.md)。

**3. 构建并执行查询。**

```moonbit
async fn main {
  @sqlite.with_connection("app.db", driver => {
    let db = @plexus.Tx::new(driver)
    let adults = (@plexus.from(User::table())
      |> @plexus.Query::filter(u => u.age.gte(18))).run(db)
    println(adults.length())
  })
}
```

## 核心类型

下面的类型构成了 API 的基础，其余 API 由这些类型上的组合操作构成。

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

| 类型 | 含义 | 章节 |
|---|---|---|
| `Table[Cols, R]` | 表及其单行数据的读写方式 | [表](docs/zh/01-table.md) |
| `Selection[Out]` | 读取哪些列，以及如何解码 | [表](docs/zh/01-table.md) |
| `Binding[In]` | 写入哪些列，以及如何编码 | [表](docs/zh/01-table.md) |
| `Column[T]` / `Expr[T]` | 带类型的列引用和表达式 | [查询](docs/zh/02-query.md) |
| `Query[Cols, A]` | 正在构建的 SELECT，结果行类型为 `A` | [查询](docs/zh/02-query.md) |
| `Insert` / `Update[Cols]` / `Delete[Cols]` | 正在构建的写入语句 | [DML](docs/zh/03-dml.md) |
| `Nullable[C, R]` | 外连接的右侧 | [连接](docs/zh/04-join.md) |
| `Reducer[Out]` | 通过聚合函数汇总多行 | [聚合](docs/zh/05-aggregate.md) |
| `Executor` / `Driver` / `Tx[D]` | 执行语句并管理事务 | [执行](docs/zh/06-execution.md) |

`Expr[T]` 和 `Column[T]` 的 `T` 是幻影类型，仅在编译期约束比较操作的类型。

## 文档

| 章节 | 内容 |
|---|---|
| [1. 表](docs/zh/01-table.md) | 表定义、代码生成、行类型与领域类型的衔接 |
| [2. 查询](docs/zh/02-query.md) | `Query` 与表达式 |
| [3. DML](docs/zh/03-dml.md) | `Insert`、`Update` 和 `Delete` |
| [4. 连接](docs/zh/04-join.md) | 内连接、外连接以及如何命名连接后的列结构 |
| [5. 聚合](docs/zh/05-aggregate.md) | `Reducer`、`reduce` 和 `group_by` |
| [6. 执行](docs/zh/06-execution.md) | `Executor`、`Driver`、`Tx`、事务和驱动 |
| [7. 仓储](docs/zh/07-repository.md) | 如何在 Plexus 之上实现仓储模式 |
| [8. 模式与迁移](docs/zh/08-schema.md) | 使用 `plexus-kit` 从同一组注解生成 DDL |
| [9. 设计笔记](docs/zh/09-design.md) | 类型设计的缘由和当前局限 |

## 包结构

```
src/*.mbt           核心库，包含表达式、投影、查询、DML 和 SQL 生成
src/gen/            解析实体注解，生成中间表示和列句柄
src/ddl/            从中间表示生成快照、差异和 DDL
src/kit/            配置和迁移规划，由纯函数处理
src/kit/plexus-kit/    CLI (plexus-kit)
src/driver/sqlite/  SQLite 驱动
src/driver/postgres/ PostgreSQL 驱动
src/driver/fake/    记录调用的测试驱动，用于测试仓储
e2etests/example/     端到端测试，演示直接使用行类型和映射到领域类型
e2etests/plexus.json  示例的模式与迁移配置
e2etests/migrations/  示例生成的迁移文件
```

## 开发

```bash
moon check      # 型検査
moon test       # 运行测试
moon fmt        # 整形
moon info       # .mbti 更新
```

仓库中的 Markdown 代码块位于模块的 `source = "src"` 目录之外。若要对它们进行类型检查，可将文件放入 `src/` 下的 MoonBit 包中，并使用 `.mbt.md` 扩展名。

## 许可证

Apache-2.0。Plexus 以 Aya 为基础迁移，包含命名调整、依赖升级和简体中文翻译。[上游项目](https://github.com/Allianaab2m/aya-orm)
