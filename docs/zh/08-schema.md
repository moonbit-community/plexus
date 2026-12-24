# 8. 模式与迁移

[← 仓储](07-repository.md) · [设计笔记 →](09-design.md)

用于生成列句柄的注解同样可以用来生成数据库模式（schema）。DDL 根据行类型推导得出，`plexus-cli` 则负责比对当前模式与上一份快照之间的差异并生成迁移脚本。

## 配置

示例配置文件位于 `e2etests/annotated_schema/plexus.json`，`plexus-cli` 会以当前工作目录为基准解析其中的相对路径：

```json
{
  "dialect": "sqlite",
  "schema": ["."],
  "out": "migrations"
}
```

配置中的所有字段均可省略，也可以通过命令行参数 `--schema`、`--out` 和 `--dialect` 临时覆盖。运行 `plexus-cli init` 可初始化配置文件与迁移目录。

## 命令

```bash
plexus-cli status      显示与快照的差异，不写入文件
plexus-cli generate    根据差异生成下一次迁移
plexus-cli ddl         向标准输出打印完整模式的 CREATE 语句
plexus-cli codegen     重新生成 .g.mbt 文件
plexus-cli init        创建 plexus.json 和 migrations/ 目录
```

若要在本仓库的示例上试用这些命令，可以先进入 `e2etests/annotated_schema/` 目录，再运行 `moon run ../../plexus-cli -- <子命令>`。

## 输出文件

```
migrations/
  0000_initial.sql
  0001_add_column_users_nickname.sql
  meta/
    _journal.json          生成记录与 SQL 方言
    0000_snapshot.json     应用该迁移后的模式
    0001_snapshot.json
```

迁移脚本通过对比上一份快照生成，整个过程无需连接数据库，在 CI 环境中也能复现一致的结果。快照文件采用固定的键顺序，便于在代码评审时查看 diff。

迁移文件名默认根据变更内容自动生成，浏览目录即可了解模式演变历史；如需自定义名称，可通过 `--name` 指定。

例如，先在 `e2etests/annotated_schema/entities.mbt` 的 `User` 结构体中添加 `nickname : String?`，再运行：

```
$ cd e2etests/annotated_schema
$ moon run ../../plexus-cli -- status
  add column users.nickname
run `plexus-cli generate` to write the migration

$ moon run ../../plexus-cli -- generate
  add column users.nickname
plexus-cli: wrote migrations/0001_add_column_users_nickname.sql
```

```sql
ALTER TABLE "users" ADD "nickname" TEXT;
```

## 列类型

生成器会按以下规则为内置类型自动推断 SQL 列类型：

| MoonBit | SQLite | PostgreSQL |
|---|---|---|
| `Int` / `Int32` | `INTEGER` | `INTEGER` |
| `Int64` | `INTEGER` | `BIGINT` |
| `Bool` | `INTEGER` | `BOOLEAN` |
| `Double` | `REAL` | `DOUBLE PRECISION` |
| `String` | `TEXT` | `TEXT` |
| `Bytes` | `BLOB` | `BYTEA` |
| `T?` | `T` 对应的类型，允许 NULL | 同左 |

DDL 类型映射独立于实体编解码（见[第 1 章](01-table.md#sql-值与编解码)）。`Int`、`Double`、`String` 和 `Bool` 内置了 `SqlEncode` 和 `SqlDecode`，`T?` 委托给 `T`。`Int64` 目前只有 `SqlEncode`，`Bytes` 两者都未内置实现。

**自定义包装类型必须显式指定 `sql_type=`**，否则生成器无法判断其底层存储类型（例如 `Int` 的包装类型可能被误判为 `TEXT`）：

```moonbit
#plexus.table(name="accounts", alias="a")
#plexus.index(name="idx_accounts_email", columns="email", unique="true")
#derive(Debug, Eq)
pub(all) struct Account {
  #plexus.id
  #plexus.column(sql_type="INTEGER")
  id : AccountId
  email : String
  #plexus.column(sql_type="TEXT", default="'free'")
  plan : Plan
}
```

```sql
CREATE TABLE "accounts" (
  "id" INTEGER PRIMARY KEY NOT NULL,
  "email" TEXT NOT NULL,
  "plan" TEXT NOT NULL DEFAULT 'free'
);
--> statement-breakpoint
CREATE UNIQUE INDEX "idx_accounts_email" ON "accounts" ("email");
```

## 注解

以下注解是对[表](01-table.md)一章中参数的补充，仅影响生成的数据库模式：

| 注解 | 位置 | 参数 | 作用 |
|---|---|---|---|
| `#plexus.index` | 结构体 | `name=` | 索引名，默认为 `idx_<表名>_<列名>` |
| | | `columns=` | 要建立索引的字段，以逗号分隔 |
| | | `unique=` | `"true"` 表示唯一索引 |
| `#plexus.column` | 字段 | `sql_type=` | SQL 类型。`SqlValue` 无法直接推断的类型必填 |
| | | `default=` | 原样写入 `DEFAULT` 后的 SQL 表达式 |
| | | `unique=` | `"true"` 表示列级 `UNIQUE` |
| | | `autoincrement=` | `"true"` 为 `INTEGER PRIMARY KEY` 启用自增 |
| | | `references=` | 外键，例如 `"tickets.id"` |
| | | `on_delete=` / `on_update=` | `cascade`、`restrict`、`set null`、`set default` 或 `no action` |

索引配置引用的是结构体字段名，因此即使通过 `#plexus.column(name=...)` 修改了数据库列名，索引依然会指向原字段。

指定 SQL 类型时请使用 `sql_type=`。生成器会拒绝 `type=` 并给出说明，因为格式化工具可能会将 `#plexus.column(type="...")` 改写为词法分析器无法识别的 `##plexus.column(...)`。

**列的 NULL 约束由 MoonBit 字段类型决定**，不需要单独注解：`String?` 允许 NULL，`String` 生成 `NOT NULL`。唯一例外是 `#plexus.id` 主键列，即使字段写成可选类型，也会强制生成 `NOT NULL`。

## SQLite 的模式变更

普通列的增删可以直接通过 SQLite 的 `ALTER TABLE` 完成；但如果涉及修改列类型、新增约束或删除带有索引的列，生成器会输出重建表的迁移语句：

```sql
PRAGMA foreign_keys=OFF;
--> statement-breakpoint
CREATE TABLE "__new_accounts" (
  "id" INTEGER PRIMARY KEY NOT NULL,
  "email" TEXT
);
--> statement-breakpoint
INSERT INTO "__new_accounts" ("id", "email")
SELECT "id", "email" FROM "accounts";
--> statement-breakpoint
DROP TABLE "accounts";
--> statement-breakpoint
ALTER TABLE "__new_accounts" RENAME TO "accounts";
--> statement-breakpoint
PRAGMA foreign_keys=ON;
```

各条语句之间使用 `--> statement-breakpoint` 分隔，避免 `DEFAULT` 表达式或触发器体内的分号干扰切分。

生成的 `CREATE TABLE` 语句会按外键依赖排序，先创建被引用的表。虽然 SQLite 支持延迟解析外键，但按依赖顺序排列也更便于阅读。

## 差异处理规则

| 情况 | 行为 |
|---|---|
| 删除一列并新增另一列 | 生成删除和新增操作 |
| 新增没有默认值的 `NOT NULL` 列 | 拒绝变更并指出列名 |
| 现有列变为 `NOT NULL` | 缺少 `default=` 时拒绝；提供默认值时用 `coalesce("col", <默认值>)` 复制数据 |
| 包装类型缺少 `sql_type=` | 拒绝变更并指出 MoonBit 类型 |
| 使用 `type=` | 拒绝并提示使用 `sql_type=` |
| 两个实体使用同一个表名 | 拒绝变更 |
| journal 和配置中的 SQL 方言不同 | 拒绝变更 |

**不自动猜测列重命名**：源码无法区分“重命名一列”与“删旧列、加新列”，猜测错误可能造成数据丢失。生成器会把消失的列和新增的列分别处理为删除与新增，建议涉及重命名时在执行前检查生成的 SQL。

新增 `NOT NULL` 列，或将现有可空列改为 `NOT NULL` 时，如果缺少 `default=`，生成器会直接拒绝——因为表中已有数据行缺少可填充的值。此时请补充 `default=`，或保持字段为 `T?`。

为现有列提供 `default=` 后，重建表时会用 `coalesce("col", <默认值>)` 回填已有的 NULL。单独设置 `DEFAULT` 只对后续写入生效。

另外，直接删列会生成 `ALTER TABLE ... DROP COLUMN`，要求 SQLite 3.35（2021 年）及以上版本。

## 当前支持范围

- **PostgreSQL DDL**：目前仅提供类型映射表，`generate` 仅输出 SQLite 的 DDL。
- **迁移执行器**：尚无 `migrate` 子命令，生成的 `.sql` 文件需由使用者自行执行。
- **主键与唯一约束**：`#plexus.id` 目前只能标记单个字段，尚不支持复合主键和多列唯一约束。

---

[← 仓储](07-repository.md) · [设计笔记 →](09-design.md)
