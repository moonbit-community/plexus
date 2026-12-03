///|
struct UserCols {
  id : @plexus.Column[Int32]
  name : @plexus.Column[String]
  age : @plexus.Column[Int32]
  deleted_at : @plexus.Column[String?]
}

///|
#derive(Debug, Eq)
struct User {
  id : Int32
  name : String
}

///|
fn users() -> @plexus.Table[UserCols, User] {
  let cols : UserCols = {
    id: @plexus.Column::new(tbl="u", name="id"),
    name: @plexus.Column::new(tbl="u", name="name"),
    age: @plexus.Column::new(tbl="u", name="age"),
    deleted_at: @plexus.Column::new(tbl="u", name="deleted_at"),
  }
  @plexus.Table::new(
    table_name="users",
    tbl="u",
    cols~,
    all=@plexus.sel2(cols.id, cols.name).into2((id, name) => User::{ id, name, }),
    write=@plexus.Binding::new(["id", "name"], u => {
      [
        @plexus.SqlEncode::to_sql_value(u.id),
        @plexus.SqlEncode::to_sql_value(u.name),
      ]
    }),
  )
}

///|
test "select all columns" {
  inspect(
    @plexus.from(users()).to_sql().0,
    content=(
      #|SELECT u."id", u."name"
      #|  FROM "users" AS u
    ),
  )
}

///|
test "filter and project" {
  inspect(
    (@plexus.from(users())
    |> @plexus.Query::filter(u => u.age.gte(18) & u.deleted_at.is_none())
    |> @plexus.Query::map(u => @plexus.sel2(u.id, u.name))).to_sql().0,
    content=(
      #|SELECT u."id", u."name"
      #|  FROM "users" AS u
      #| WHERE u."age" >= ? AND u."deleted_at" IS NULL
    ),
  )
}

///|
test "order and limit" {
  inspect(
    (@plexus.from(users())
    |> @plexus.Query::filter(u => u.age.gte(18))
    |> @plexus.Query::map(u => @plexus.sel(u.name))
    |> @plexus.Query::order_by(u => [u.name.asc(), u.id.desc()])
    |> @plexus.Query::limit(20)).to_sql().0,
    content=(
      #|SELECT u."name"
      #|  FROM "users" AS u
      #| WHERE u."age" >= ?
      #| ORDER BY u."name" ASC, u."id" DESC
      #| LIMIT ?
    ),
  )
}

///|
test "multiple filters are ANDed" {
  inspect(
    (@plexus.from(users())
    |> @plexus.Query::filter(u => u.age.gte(18))
    |> @plexus.Query::filter(u => u.name.ne("admin"))
    |> @plexus.Query::map(u => @plexus.sel(u.id))).to_sql().0,
    content=(
      #|SELECT u."id"
      #|  FROM "users" AS u
      #| WHERE u."age" >= ?
      #|   AND u."name" <> ?
    ),
  )
}

///|
test "sqlite select groups an OR predicate when another filter is added" {
  let query = @plexus.from(users())
    |> @plexus.Query::filter(u => u.age.gte(18) | u.name.eq("admin"))
  let (sql, params) = query.to_sql(dialect=Sqlite)
  assert_eq(
    sql,
    (
      #|SELECT u."id", u."name"
      #|  FROM "users" AS u
      #| WHERE u."age" >= ? OR u."name" = ?
    ),
  )
  assert_eq(params, [VInt(18), VText("admin")])

  let (sql, params) = query.filter(u => u.id.eq(7)).to_sql(dialect=Sqlite)
  assert_eq(
    sql,
    (
      #|SELECT u."id", u."name"
      #|  FROM "users" AS u
      #| WHERE (u."age" >= ? OR u."name" = ?)
      #|   AND u."id" = ?
    ),
  )
  assert_eq(params, [VInt(18), VText("admin"), VInt(7)])
}

///|
test "params follow textual order" {
  let (_, params) = (@plexus.from(users())
  |> @plexus.Query::filter(u => u.age.gte(18))
  |> @plexus.Query::map(u => @plexus.sel(u.name))
  |> @plexus.Query::limit(20)).to_sql()
  debug_inspect(params, content="[VInt(18), VInt(20)]")
}

///|
test "decoder follows the projection" {
  let q = @plexus.from(users())
    |> @plexus.Query::map(u => @plexus.sel2(u.id, u.name))
  let row : @plexus.Row = [
      @plexus.SqlValue::VInt(7),
      @plexus.SqlValue::VText("alice"),
    ][:]
  debug_inspect(
    (q.decode)(row),
    content=(
      #|(7, "alice")
    ),
  )
}

///|
test "into2 lifts a tuple into a struct" {
  let q = @plexus.from(users())
    |> @plexus.Query::map(u => {
      @plexus.sel2(u.id, u.name).into2((id, name) => User::{ id, name, })
    })
  let row : @plexus.Row = [
      @plexus.SqlValue::VInt(7),
      @plexus.SqlValue::VText("alice"),
    ][:]
  debug_inspect(
    (q.decode)(row),
    content=(
      #|{ id: 7, name: "alice" }
    ),
  )
}
