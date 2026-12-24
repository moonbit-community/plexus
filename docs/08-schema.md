# 8. Schema and migrations

[← Repository](07-repository.md) · [Design notes →](09-design.md)

The same annotations that generate column handles also define the database
schema. `plexus-cli` derives DDL from the annotated row types and computes
migrations by comparing against the previous snapshot.

## Configuration

The example configuration lives in `e2etests/annotated_schema/plexus.json`.
`plexus-cli` resolves relative paths from the working directory.

```json
{
  "dialect": "sqlite",
  "schema": ["."],
  "out": "migrations"
}
```

Every key is optional. `--schema`, `--out`, and `--dialect` override the config
file for a single run, and `plexus-cli init` writes a starter config.

## Commands

```bash
plexus-cli status      show the diff against the last snapshot, writing nothing
plexus-cli generate    write the next migration from that diff
plexus-cli ddl         print CREATE statements for the whole schema
plexus-cli codegen     regenerate the .g.mbt companions
plexus-cli init        write plexus.json and migrations/
```

For the examples in this repository, enter `e2etests/annotated_schema/` and run
`moon run ../../plexus-cli -- <subcommand>`.

## Generated migration files

```
migrations/
  0000_initial.sql
  0001_add_column_users_nickname.sql
  meta/
    _journal.json          what has been generated, and for which dialect
    0000_snapshot.json     the schema as of that migration
    0001_snapshot.json
```

Diffs are computed against the previous snapshot rather than against a live
database. Generating a migration does not require a database connection, and CI
produces the same output as a local machine. Snapshots use a fixed key order so
their diffs remain easy to review.

Migration file names are derived from the detected change so the directory reads
like a changelog. Use `--name` to override the generated name.

For example, after adding `nickname : String?` to `User` in
`e2etests/annotated_schema/entities.mbt`:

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

## Column types

Inferred SQL types cover the built-in types corresponding to `SqlValue`:

| MoonBit | SQLite | PostgreSQL |
|---|---|---|
| `Int` / `Int32` | `INTEGER` | `INTEGER` |
| `Int64` | `INTEGER` | `BIGINT` |
| `Bool` | `INTEGER` | `BOOLEAN` |
| `Double` | `REAL` | `DOUBLE PRECISION` |
| `String` | `TEXT` | `TEXT` |
| `Bytes` | `BLOB` | `BYTEA` |
| `T?` | the type of `T`, without `NOT NULL` | same |

DDL type mapping is separate from entity codecs
([chapter 1](01-table.md#values-and-codecs)). `Int`, `Double`, `String`, and
`Bool` implement both `SqlEncode` and `SqlDecode`, and `T?` delegates to `T`.
`Int64` currently implements `SqlEncode` only, and `Bytes` implements neither.

**Custom wrapper types must declare `sql_type=` explicitly.** Requiring an
explicit type prevents a wrapper around `Int` from silently ending up in a
`TEXT` column.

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

## Attributes

These attributes extend the table in [chapter 1](01-table.md). They affect only
DDL and migration generation, not the generated MoonBit code.

| Attribute | On | Argument | Effect |
|---|---|---|---|
| `#plexus.index` | struct | `name=` | index name, defaulting to `idx_<table>_<columns>` |
| | | `columns=` | the fields to index, comma-separated |
| | | `unique=` | `"true"` for a unique index |
| `#plexus.column` | field | `sql_type=` | SQL type; required for a type `SqlValue` does not cover |
| | | `default=` | SQL expression, emitted verbatim after `DEFAULT` |
| | | `unique=` | `"true"` for a column-level `UNIQUE` |
| | | `autoincrement=` | `"true"`, on an `INTEGER PRIMARY KEY` |
| | | `references=` | a foreign key, written as `"tickets.id"` |
| | | `on_delete=` / `on_update=` | `cascade`, `restrict`, `set null`, `set default`, `no action` |

Indexes reference MoonBit field names rather than SQL column names, so renaming
a column with `#plexus.column(name=...)` does not break its index.

The type argument is named `sql_type=` instead of `type=` because `moon fmt`
rewrites `#plexus.column(type="...")` into `##plexus.column(...)`, which then
fails to lex. Writing `type=` is rejected with an error explaining this rather
than breaking when the file is formatted.

**Nullability comes from the MoonBit type**, not from an attribute: `String?` is
nullable, and `String` is `NOT NULL`. The one exception is `#plexus.id`: a
primary key column is always emitted as `NOT NULL`, even when its field type is
optional.

## SQLite table rebuilds and statement ordering

SQLite's `ALTER TABLE` supports adding and dropping plain columns, but not type
changes, new constraints, or dropping indexed columns. For those changes,
`plexus-cli` emits a full table rebuild:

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

Statements are separated by `--> statement-breakpoint` instead of `;`, because
`DEFAULT` expressions and trigger bodies can contain semicolons of their own.

`CREATE TABLE` statements are ordered so each table appears after every table it
references. SQLite resolves foreign keys lazily and does not require this
order, but it makes the generated SQL easier to read.

## Safety checks and constraints

| Situation | Behaviour |
|---|---|
| a column vanishing and another appearing | a drop and an add; renames are not guessed |
| a new `NOT NULL` column with no default | refused, naming the column |
| a column becoming `NOT NULL` | refused without `default=`; with a default, copied through `coalesce("col", <default>)` |
| a wrapper type with no `sql_type=` | refused, naming the MoonBit type |
| `type=` instead of `sql_type=` | refused, because `moon fmt` would break the file |
| two entities claiming one table name | refused |
| the journal and the config disagreeing on dialect | refused |

**Renames are not detected automatically.** The source code does not distinguish
a renamed column from a dropped column and a new one, and guessing wrong could
delete data. Emitting a drop and an add makes the change explicit in the
generated SQL before it runs.

Adding a `NOT NULL` column or changing a nullable column to `NOT NULL` without
`default=` is refused, because existing rows have no value to fill. Add a
`default=` or keep the field optional (`T?`).

When an existing column becomes `NOT NULL` with a `default=`, the table rebuild
copies it through `coalesce("col", <default>)`. A column `DEFAULT` alone does
not backfill existing `NULL` values.

Dropping a column without a table rebuild uses `ALTER TABLE ... DROP COLUMN`,
which requires SQLite 3.35 (2021) or newer.

## Current limitations

- **PostgreSQL DDL:** a type mapping table is implemented, but there is no DDL emitter yet; `generate` targets SQLite only.
- **Migration runner:** there is no `migrate` subcommand yet to run `.sql` files through an `Executor`.
- **Primary keys and constraints:** `#plexus.id` marks a single column, so composite primary keys and multi-column unique constraints are not yet supported.

---

[← Repository](07-repository.md) · [Design notes →](09-design.md)
