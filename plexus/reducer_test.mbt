///|
test "a whole-table summary is one aggregate query" {
  inspect(
    (@plexus.from(users()) |> @plexus.Query::reduce(_ => @plexus.count())).to_sql().0,
    content=(
      #|SELECT COUNT(*)
      #|  FROM "users" AS u
    ),
  )
}

///|
/// `zip` computes several summaries in one pass, which is what an aggregate
/// query does anyway.
test "several summaries share one query" {
  let (sql, params) = (@plexus.from(users())
  |> @plexus.Query::filter(u => u.deleted_at.is_none())
  |> @plexus.Query::reduce(u => {
    @plexus.count().zip(@plexus.min(u.age)).zip(@plexus.max(u.age))
  })).to_sql()
  inspect(
    sql,
    content=(
      #|SELECT COUNT(*), MIN(u."age"), MAX(u."age")
      #|  FROM "users" AS u
      #| WHERE u."deleted_at" IS NULL
    ),
  )
  debug_inspect(
    params,
    content=(
      #|[]
    ),
  )
}

///|
test "summaries decode into their own types" {
  let q = @plexus.from(users())
    |> @plexus.Query::reduce(u => {
      @plexus.count().zip(@plexus.min(u.age)).zip(@plexus.avg(u.age))
    })
  let row : @plexus.Row = [
      @plexus.SqlValue::VInt(3),
      @plexus.SqlValue::VInt(18),
      @plexus.SqlValue::VDouble(25.5),
    ][:]
  debug_inspect(
    (q.decode)(row),
    content=(
      #|((3, Some(18)), Some(25.5))
    ),
  )
}

///|
/// An empty table gives no minimum, which is why `min` reads as optional while
/// `count` does not.
test "an empty table has a count but no minimum" {
  let q = @plexus.from(users())
    |> @plexus.Query::reduce(u => @plexus.count().zip(@plexus.min(u.age)))
  let row : @plexus.Row = [@plexus.SqlValue::VInt(0), @plexus.SqlValue::VNull][:]
  debug_inspect(
    (q.decode)(row),
    content=(
      #|(0, None)
    ),
  )
}

///|
test "grouping projects the key alongside the summary" {
  let (sql, _) = (@plexus.from(users())
  |> @plexus.Query::group_by(u => u.name, u => {
    @plexus.count().zip(@plexus.avg(u.age))
  })).to_sql()
  inspect(
    sql,
    content=(
      #|SELECT u."name", COUNT(*), AVG(u."age")
      #|  FROM "users" AS u
      #| GROUP BY u."name"
    ),
  )
}

///|
test "a grouped row decodes into key and summary" {
  let q = @plexus.from(users())
    |> @plexus.Query::group_by(u => u.name, _ => @plexus.count())
  let row : @plexus.Row = [
      @plexus.SqlValue::VText("alice"),
      @plexus.SqlValue::VInt(2),
    ][:]
  debug_inspect(
    (q.decode)(row),
    content=(
      #|("alice", 2)
    ),
  )
}

///|
/// Filters still apply before grouping, and the parameters stay in textual
/// order across the whole statement.
test "filters and limits compose with grouping" {
  let (sql, params) = (@plexus.from(users())
  |> @plexus.Query::filter(u => u.age.gte(18))
  |> @plexus.Query::group_by(u => u.name, _ => @plexus.count())
  |> @plexus.Query::limit(10)).to_sql()
  inspect(
    sql,
    content=(
      #|SELECT u."name", COUNT(*)
      #|  FROM "users" AS u
      #| WHERE u."age" >= ?
      #| GROUP BY u."name"
      #| LIMIT ?
    ),
  )
  debug_inspect(
    params,
    content=(
      #|[VInt(18), VInt(10)]
    ),
  )
}

///|
/// Aggregates work over a join too: the reducer sees both tables' columns.
test "a summary over a join" {
  inspect(
    (@plexus.from(users())
    |> @plexus.Query::join(posts(), (u, p) => u.id.eq_col(p.author_id))
    |> @plexus.Query::group_by(
      @plexus.split2((u, _p) => u.name),
      @plexus.split2((_u, p) => @plexus.count_of(p.id)),
    )).to_sql().0,
    content=(
      #|SELECT u."name", COUNT(p."id")
      #|  FROM "users" AS u
      #|  JOIN "posts" AS p ON u."id" = p."author_id"
      #| GROUP BY u."name"
    ),
  )
}
