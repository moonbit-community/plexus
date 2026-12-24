///|
#derive(Debug, Eq)
pub(all) enum JoinKind {
  Inner
  Left
}

///|
pub impl Show for JoinKind with fn to_string(self) -> String {
  match self {
    Inner => "JOIN"
    Left => "LEFT JOIN"
  }
}

///|
/// One table joined onto a query, with the condition that attaches it.
pub struct Join {
  kind : JoinKind
  table_name : String
  tbl : String
  on : RawExpr
}

///|
/// Inner-join another table, pairing the two tables' column handles.
///
/// Chained joins nest `Cols` to the left, e.g. `((C1, C2), C3)`. Use
/// `Query::map_cols` to flatten or name the combined handles.
pub fn[C1, C2, R2, A] Query::join(
  self : Query[C1, A],
  t : Table[C2, R2],
  on : (C1, C2) -> Expr[Bool],
) -> Query[(C1, C2), A] {
  attach(self, t, on(self.cols, t.cols).raw(), (self.cols, t.cols), Inner)
}

///|
/// Append a join and update the query's column handles.
fn[C1, C2, R2, A, D] attach(
  q : Query[C1, A],
  t : Table[C2, R2],
  on : RawExpr,
  cols : D,
  kind : JoinKind,
) -> Query[D, A] {
  let joins = q.joins.copy()
  joins.push({ kind, table_name: t.table_name, tbl: t.tbl, on, })
  let renamed = q.respec(
    cols~,
    projection=q.projection,
    group=q.group,
    decode=q.decode,
  )
  { ..renamed, joins, }
}

///|
/// Wrapper for the right-hand side of a LEFT JOIN.
///
/// Keeps raw `Column[T]` handles inaccessible so outer-joined columns can only
/// be read as `Column[T?]` via `col` or as `Selection[R?]` via `row`.
struct Nullable[C, R](C, Selection[R])

///|
/// Access one column of the outer-joined table as nullable.
pub fn[C, R, T] Nullable::col(
  self : Nullable[C, R],
  f : (C) -> Column[T],
) -> Column[T?] {
  let Nullable(cols, _) = self
  f(cols).nullable()
}

///|
/// Select the entire outer-joined row as `R?`. Returns `None` when the join
/// did not match; inside `Some`, fields keep their declared non-null types.
pub fn[C, R] Nullable::row(self : Nullable[C, R]) -> Selection[R?] {
  let Nullable(_, all) = self
  all.optional()
}

///|
/// Left-join another table, wrapping its column handles in `Nullable`.
///
/// `on` receives the raw columns because the join condition is evaluated
/// before outer-join NULL padding is applied.
pub fn[C1, C2, R2, A] Query::left_join(
  self : Query[C1, A],
  t : Table[C2, R2],
  on : (C1, C2) -> Expr[Bool],
) -> Query[(C1, Nullable[C2, R2]), A] {
  attach(
    self,
    t,
    on(self.cols, t.cols).raw(),
    (self.cols, Nullable(t.cols, t.all)),
    Left,
  )
}

// Destructuring adapters for joined column tuples.
//
// MoonBit lambdas do not support tuple patterns in parameters, so `split2`
// converts a two-argument function into a single tuple-taking function for
// query combinators.

///|
/// Adapt a two-argument function to take a two-table join tuple.
///
///   |> Query::filter(split2((u, p) => u.age.gte(18) & p.title.ne("draft")))
///
/// Only provided for two tables; for three or more tables, flatten the handles
/// with `Query::map_cols`.
pub fn[A, B, R] split2(f : (A, B) -> R) -> ((A, B)) -> R {
  t => f(t.0, t.1)
}
