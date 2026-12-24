# 1. Tables

[← README](../README.md) · [Query →](02-query.md)

A `Table` holds everything plexus needs to read and write a row. Nothing else in
the library looks up a schema; `from`, `insert`, `update`, and `delete` all
start from a `Table` and get their column names, aliases, and codecs from it.

## The types

```moonbit
pub struct Table[Cols, R] {
  table_name : String      // the name in the database
  tbl        : String      // the alias used in FROM ... AS
  cols       : Cols        // typed column handles
  all        : Selection[R]  // read side: every column, in declaration order
  write      : Binding[R]    // write side: the mirror of `all`
}

pub fn[C, R] Table::new(
  table_name~ : String,
  tbl~ : String,
  cols~ : C,
  all~ : Selection[R],
  write~ : Binding[R],
) -> Table[C, R]
```

`Cols` is a struct of `Column[T]` fields, one per column (such as `UserCols`,
emitted by the generator). `R` is the row representation, which can be either
the generated row type or a domain type mapped onto it.

`tbl` is fixed per table instead of being assigned per query, so **self-joins
are not supported yet**. Both sides of a self-join would claim the same alias,
and `Query::to_sql` raises `DuplicateAlias` to avoid emitting ambiguous
references.

## Selection and Binding

```moonbit
pub struct Selection[Out] {
  exprs : Array[RawExpr]                   // which columns to read
  read  : (Row) -> Out raise DecodeError   // how to decode them, by position
}

pub struct Binding[In] {
  columns : Array[String]           // which columns to write
  write   : (In) -> Array[SqlValue] // how to encode them, in the same order
}
```

```mermaid
flowchart LR
    DB1[("DB")] -->|"Row"| SEL["Selection&lt;R&gt;<br/>exprs / read"]
    SEL --> R1["R"]
    R2["R"] --> BND["Binding&lt;R&gt;<br/>columns / write"]
    BND -->|"Array&lt;SqlValue&gt;"| DB2[("DB")]
```

Each side bundles its column list and codec into a single type so they stay in
sync. If they were separate values, adding a column to a projection without
updating the decoder would break decoding. Because `read` decodes by position,
writing it by hand is error-prone; the code generator avoids this by emitting
`exprs` and `read` in a single pass over the same field list, and `columns` and
`write` from that same list as well. As a result, a `SELECT` and an `INSERT` for
the same entity always agree on column order.

### Combinators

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

`Selection::map` and `Binding::contramap` are the covariant and contravariant
halves of mapping between row and domain types, described in the last section
below. `Binding::without` drops specific columns while keeping declaration
order, which is useful when the database assigns an auto-increment primary key.

**Reading can fail with `DecodeError`, while writing cannot.** A stored row in
the database may hold combinations that the MoonBit type rejects, whereas a
valid MoonBit value can always be flattened into a row.

## Values and codecs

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
pub(open) trait SqlOrd {}   // marker: comparable and orderable
pub(open) trait SqlNum {}   // marker: SQL will do arithmetic on it
```

`Int`, `Double`, `String`, and `Bool` implement both `SqlEncode` and
`SqlDecode`. `T?` delegates to `T`'s implementation. `Int64` currently
implements `SqlEncode` only, and `Bytes` implements neither—even though
`SqlValue` can carry both and [DDL type inference](08-schema.md#column-types)
maps them. To use `Int64` or `Bytes` in entity codecs, wrap them in a newtype
and implement the traits yourself.

`SqlOrd` and `SqlNum` are marker traits with no methods. They act as type
constraints to prevent invalid operations like calling `gt` on a `Column[Bool]`
or `sum` on a `Column[String]`.

Columns do not have to be primitive types. `Column[T]` accepts any `T` that
implements `SqlEncode` and `SqlDecode`, so you can put a newtype or closed enum
directly in the row struct:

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

You can also enforce domain invariants during decoding. If a stored value falls
outside the allowed set, `decode` can
`raise @plexus.TypeMismatch(column=k, expected="Plan")` instead of passing
through an invalid string.

## Code generation

An annotated struct describes the flat column layout of a database row:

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

| Attribute | Argument | Default | Effect |
|---|---|---|---|
| `#plexus.table` | `name=` | required | table name in the database |
| | `alias=` | first letter of `name` | alias used in `FROM ... AS` |
| | `cols=` | `<TypeName>Cols` | name of the generated column-handle struct |
| `#plexus.id` | (none) | (none) | marks the primary key; at most one per struct |
| `#plexus.column` | `name=` | field name | column name in the database |

The generator ignores unknown attribute names, so adding new attributes later
will not break older versions of the tool. `#plexus.column` and `#plexus.index`
also accept storage-level arguments (SQL types, defaults, constraints, and
foreign keys), which are covered in [Schema and migrations](08-schema.md).

**Mark the struct `pub(all)`** so callers can construct values to pass to
`insert` (a plain `pub` struct is read-only outside its package).

```bash
plexus-cli codegen                                   # every entity file in plexus.json
plexus-cli codegen src/app/entities.mbt -o src/app/entities.g.mbt   # one file
```

| Generated | Type |
|---|---|
| `UserCols` | `struct { id : Column[Int], name : Column[String], .. }` |
| `User::cols()` | `-> UserCols` |
| `User::all(UserCols)` | `-> Selection[User]` |
| `User::binding()` | `-> Binding[User]` |
| `User::table()` | `-> Table[UserCols, User]` |
| `User::table_of(to, from)` | `-> Table[UserCols, D]` |
| `User::primary_key_name()` | `-> String?` |

The generated output is ordinary MoonBit source code checked by the compiler.

In downstream projects, a `pre-build` hook in `moon.pkg` can invoke a prebuilt
`plexus-cli` binary. Avoid invoking `moon run` from a hook inside the same
module, since that causes infinite recursion; the examples in this repository
run codegen explicitly.

## Mapping row types to domain types

When a domain entity is modeled as a sum type, it rarely maps 1-to-1 to a
database table. The table row has to keep `submitted_at` and `tracking`
nullable, whereas the domain enum can require each state's fields
unconditionally:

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

You write the conversion functions by hand, since they encode the domain rules:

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

`table_of` combines the generated row table with those conversions to produce a
table typed by the domain entity:

```moonbit
pub fn orders() -> @plexus.Table[OrderCols, Order] {
  OrderRow::table_of(Order::of_row, Order::to_row)
}
```

```mermaid
flowchart LR
    ROW["OrderRow<br/>generated row type"] -->|"of_row (may fail)"| DOM["Order<br/>hand-written domain type"]
    DOM -->|"to_row (total)"| ROW
    ROW -.-|"Selection::map / Binding::contramap"| SEAM["Table&lt;OrderCols, Order&gt;"]
```

With this table, both queries and DML operations work with `Order` directly, and
`OrderRow` stays internal. Filters are still written against the row's columns
because those correspond to the database schema, while decoded results use the
domain type.

### Row-by-row example

`orders`:

| id | items | status | submitted_at | tracking |
|---:|------:|--------|--------------|----------|
| 1 | 3 | shipped | 2026-08-01 | ZZ123 |
| 2 | 1 | draft | *NULL* | *NULL* |
| 3 | 2 | shipped | 2026-08-01 | *NULL* |

Running `@plexus.from(orders()).run(db)` decodes the first two rows as:

| | |
|---|---|
| row 1 | `Shipped(id=1, items=3, submitted_at="2026-08-01", tracking="ZZ123")` |
| row 2 | `Draft(id=2, items=1)` |

**Row 3** has status `shipped` without a tracking number. Because `Order` has no
variant for that combination, `of_row` hits the fallback arm and raises:

```
Malformed("orders id=3: status shipped with submitted_at=true tracking=false")
```

The invalid data fails at the boundary with the offending row ID, instead of
silently decoding into a `Shipped` value with an empty tracking string.

Writing goes the other way without failing. Calling
`@plexus.insert(orders(), Draft(id=4, items=2))` writes all five columns, with
`to_row` filling in the two `NULL` values:

```sql
INSERT INTO "orders" ("id", "items", "status", "submitted_at", "tracking")
 VALUES (?, ?, ?, ?, ?)
-- parameters: [4, 2, "draft", NULL, NULL]
```

If your row type and domain type already match, use the generated
`User::table()` directly.

---

[← README](../README.md) · [Query →](02-query.md)
