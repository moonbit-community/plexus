# plexus

A lightweight, type-safe SQL toolkit for MoonBit.

**English** | [简体中文](README_zh.md)

Define a row type as a MoonBit struct, and the code generator produces column handles, a projection, a decoder, and an encoder for it. From there, you build typed queries and DML statements and run them against any `Driver`. Row types and domain entities stay separate, so you write the mapping between them yourself. The query pipeline design is inspired by [Acadia](https://acadia.engineering/).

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
-- parameters: [18, 20]
```

Given a `users` table with alice (30), bob (17), carol (42), and a soft-deleted dave (25), this query returns `["alice", "carol"]`. Its type is `Array[String]` because `map` narrows the projection to a single column. The chapters below follow this same format: a table definition, a query pipeline, the generated SQL, and the returned rows.

## Overview

- **Plain-value queries, no ORM magic.** Queries are plain values that you assemble first and execute separately. There is no identity map, lazy loading, or change tracking.
- **Compile-time column type safety.** Column references carry a phantom type parameter in `Column[T]`, so comparing a `Column[Int]` against a string or calling `sum` on a `Column[String]` fails at compile time.
- **Driver-agnostic SQL generation.** Statement builders produce SQL text and an ordered parameter list. Any implementation of `Driver` can execute them; `plexus/driver` includes SQLite, PostgreSQL, and a recording fake for tests.
- **Readable generated MoonBit code.** Code generation emits plain MoonBit source files that you can read and diff directly, with no runtime reflection.
- **Offline schema diffs and migrations.** `plexus-cli` also reads the same struct annotations to diff your schema against the previous snapshot and write SQL migrations offline.

## Install

```bash
moon add moonbit-community/plexus
```

The core library lives in the module's root package, so it is imported as `@plexus` by default (`@plexus.Column`, `@plexus.Table`, `@plexus.from`, `@plexus.SqlValue`). Keep the default alias, since generated code refers to `@plexus`.

## Quickstart

Create a `native` executable package in your project root (for example under `src/`):

```moonbit
// src/moon.pkg
import {
  "moonbit-community/plexus",
  "moonbit-community/plexus/driver/sqlite",
}

pkgtype(kind: "executable")

supported_targets = "native"
```

### 1. Declare the row type

Put an annotated struct in `src/entities.mbt` to describe the flat layout of a table row.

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

### 2. Generate the bindings and create the table

Install `plexus-cli` from a local checkout of this repository with `moon install ./plexus-cli` (its registry module is `moonbit-community/plexus-cli`), and make sure the `sqlite3` CLI is installed. From your project root, run:

```bash
plexus-cli codegen
plexus-cli ddl | sqlite3 app.db
```

`plexus-cli codegen` scans `src/` by default (when no `plexus.json` is present) and writes `src/entities.g.mbt`. It generates `UserCols`, `User::cols()`, `User::all(cols)`, `User::binding()`, `User::table()`, `User::table_of(to_domain, from_domain)`, and `User::primary_key_name()`.

`plexus-cli ddl | sqlite3 app.db` creates the `users` table in a new `app.db`. For versioned SQL migrations, run `plexus-cli generate` instead; see [Schema and migrations](docs/08-schema.md).

### 3. Build and run a query

Add `src/main.mbt`:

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

Then run it from your project root on the `native` target:

```bash
moon run --target native src
```

On the empty database, the first run prints `0`.

## Core types

The library is built around a small set of types, with combinators connecting them.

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

| Type | Purpose | Chapter |
|---|---|---|
| `Table[Cols, R]` | A table together with its row reader and writer | [Table](docs/01-table.md) |
| `Selection[Out]` | Which columns to read and how to decode them | [Table](docs/01-table.md) |
| `Binding[In]` | Which columns to write and how to encode them | [Table](docs/01-table.md) |
| `Column[T]` / `Expr[T]` | A typed column reference / a typed SQL expression | [Query](docs/02-query.md) |
| `Query[Cols, A]` | A `SELECT` query being built, producing rows of type `A` | [Query](docs/02-query.md) |
| `Insert` / `Update[Cols]` / `Delete[Cols]` | Write statements being built | [DML](docs/03-dml.md) |
| `Nullable[C, R]` | The right-hand side of an outer join | [JOIN](docs/04-join.md) |
| `Reducer[Out]` | An aggregate-only summary over multiple rows | [Aggregation](docs/05-aggregate.md) |
| `Executor` / `Driver` / `Tx[D]` | Statement execution and transaction management | [Execution](docs/06-execution.md) |

The type parameter `T` in `Expr[T]` and `Column[T]` is phantom: it is erased before SQL generation and only checks expression types at compile time.

## Documentation

| Chapter | Topics |
|---|---|
| [1. Table](docs/01-table.md) | Defining tables, codegen, and separating row types from domain types |
| [2. Query](docs/02-query.md) | `Query` and the expression language |
| [3. DML](docs/03-dml.md) | `Insert`, `Update`, and `Delete` |
| [4. JOIN](docs/04-join.md) | Inner and outer joins, and naming joined column shapes |
| [5. Aggregation](docs/05-aggregate.md) | `Reducer`, `reduce`, and `group_by` |
| [6. Execution](docs/06-execution.md) | `Executor`, `Driver`, `Tx`, transactions, and drivers |
| [7. Repository](docs/07-repository.md) | Building repositories on top of plexus |
| [8. Schema and migrations](docs/08-schema.md) | Generating DDL and migrations with `plexus-cli` |
| [9. Design notes](docs/09-design.md) | Why the types are shaped this way, and current limitations |

## Development

Run these commands from the repository root to cover all three modules in `moon.work`:

```bash
moon check      # type check
moon test       # tests
moon fmt        # format
moon info       # refresh .mbti
```

To type-check a documentation example against the library, save it as an `.mbt.md` file inside a MoonBit package under `plexus/`.

## License

Apache-2.0. Plexus is based on Aya and includes renamed packages and commands, updated dependencies, and a Simplified Chinese translation. [Upstream project](https://github.com/Allianaab2m/aya-orm)
