# 8. 模式与迁移

[← 仓储](07-repository.md) · [设计笔记 →](09-design.md)

用来生成列句柄的注解也可以生成数据库模式。DDL 从行类型推导，`plexus-cli` 负责计算与上一份模式快照的差异。

## 配置

示例配置位于 `e2etests/annotated_schema/plexus.json`。`plexus-cli` 以当前工作目录为基准解析相对路径。

```json
{
  "dialect": "sqlite",
  "schema": ["."],
  "out": "migrations"
}
```

所有键都可省略。`--schema`、`--out` 和 `--dialect` 可以为当前命令覆盖配置。`plexus-cli init` 用于创建配置和迁移目录。

## 命令

```bash
plexus-cli status      显示与快照的差异，不写入文件
plexus-cli generate    根据差异生成下一次迁移
plexus-cli ddl         向标准输出打印完整模式的 CREATE 语句
plexus-cli codegen     重新生成 .g.mbt 文件
plexus-cli init        创建 plexus.json 和 migrations/ 目录
```

要对本仓库的示例执行这些命令，进入 `e2etests/annotated_schema/` 后运行 `moon run ../../plexus-cli -- <子命令>`。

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

迁移生成会对比上一份快照，所以无需连接数据库，在 CI 中也能得到同样的结果。快照使用固定的键顺序，方便审查差异。

文件名根据变更内容生成，目录可以直接反映模式变更的历史。可以用 `--name` 指定名称。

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

生成器在 `SqlValue` 支持的范围内推断类型。

| MoonBit | SQLite | PostgreSQL |
|---|---|---|
| `Int` / `Int32` | `INTEGER` | `INTEGER` |
| `Int64` | `INTEGER` | `BIGINT` |
| `Bool` | `INTEGER` | `BOOLEAN` |
| `Double` | `REAL` | `DOUBLE PRECISION` |
| `String` | `TEXT` | `TEXT` |
| `Bytes` | `BLOB` | `BYTEA` |
| `T?` | `T` 对应的类型，允许 NULL | 同左 |

包装类型需要显式指定存储类型。例如，若为 `Int` 的包装类型推测类型，可能将它误声明为 `TEXT`。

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

以下注解补充[表](01-table.md)一章中的参数，只影响生成的数据库模式。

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

索引引用结构体字段名。这样，通过 `#plexus.column(name=...)` 更改数据库列名后，索引仍然关联原字段。

请用 `sql_type=` 指定 SQL 类型。生成器会拒绝 `type=` 并解释原因，因为格式化器可能将 `#plexus.column(type="...")` 改写成词法分析器无法识别的 `##plexus.column(...)`。

NULL 约束由字段类型决定。`String?` 允许 NULL，`String` 生成 `NOT NULL`。这样数据库模式与解码器的预期一致。

## SQLite 的模式变更

对于普通列的增删，可以使用 SQLite 的 `ALTER TABLE`。修改列类型、增加约束或删除有索引的列时，生成器会输出重建表的语句。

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

语句之间使用 `--> statement-breakpoint` 分隔，因为 `DEFAULT` 表达式或触发器体内也可能出现分号。

`CREATE TABLE` 会按依赖关系排序，先创建被引用的表。SQLite 可以延迟解析外键，按依赖顺序排列也方便阅读。

## 差异处理规则

| 情况 | 行为 |
|---|---|
| 删除一列并新增另一列 | 生成删除和新增操作 |
| 新增没有默认值的 `NOT NULL` 列 | 拒绝变更并指出列名 |
| 现有列变为 `NOT NULL` | 用 `coalesce("col", <默认值>)` 复制数据 |
| 包装类型缺少 `sql_type=` | 拒绝变更并指出 MoonBit 类型 |
| 使用 `type=` | 拒绝并提示使用 `sql_type=` |
| 两个实体使用同一个表名 | 拒绝变更 |
| journal 和配置中的 SQL 方言不同 | 拒绝变更 |

生成前请确认列名变更。生成器将消失的列和新增的列视为两个操作，以免误判重命名。执行前可以审查生成的 SQL。

新增 `NOT NULL` 列时，请提供 `default=`，或者把字段声明为 `T?`，这样已有行才有可写入的值。现有列改为 `NOT NULL` 时，用 `coalesce` 为原有的 NULL 填充值，因为设置列默认值只会影响后续写入。

直接删除列会使用 `ALTER TABLE ... DROP COLUMN`，需要 SQLite 3.35（2021 年）或更新版本。

## 当前支持范围

`generate` 目前只为 SQLite 输出 DDL。PostgreSQL 已有类型映射表。需要自行执行生成的 `.sql` 文件。目前 `#plexus.id` 只能标记一个字段，因此还没有复合主键或多列唯一约束。

---

[← 仓储](07-repository.md) · [设计笔记 →](09-design.md)
