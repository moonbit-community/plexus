///|
/// Pairs a list of projected SQL expressions with a positional decoder that
/// turns result rows into `Out`.
///
/// Bundling both halves keeps the projection and positional `read` function in
/// sync when a code generator emits them from the same field list.
pub struct Selection[Out] {
  exprs : Array[RawExpr]
  read : (Row) -> Out raise DecodeError
}

///|
/// Build a selection from raw expressions and a positional decoder.
///
/// Primarily used by generated code, which emits `exprs` and `read` together
/// so their column order matches.
pub fn[Out] Selection::new(
  exprs : Array[RawExpr],
  read : (Row) -> Out raise DecodeError,
) -> Selection[Out] {
  { exprs, read, }
}

///|
/// Read one column, decoded as `T`.
pub fn[T : SqlDecode] sel(c : Column[T]) -> Selection[T] {
  let key = c.name
  Selection::new([c.raw()], row => SqlDecode::decode(row[0], key))
}

///|
/// Read two columns as a pair.
pub fn[A : SqlDecode, B : SqlDecode] sel2(
  x : Column[A],
  y : Column[B],
) -> Selection[(A, B)] {
  sel(x).zip(sel(y))
}

///|
/// Read three columns as a triple.
pub fn[A : SqlDecode, B : SqlDecode, C : SqlDecode] sel3(
  x : Column[A],
  y : Column[B],
  z : Column[C],
) -> Selection[(A, B, C)] {
  sel(x)
  .zip(sel(y))
  .zip(sel(z))
  .map(t => {
    let ((a, b), c) = t
    (a, b, c)
  })
}

///|
/// Concatenate two projections, self's columns first.
pub fn[A, B] Selection::zip(
  self : Selection[A],
  other : Selection[B],
) -> Selection[(A, B)] {
  let n = self.exprs.length()
  let exprs = self.exprs.copy()
  exprs.push_iter(other.exprs.iter())
  Selection::new(exprs, row => ((self.read)(row[0:n]), (other.read)(row[n:])))
}

///|
/// Reshape what a projection decodes to, without touching which columns it
/// reads.
pub fn[A, B] Selection::map(
  self : Selection[A],
  f : (A) -> B raise DecodeError,
) -> Selection[B] {
  Selection::new(self.exprs, row => f((self.read)(row)))
}

///|
/// Collapse a pair into a value of your own.
pub fn[A, B, R] Selection::into2(
  self : Selection[(A, B)],
  f : (A, B) -> R,
) -> Selection[R] {
  self.map(t => f(t.0, t.1))
}

///|
/// Collapse a triple into a value of your own.
pub fn[A, B, C, R] Selection::into3(
  self : Selection[(A, B, C)],
  f : (A, B, C) -> R,
) -> Selection[R] {
  self.map(t => f(t.0, t.1, t.2))
}

///|
/// Decode an all-NULL row as `None` (used for unmatched rows in a LEFT JOIN).
///
/// Safe whenever the projection includes at least one non-nullable column
/// (such as a primary key, which `Table::all` covers). For projections where
/// every column may legitimately be NULL, use `optional_on` instead.
pub fn[Out] Selection::optional(self : Selection[Out]) -> Selection[Out?] {
  Selection::new(self.exprs, row => {
    if row.iter().all(v => v is VNull) {
      None
    } else {
      Some((self.read)(row))
    }
  })
}

///|
/// Decode the projection as `None` when the column at zero-based index `key`
/// is NULL.
pub fn[Out] Selection::optional_on(
  self : Selection[Out],
  key~ : Int32,
) -> Selection[Out?] {
  Selection::new(self.exprs, row => {
    if row[key] is VNull {
      None
    } else {
      Some((self.read)(row))
    }
  })
}
