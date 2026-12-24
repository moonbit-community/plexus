///|
/// A SELECT statement under construction and its row decoder.
///
/// `Cols` holds the column handles available to combinators (a single table's
/// `Cols` struct initially, or a tuple after joins). `A` is the decoded row
/// type, defaulting to the table's row type until changed by `map`, `reduce`,
/// or `group_by`.
pub struct Query[Cols, A] {
  source : String
  source_tbl : String
  joins : Array[Join]
  cols : Cols
  projection : Array[RawExpr]
  wheres : Array[RawExpr]
  group : Array[RawExpr]
  order : Array[OrderKey]
  limit_n : Int32?
  decode : (Row) -> A raise DecodeError
}

///|
/// Start a query from a table, selecting all of its declared columns.
pub fn[C, R] from(t : Table[C, R]) -> Query[C, R] {
  {
    source: t.table_name,
    source_tbl: t.tbl,
    joins: [],
    cols: t.cols,
    projection: t.all.exprs.copy(),
    wheres: [],
    group: [],
    order: [],
    limit_n: None,
    decode: t.all.read,
  }
}

///|
/// Rebuild a query with a new projection, decoder, and column handles.
///
/// Used by `map`, `map_cols`, `reduce`, and `group_by`, which change `Query`'s
/// type parameters and therefore cannot use struct update syntax `{ ..self }`.
fn[C, A, D, B] Query::respec(
  self : Query[C, A],
  cols~ : D,
  projection~ : Array[RawExpr],
  group~ : Array[RawExpr],
  decode~ : (Row) -> B raise DecodeError,
) -> Query[D, B] {
  {
    source: self.source,
    source_tbl: self.source_tbl,
    joins: self.joins,
    cols,
    projection,
    wheres: self.wheres,
    group,
    order: self.order,
    limit_n: self.limit_n,
    decode,
  }
}

///|
/// Add a WHERE condition. Multiple calls are ANDed together.
pub fn[C, A] Query::filter(
  self : Query[C, A],
  f : (C) -> Expr[Bool],
) -> Query[C, A] {
  let wheres = self.wheres.copy()
  wheres.push(f(self.cols).raw())
  { ..self, wheres, }
}

///|
/// Replace the SELECT projection and its row decoder.
pub fn[C, R, O] Query::map(
  self : Query[C, R],
  f : (C) -> Selection[O],
) -> Query[C, O] {
  let s = f(self.cols)
  self.respec(
    cols=self.cols,
    projection=s.exprs.copy(),
    group=self.group,
    decode=s.read,
  )
}

///|
/// Transform the column handles carried by the query without changing the SQL.
///
/// Useful after chained joins, which nest handles to the left (`((C1, C2), C3)`),
/// to flatten them into a tuple or named struct for subsequent combinators.
pub fn[C, D, A] Query::map_cols(
  self : Query[C, A],
  f : (C) -> D,
) -> Query[D, A] {
  self.respec(
    cols=f(self.cols),
    projection=self.projection,
    group=self.group,
    decode=self.decode,
  )
}

///|
/// Collapse the query into a single aggregate summary row.
///
/// Takes a `Reducer` instead of a `Selection` so non-aggregate columns cannot
/// be projected alongside aggregates.
pub fn[C, A, S] Query::reduce(
  self : Query[C, A],
  f : (C) -> Reducer[S],
) -> Query[C, S] {
  let r = f(self.cols).selection()
  self.respec(
    cols=self.cols,
    projection=r.exprs.copy(),
    group=[],
    decode=r.read,
  )
}

///|
/// Group rows by `key` and compute a `Reducer` summary for each group.
///
/// The grouping column is the only non-aggregate column included in the
/// projection, keeping the generated aggregate query valid SQL.
pub fn[C, A, K : SqlDecode, S] Query::group_by(
  self : Query[C, A],
  key : (C) -> Column[K],
  f : (C) -> Reducer[S],
) -> Query[C, (K, S)] {
  let k = key(self.cols)
  let r = f(self.cols).selection()
  let name = k.name
  let projection = [k.raw()]
  projection.push_iter(r.exprs.iter())
  self.respec(cols=self.cols, projection~, group=[k.raw()], decode=row => {
    (SqlDecode::decode(row[0], name), (r.read)(row[1:]))
  })
}

///|
/// Set the ORDER BY keys, replacing any previous ordering.
pub fn[C, A] Query::order_by(
  self : Query[C, A],
  f : (C) -> Array[OrderKey],
) -> Query[C, A] {
  { ..self, order: f(self.cols), }
}

///|
/// Limit the maximum number of returned rows.
pub fn[C, A] Query::limit(self : Query[C, A], n : Int32) -> Query[C, A] {
  { ..self, limit_n: Some(n), }
}

///|
/// Render the query to SQL text and its bound parameters in placeholder order.
pub fn[C, A] Query::to_sql(
  self : Query[C, A],
  dialect~ : Dialect = Dialect::Sqlite,
) -> (String, Array[SqlValue]) raise StatementError {
  self.check_aliases()
  let em = Emitter::new(dialect)
  let buf = StringBuilder()
  buf.write_string("SELECT " + self.select_list(em))
  buf.write_string("\n  FROM \"\{self.source}\" AS \{self.source_tbl}")
  for j in self.joins {
    buf.write_string(
      "\n  \{j.kind} \"\{j.table_name}\" AS \{j.tbl} ON \{em.expr(j.on)}",
    )
  }
  buf.write_string(em.where_clause(self.wheres, indent=" "))
  if self.group.length() > 0 {
    buf.write_string(
      "\n GROUP BY " + self.group.map(g => em.expr(g)).join(", "),
    )
  }
  if self.order.length() > 0 {
    let keys = self.order.map(k => "\{em.expr(k.expr)} \{k.dir}")
    buf.write_string("\n ORDER BY " + keys.join(", "))
  }
  if self.limit_n is Some(n) {
    buf.write_string("\n LIMIT \{em.param(VInt(n.to_int64()))}")
  }
  (buf.to_string(), em.params)
}

///|
/// Verify that every table in the query has a distinct alias to prevent
/// ambiguous column references.
fn[C, A] Query::check_aliases(self : Query[C, A]) -> Unit raise StatementError {
  let seen = [self.source_tbl]
  for j in self.joins {
    guard !seen.contains(j.tbl) else { raise DuplicateAlias(tbl=j.tbl) }
    seen.push(j.tbl)
  }
}

///|
/// Render the SELECT list in projection order.
///
/// Each expression must be rendered only once because `Emitter::expr` appends
/// literals to `params` as it runs.
fn[C, A] Query::select_list(self : Query[C, A], em : Emitter) -> String {
  self.projection.map(p => em.expr(p)).join(", ")
}
