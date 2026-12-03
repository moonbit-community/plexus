// These run against a real in-memory SQLite, so what they pin is the driver's
// behaviour against the database rather than against a stub.

///|
struct ItemCols {
  id : @plexus.Column[Int32]
  name : @plexus.Column[String]
  price : @plexus.Column[Double]
  note : @plexus.Column[String?]
}

///|
#derive(Debug, Eq)
struct Item {
  id : Int32
  name : String
  price : Double
  note : String?
}

///|
fn items() -> @plexus.Table[ItemCols, Item] {
  let cols : ItemCols = {
    id: @plexus.Column::new(tbl="i", name="id"),
    name: @plexus.Column::new(tbl="i", name="name"),
    price: @plexus.Column::new(tbl="i", name="price"),
    note: @plexus.Column::new(tbl="i", name="note"),
  }
  @plexus.Table::new(
    table_name="items",
    tbl="i",
    cols~,
    all=@plexus.Selection::new(
      [cols.id.raw(), cols.name.raw(), cols.price.raw(), cols.note.raw()],
      row => Item::{
        id: @plexus.SqlDecode::decode(row[0], "id"),
        name: @plexus.SqlDecode::decode(row[1], "name"),
        price: @plexus.SqlDecode::decode(row[2], "price"),
        note: @plexus.SqlDecode::decode(row[3], "note"),
      },
    ),
    write=@plexus.Binding::new(["id", "name", "price", "note"], v => {
      [
        @plexus.SqlEncode::to_sql_value(v.id),
        @plexus.SqlEncode::to_sql_value(v.name),
        @plexus.SqlEncode::to_sql_value(v.price),
        @plexus.SqlEncode::to_sql_value(v.note),
      ]
    }),
  )
}

///|
/// Run a statement the driver has no reason to model, straight at the binding.
fn ddl(db : @sqlite.Sqlite, sql : String) -> Unit raise {
  let stmt = db.connection().prepare(sql)
  defer drop(stmt)
  // DDL produces no rows, so the first step is also the last one.
  stmt.step() |> ignore
}

///|
fn drop(stmt : @sqlite3.Statement) -> Unit {
  stmt.finalize() catch {
    _ => ()
  }
}

///|
fn schema(db : @sqlite.Sqlite) -> Unit raise {
  ddl(
    db,
    (
      #|CREATE TABLE items (
      #|  id INTEGER PRIMARY KEY,
      #|  name TEXT NOT NULL,
      #|  price REAL NOT NULL,
      #|  note TEXT,
      #|  blob BLOB
      #|)
    ),
  )
}

///|
/// Every storage class survives the round trip, and so does the difference
/// between a missing value and a zero one.
async test "each storage class survives a round trip" {
  @sqlite.with_connection(":memory:", db => {
    schema(db)
    @plexus.insert(items(), Item::{
      id: 1,
      name: "widget",
      price: 9.5,
      note: Some("fragile"),
    }).run(db)
    |> ignore
    @plexus.insert(items(), Item::{
      id: 2,
      name: "sprocket",
      price: 3.0,
      note: None,
    }).run(db)
    |> ignore
    debug_inspect(
      @plexus.from(items()).run(db),
      content=(
        #|[
        #|  { id: 1, name: "widget", price: 9.5, note: Some("fragile") },
        #|  { id: 2, name: "sprocket", price: 3, note: None },
        #|]
      ),
    )
  })
}

///|
/// A NULL read as an `Int64` would arrive as `0`, which is a real value and a
/// wrong answer. Reading the column as a `@sqlite3.Value` is what keeps the two
/// apart, and a LEFT JOIN with no match is the ordinary way to meet the case.
async test "a missing outer-joined row decodes as None, not as zero" {
  @sqlite.with_connection(":memory:", db => {
    schema(db)
    ddl(
      db, "CREATE TABLE tags (item_id INTEGER PRIMARY KEY, tag TEXT NOT NULL)",
    )
    for
      item in [
        Item::{ id: 1, name: "widget", price: 9.5, note: None, },
        Item::{ id: 2, name: "sprocket", price: 3.0, note: None, },
      ] {
      @plexus.insert(items(), item).run(db) |> ignore
    }
    ddl(db, "INSERT INTO tags (item_id, tag) VALUES (1, 'boxed')")
    let tagged = @plexus.from(items())
      |> @plexus.Query::left_join(tags(), (i, t) => i.id.eq_col(t.item_id))
      |> @plexus.Query::map(
        @plexus.split2((i, t) => @plexus.sel2(i.id, t.col(c => c.tag))),
      )
    debug_inspect(
      tagged.run(db),
      content=(
        #|[(1, Some("boxed")), (2, None)]
      ),
    )
  })
}

///|
struct TagCols {
  item_id : @plexus.Column[Int32]
  tag : @plexus.Column[String]
}

///|
#derive(Debug, Eq)
struct Tag {
  item_id : Int32
  tag : String
}

///|
fn tags() -> @plexus.Table[TagCols, Tag] {
  let cols : TagCols = {
    item_id: @plexus.Column::new(tbl="t", name="item_id"),
    tag: @plexus.Column::new(tbl="t", name="tag"),
  }
  @plexus.Table::new(
    table_name="tags",
    tbl="t",
    cols~,
    all=@plexus.Selection::new([cols.item_id.raw(), cols.tag.raw()], row => Tag::{
      item_id: @plexus.SqlDecode::decode(row[0], "item_id"),
      tag: @plexus.SqlDecode::decode(row[1], "tag"),
    }),
    write=@plexus.Binding::new(["item_id", "tag"], v => {
      [
        @plexus.SqlEncode::to_sql_value(v.item_id),
        @plexus.SqlEncode::to_sql_value(v.tag),
      ]
    }),
  )
}

///|
/// Placeholders are numbered across the whole statement, so a query that both
/// filters and limits has to bind them in the order they were written.
async test "a filtered and limited query binds each parameter once" {
  @sqlite.with_connection(":memory:", db => {
    schema(db)
    for id in [1, 2, 3] {
      @plexus.insert(items(), Item::{
        id,
        name: "item-\{id}",
        price: id.to_double(),
        note: None,
      }).run(db)
      |> ignore
    }
    let q = @plexus.from(items())
      |> @plexus.Query::filter(i => i.id.gte(2))
      |> @plexus.Query::map(i => @plexus.sel2(i.id, i.name))
      |> @plexus.Query::limit(1)
    debug_inspect(
      q.run(db),
      content=(
        #|[(2, "item-2")]
      ),
    )
  })
}

///|
/// SQLite's own `changes()` is asked on the same connection, so the count is
/// the one the statement actually produced rather than an assumption.
async test "writes report how many rows they touched" {
  @sqlite.with_connection(":memory:", db => {
    schema(db)
    for id in [1, 2, 3] {
      @plexus.insert(items(), Item::{
        id,
        name: "item-\{id}",
        price: 1.0,
        note: None,
      }).run(db)
      |> ignore
    }
    inspect(
      (@plexus.update(items(), i => i.id.gte(2))
      |> @plexus.Update::set(i => i.name, "renamed")).run(db),
      content="2",
    )
    inspect(@plexus.delete(items(), i => i.id.eq(1)).run(db), content="1")
    inspect(@plexus.delete(items(), i => i.id.eq(99)).run(db), content="0")
  })
}

///|
async test "update groups an OR predicate before applying another filter" {
  @sqlite.with_connection(":memory:", db => {
    schema(db)
    ddl(
      db,
      (
        #|INSERT INTO items (id, name, price) VALUES
        #|  (1, 'one', 1), (2, 'two', 2), (3, 'three', 3)
      ),
    )
    let updated = @plexus.update(items(), i => i.id.eq(1) | i.id.eq(2))
      .set(i => i.name, "updated")
      .filter(i => i.price.gte(2.0))
      .run(db)
    assert_eq(updated, 1)

    let rows = @plexus.from(items())
      .map(i => @plexus.sel2(i.id, i.name))
      .order_by(i => [i.id.asc()])
      .run(db)
    assert_eq(rows, [(1, "one"), (2, "updated"), (3, "three")])
  })
}

///|
async test "delete groups multiple OR predicates across filters" {
  @sqlite.with_connection(":memory:", db => {
    schema(db)
    ddl(
      db,
      (
        #|INSERT INTO items (id, name, price) VALUES
        #|  (1, 'one', 1), (2, 'two', 2), (3, 'three', 3), (4, 'four', 4)
      ),
    )
    let deleted = @plexus.delete(items(), i => i.id.eq(1) | i.id.eq(2))
      .filter(i => i.price.lte(2.0) | i.id.eq(3))
      .filter(i => i.id.gte(2))
      .run(db)
    assert_eq(deleted, 1)

    let remaining = @plexus.from(items())
      .map(i => @plexus.sel(i.id))
      .order_by(i => [i.id.asc()])
      .run(db)
    assert_eq(remaining, [1, 3, 4])
  })
}

///|
/// The transaction combinator's contract, against a database that really does
/// undo the work.
async test "a rolled back transaction leaves nothing behind" {
  @sqlite.with_connection(":memory:", db => {
    schema(db)
    try {
      let _ : Unit = @plexus.transaction(@plexus.Tx::new(db), conn => {
        @plexus.insert(items(), Item::{
          id: 1,
          name: "widget",
          price: 1.0,
          note: None,
        }).run(conn)
        |> ignore
        raise @plexus.DecodeError::Malformed("changed my mind")
      })
      fail("expected the body's error to propagate")
    } catch {
      @plexus.Malformed(_) => ()
      e => raise e
    }
    inspect(@plexus.from(items()).run(db).length(), content="0")
    let kept = @plexus.transaction(@plexus.Tx::new(db), conn => {
      @plexus.insert(items(), Item::{
        id: 2,
        name: "sprocket",
        price: 2.0,
        note: None,
      }).run(conn)
    })
    inspect(kept, content="1")
    inspect(@plexus.from(items()).run(db).length(), content="1")
  })
}

///|
/// Nesting against a database that really does refuse a second `BEGIN`.
///
/// SQLite answers `cannot start a transaction within a transaction`, so this
/// is the test that would fail if an inner scope ever sent one — and the one
/// that shows both writes were committed by the single outer `COMMIT`.
async test "nested transactions commit once, against SQLite" {
  @sqlite.with_connection(":memory:", db => {
    schema(db)
    let tx = @plexus.Tx::new(db)
    @plexus.transaction(tx, _ => {
      @plexus.transaction(tx, conn => {
        @plexus.insert(items(), Item::{
          id: 1,
          name: "widget",
          price: 1.0,
          note: None,
        }).run(conn)
        |> ignore
      })
      @plexus.transaction(tx, conn => {
        @plexus.insert(items(), Item::{
          id: 2,
          name: "sprocket",
          price: 2.0,
          note: None,
        }).run(conn)
        |> ignore
      })
    })
    inspect(@plexus.from(items()).run(db).length(), content="2")
  })
}

///|
/// And the other half of the same guarantee: a nested failure takes the
/// writes that came before it with it.
async test "a nested failure undoes the enclosing transaction, against SQLite" {
  @sqlite.with_connection(":memory:", db => {
    schema(db)
    let tx = @plexus.Tx::new(db)
    try {
      let _ : Unit = @plexus.transaction(tx, _ => {
        @plexus.transaction(tx, conn => {
          @plexus.insert(items(), Item::{
            id: 1,
            name: "widget",
            price: 1.0,
            note: None,
          }).run(conn)
          |> ignore
        })
        @plexus.transaction(tx, _ => raise @plexus.DecodeError::Malformed("no"))
      })
      fail("expected the nested failure to propagate")
    } catch {
      @plexus.Malformed(_) => ()
      e => raise e
    }
    inspect(@plexus.from(items()).run(db).length(), content="0")
  })
}

///|
/// A statement the database rejects comes back as plexus's own failure, carrying
/// what SQLite said about it.
///
/// The binding captures `sqlite3_errmsg` where the call failed, so the message
/// is always there — there is no window in which asking the connection after
/// the fact comes back empty.
async test "a broken statement fails as a DbError" {
  @sqlite.with_connection(":memory:", db => {
    try {
      let _ = @plexus.from(items()).run(db)
      fail("expected the missing table to be reported")
    } catch {
      // Matched apart rather than stringified: `"\{e}"` renders only the
      // constructor's path, so the message has to be read off the payload.
      @plexus.QueryFailed(sql~, message~) => {
        assert_true(sql.contains("FROM \"items\""))
        assert_true(message.contains("no such table: items"))
        assert_true(message.contains("code=Error"))
      }
      e => raise e
    }
  })
}
