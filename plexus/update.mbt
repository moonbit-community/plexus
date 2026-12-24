///|
/// An UPDATE statement over one table.
///
/// Carries `Cols` so assignments and predicates use the same typed column
/// handles as `Query`.
pub struct Update[Cols] {
  table_name : String
  tbl : String
  cols : Cols
  sets : Array[(String, RawExpr)]
  wheres : Array[RawExpr]
}

///|
/// Update rows matching `pred`.
///
/// Requires a predicate up front to prevent accidental table-wide updates.
pub fn[C, R] update(t : Table[C, R], pred : (C) -> Expr[Bool]) -> Update[C] {
  {
    table_name: t.table_name,
    tbl: t.tbl,
    cols: t.cols,
    sets: [],
    wheres: [pred(t.cols).raw()],
  }
}

///|
/// Update every row in the table.
///
/// Separate from `update` so unfiltered writes are explicit at the call site.
pub fn[C, R] update_all(t : Table[C, R]) -> Update[C] {
  { table_name: t.table_name, tbl: t.tbl, cols: t.cols, sets: [], wheres: [], }
}

///|
/// Assign `v` to the column selected by `f`. The value type must match the
/// column type.
pub fn[C, T : SqlEncode] Update::set(
  self : Update[C],
  f : (C) -> Column[T],
  v : T,
) -> Update[C] {
  let sets = self.sets.copy()
  sets.push((f(self.cols).name, Lit(SqlEncode::to_sql_value(v))))
  { ..self, sets, }
}

///|
/// Add a WHERE condition. Multiple calls are ANDed together.
pub fn[C] Update::filter(self : Update[C], f : (C) -> Expr[Bool]) -> Update[C] {
  let wheres = self.wheres.copy()
  wheres.push(f(self.cols).raw())
  { ..self, wheres, }
}

///|
pub fn[C] Update::to_sql(
  self : Update[C],
  dialect~ : Dialect = Dialect::Sqlite,
) -> (String, Array[SqlValue]) raise StatementError {
  guard self.sets.length() > 0 else { raise EmptyUpdate(table=self.table_name) }
  let em = Emitter::new(dialect)
  let buf = StringBuilder()
  buf.write_string("UPDATE \"\{self.table_name}\" AS \{self.tbl}")
  // Emit SET before WHERE so bound parameters stay in SQL textual order.
  let assignments = self.sets.map(pair => {
    let (name, value) = pair
    "\"\{name}\" = \{em.expr(value)}"
  })
  buf.write_string("\n    SET " + assignments.join(", "))
  buf.write_string(em.where_clause(self.wheres, indent="  "))
  (buf.to_string(), em.params)
}
