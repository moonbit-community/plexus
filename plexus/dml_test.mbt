///|
test "insert writes every bound column" {
  let (sql, params) = @plexus.insert(users(), User::{ id: 1, name: "alice", }).to_sql()
  inspect(
    sql,
    content=(
      #|INSERT INTO "users" ("id", "name")
      #| VALUES (?, ?)
    ),
  )
  debug_inspect(
    params,
    content=(
      #|[VInt(1), VText("alice")]
    ),
  )
}

///|
test "insert_many emits one statement" {
  inspect(
    @plexus.insert_many(users(), [
      User::{ id: 1, name: "alice", },
      User::{ id: 2, name: "bob", },
    ]).to_sql().0,
    content=(
      #|INSERT INTO "users" ("id", "name")
      #| VALUES (?, ?), (?, ?)
    ),
  )
}

///|
test "insert_except omits a generated key" {
  let (sql, params) = @plexus.insert_except(
    users(),
    User::{ id: 0, name: "alice", },
    omit=["id"],
  ).to_sql()
  inspect(
    sql,
    content=(
      #|INSERT INTO "users" ("name")
      #| VALUES (?)
    ),
  )
  debug_inspect(
    params,
    content=(
      #|[VText("alice")]
    ),
  )
}

///|
test "insert with no rows is rejected" {
  try {
    let _ = @plexus.insert_many(users(), []).to_sql()
    fail("expected EmptyInsert")
  } catch {
    e =>
      debug_inspect(
        e,
        content=(
          #|EmptyInsert(table="users")
        ),
      )
  }
}

///|
test "update sets and filters in textual parameter order" {
  let (sql, params) = (@plexus.update(users(), u => u.id.eq(7))
  |> @plexus.Update::set(u => u.name, "bob")).to_sql()
  inspect(
    sql,
    content=(
      #|UPDATE "users" AS u
      #|    SET "name" = ?
      #|  WHERE u."id" = ?
    ),
  )
  debug_inspect(
    params,
    content=(
      #|[VText("bob"), VInt(7)]
    ),
  )
}

///|
test "update accumulates filters" {
  inspect(
    (@plexus.update(users(), u => u.age.gte(18))
    |> @plexus.Update::set(u => u.name, "bob")
    |> @plexus.Update::filter(u => u.deleted_at.is_none())).to_sql().0,
    content=(
      #|UPDATE "users" AS u
      #|    SET "name" = ?
      #|  WHERE u."age" >= ?
      #|    AND u."deleted_at" IS NULL
    ),
  )
}

///|
test "postgres update groups an initial OR predicate" {
  let (sql, params) = (@plexus.update(users(), u => u.id.eq(7) | u.id.eq(9))
  |> @plexus.Update::set(u => u.name, "bob")
  |> @plexus.Update::filter(u => u.age.gte(18))).to_sql(dialect=Postgres)
  assert_eq(
    sql,
    (
      #|UPDATE "users" AS u
      #|    SET "name" = $1
      #|  WHERE (u."id" = $2 OR u."id" = $3)
      #|    AND u."age" >= $4
    ),
  )
  assert_eq(params, [VText("bob"), VInt(7), VInt(9), VInt(18)])
}

///|
test "update without an assignment is rejected" {
  try {
    let _ = @plexus.update(users(), u => u.id.eq(7)).to_sql()
    fail("expected EmptyUpdate")
  } catch {
    e =>
      debug_inspect(
        e,
        content=(
          #|EmptyUpdate(table="users")
        ),
      )
  }
}

///|
test "update_all is unfiltered" {
  inspect(
    (@plexus.update_all(users()) |> @plexus.Update::set(u => u.name, "bob")).to_sql().0,
    content=(
      #|UPDATE "users" AS u
      #|    SET "name" = ?
    ),
  )
}

///|
test "delete requires a predicate" {
  let (sql, params) = @plexus.delete(users(), u => u.id.eq(7)).to_sql()
  inspect(
    sql,
    content=(
      #|DELETE FROM "users" AS u
      #|  WHERE u."id" = ?
    ),
  )
  debug_inspect(
    params,
    content=(
      #|[VInt(7)]
    ),
  )
}

///|
test "postgres delete groups an appended OR predicate" {
  let (sql, params) = (@plexus.delete(users(), u => u.age.gte(18))
  |> @plexus.Delete::filter(u => u.id.eq(7) | u.id.eq(9))).to_sql(
    dialect=Postgres,
  )
  assert_eq(
    sql,
    (
      #|DELETE FROM "users" AS u
      #|  WHERE u."age" >= $1
      #|    AND (u."id" = $2 OR u."id" = $3)
    ),
  )
  assert_eq(params, [VInt(18), VInt(7), VInt(9)])
}

///|
test "delete_all is unfiltered" {
  inspect(
    @plexus.delete_all(users()).to_sql().0,
    content=(
      #|DELETE FROM "users" AS u
    ),
  )
}
