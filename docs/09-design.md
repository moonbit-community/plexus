# 9. Design notes

[← Schema](08-schema.md) · [README](../README.md)

This page documents how the types evolved, the main API patterns used across
plexus, its safety checks, and its current limitations.

## Evolution of the design

```mermaid
flowchart LR
    S0["0. name-keyed Row"] --> S1["1. positional"]
    S1 --> S2["2. codegen"]
    S2 --> S3["3. DML"]
    S3 --> S4["4. JOIN"]
    S4 --> S5["5. row vs domain"]
    S5 --> S6["6. outer-join nullability"]
    S6 --> S7["7. execution"]
    S7 --> S8["8. naming joined columns"]
    S8 --> S9["9. aggregation"]
    S9 --> S10["10. real drivers"]
    S10 --> S11["11. typed rows"]
    S11 --> S12["12. nested transactions"]
    S12 --> S13["13. the binding caught up"]

    S0 -.- D0["Table held a decoder<br/>row.get(name)"]
    S1 -.- D1["Selection introduced<br/>projection + decoder as one"]
    S2 -.- D2["Selection::new exposed<br/>so generated code can build it"]
    S3 -.- D3["Binding introduced<br/>Table gained write"]
    S4 -.- D4["Query gained joins<br/>Cols became a tuple"]
    S5 -.- D5["Binding::contramap<br/>table_of names the seam"]
    S6 -.- D6["abstract Nullable<br/>reachable only via col / row"]
    S7 -.- D7["Driver trait<br/>transaction combinator"]
    S8 -.- D8["split2 destructures<br/>map_cols names"]
    S9 -.- D9["Reducer holds only aggregates<br/>zip for one pass"]
    S10 -.- D10["Driver became async<br/>drivers moved to src/driver"]
    S11 -.- D11["RowShape::Typed<br/>typeof(e), e per column"]
    S12 -.- D12["Driver split into Executor + Driver<br/>Tx counts the nesting"]
    S13 -.- D13["RowShape removed<br/>@sqlite3.Value carries the class"]

    classDef note fill:#f6f8fa,stroke:#d0d7de,color:#24292f
    class D0,D1,D2,D3,D4,D5,D6,D7,D8,D9,D10,D11,D12,D13 note
```

| Step | Change | Why |
|---|---|---|
| 0 | `Table { cols, decoder }`, `Row` a map from column name to value | first sketch |
| 1 | `Row = ArrayView[SqlValue]`, `Selection[Out]` carries projection and decoder, `Table { .., all }` | projection order and decode order can no longer disagree |
| 2 | `Selection::new` made public | generated code lives in another package and has to build one |
| 3 | `Binding[In]` added, `Table { .., write }` | INSERT needs the value-to-row direction |
| 4 | `Query { .., joins }`, `Query::join` makes `Cols` a tuple | more than one table |
| 5 | `Binding::contramap` added, generator emits `table_of`, attribute became `#plexus.table` | the row type and the domain type are different things, and the mapping is written by hand |
| 6 | `left_join` returns the abstract `Nullable[C, R]`, `Selection::optional` added | make outer-join nullability enforced by the type |
| 7 | `Driver` trait and `transaction`, `run` / `one` / `first` on every statement | build the SQL and run it |
| 8 | `split2` and `Query::map_cols` added | stand in for the lambda destructuring MoonBit lacks |
| 9 | `Reducer[Out]` with `Query::reduce` / `group_by` | keep `Reducer` itself to aggregate expressions only |
| 10 | `Driver` and `run` / `one` / `first` / `transaction` became `async`, drivers moved to `src/driver` | the PostgreSQL client for MoonBit is async, and a synchronous trait cannot hold it |
| 11 | `RowShape` on `Driver`, `columns~` on `query` | the SQLite binding at the time reported neither a result column's type nor its nullness, and guessing would silently return wrong values (see step 13) |
| 12 | `Driver` split into `Executor` + `Driver : Executor`, `Tx[D]` added, `transaction` takes a `Tx` | two repositories that each bracket their own work must not send `BEGIN` twice, and a transaction body should not commit directly |
| 13 | `RowShape` removed, `Executor::row_shape` and `to_sql(shape~)` with it | `moonbit-community/sqlite3@0.2.0` added `Value`, which binds and reads SQLite's storage class directly, removing the need for step 11's workaround |

## Core API patterns

### Pairing projections with decoders

`Selection` pairs which columns to project with how to decode them, `Binding`
does the same for writes, and `Reducer` does it for aggregates. Keeping the two
halves separate makes it easy to add a column to a projection without updating
the decoder. The code generator emits both halves in a single pass over the same
field list so they stay in sync.

### Making invalid states unrepresentable or explicit

`Reducer` is opaque so a `Reducer` itself can contain only aggregate
expressions. `Nullable` has no exposed representation, so the nullability
introduced by an outer join cannot be dropped accidentally. When an invariant
cannot be expressed in the type system (such as a shipped order missing a
tracking number, or a stored row with no matching domain state), the mapping
raises an error instead.

### Requiring explicit predicates on DML

`update` and `delete` take their filter predicate as a positional argument
instead of an optional chained method, because omitting a chained call would
silently rewrite or delete the whole table. `update_all` and `delete_all` exist
so unfiltered writes are explicit at the call site.

## Safety checks

| Situation | Behaviour |
|---|---|
| INSERT with no rows | raises `EmptyInsert` |
| UPDATE with no assignment | raises `EmptyUpdate` |
| column count not matching value count | raises `ArityMismatch` |
| joining on a repeated alias (self-join) | raises `DuplicateAlias` |
| UPDATE / DELETE without a predicate | you must call `update_all` / `delete_all` |
| `one` finding zero or several rows | raises `NotFound` / `TooManyRows` |
| a transaction body failing | ROLLBACK, then the same error is re-raised |
| a nested transaction failing and the enclosing body carrying on | ROLLBACK, then `RollbackOnly` carrying the original cause |
| a column read as a type it does not hold | raises `TypeMismatch` |
| a NULL where a driver would otherwise report `0` | the SQLite driver reads every column as a `@sqlite3.Value`, which names the storage class |

## Current limitations

- **Aliasing and self-joins:** the `Column` values inside `Cols` bake in the table alias, so `Table` would need to store `cols` as `(String) -> Cols`.
- **Security type parameter:** `Table[Sec, Cols, R]`, matching Acadia's `Table Unrestricted Food`. This is still only an idea; the generator currently ignores `security`.
- **PostgreSQL DDL:** the type mapping table is implemented, but `generate` only emits SQLite DDL. Postgres requires less work than SQLite because its `ALTER TABLE` supports more operations directly.
- **Applying migrations:** there is no `migrate` subcommand yet to run `.sql` files through an `Executor`.
- **Composite primary keys and multi-column unique constraints:** `#plexus.id` marks a single column.
- **Subqueries and CTEs:** `RawExpr` has no constructor for a nested `SELECT`.
- **`RETURNING`:** DML statements currently return only a row count.

## Examples in the repository

`e2etests/annotated_schema` contains two entities and the SQLite migration
generated from them.

| File and type | Demonstrates |
|---|---|
| `entities.mbt` (`User`) | using the generated table directly |
| `orders.mbt` (`OrderRow` / `Order`) | mapping a row type to a domain sum type through `table_of` |

Other features are tested alongside their implementations: joins, `Nullable`,
`map_cols`, and `split2` in `plexus/join_test.mbt`; aggregation in
`plexus/reducer_test.mbt`; nested transactions in
`plexus/driver/fake/fake_test.mbt` and against a real database in
`plexus/driver/sqlite/sqlite_test.mbt`.

## Code generator internals

The generator parses MoonBit source with
[`moonbitlang/parser`](https://mooncakes.io/docs/moonbitlang/parser).
Attributes are read from the raw text in `Attribute.raw`, because `parsed` is
not populated for user-defined namespaces and `name()` drops the namespace
(`#plexus.id` and `#morm.id` both report `"id"`).

The generator takes source strings and returns generated strings, keeping file
I/O in the CLI so the parse, lower, and emit pipeline can be tested without
touching the filesystem.

---

[← Schema](08-schema.md) · [README](../README.md)
