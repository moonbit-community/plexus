///|
/// An aggregate projection computed across multiple rows and its row decoder.
///
/// Wraps `Selection` opaquely so it can only be constructed from aggregate
/// expressions. This prevents projecting ungrouped bare columns alongside
/// aggregates, which SQL rejects.
struct Reducer[Out](Selection[Out])

///|
/// Unwrap the underlying `Selection` for the query builder. Kept private so
/// callers cannot bypass `Reducer`'s aggregate-only restriction.
fn[Out] Reducer::selection(self : Reducer[Out]) -> Selection[Out] {
  let Reducer(s) = self
  s
}

///|
/// Build a single-column aggregate `Reducer` decoded as `T`.
///
/// `key` is the name reported in decode errors (the column name for column
/// aggregates, or the function name for `COUNT(*)`).
fn[T : SqlDecode] agg(f : String, arg : RawExpr?, key~ : String) -> Reducer[T] {
  Reducer(Selection::new([Agg(f, arg)], row => SqlDecode::decode(row[0], key)))
}

///|
/// Count all rows (`COUNT(*)`). Returns `0` when there are no rows.
pub fn count() -> Reducer[Int32] {
  agg("COUNT", None, key="count")
}

///|
/// Count rows where `c` is non-NULL.
pub fn[T] count_of(c : Column[T]) -> Reducer[Int32] {
  agg("COUNT", Some(c.raw()), key="count")
}

///|
/// Minimum value of `c`, or `None` when there are no rows.
pub fn[T : SqlDecode + SqlOrd] min(c : Column[T]) -> Reducer[T?] {
  agg("MIN", Some(c.raw()), key=c.name)
}

///|
/// Maximum value of `c`, or `None` when there are no rows.
pub fn[T : SqlDecode + SqlOrd] max(c : Column[T]) -> Reducer[T?] {
  agg("MAX", Some(c.raw()), key=c.name)
}

///|
/// Sum of `c`, or `None` when there are no rows.
pub fn[T : SqlDecode + SqlNum] sum(c : Column[T]) -> Reducer[T?] {
  agg("SUM", Some(c.raw()), key=c.name)
}

///|
/// Mean of `c`, or `None` when there are no rows.
///
/// Always returns `Double?` regardless of the column's numeric type.
pub fn[T : SqlNum] avg(c : Column[T]) -> Reducer[Double?] {
  agg("AVG", Some(c.raw()), key=c.name)
}

///|
/// Combine two reducers in the same query pass. Pair with `map` to build
/// multi-field summaries without needing `map2`..`mapN` helpers.
pub fn[A, B] Reducer::zip(
  self : Reducer[A],
  other : Reducer[B],
) -> Reducer[(A, B)] {
  Reducer(self.selection().zip(other.selection()))
}

///|
/// Transform the decoded summary value.
pub fn[A, B] Reducer::map(
  self : Reducer[A],
  f : (A) -> B raise DecodeError,
) -> Reducer[B] {
  Reducer(self.selection().map(f))
}
