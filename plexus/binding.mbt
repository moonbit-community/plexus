///|
/// Write-side counterpart of `Selection`: lists the columns to write and
/// encodes a value into a row in that order.
///
/// Keeping `Binding` and `Selection` symmetric lets a code generator emit both
/// from the same field list so their column order always matches.
pub struct Binding[In] {
  columns : Array[String]
  write : (In) -> Array[SqlValue]
}

///|
/// Build a binding from column names and an encoder.
///
/// `write` must return one value per entry of `columns`, in the same order.
pub fn[In] Binding::new(
  columns : Array[String],
  write : (In) -> Array[SqlValue],
) -> Binding[In] {
  { columns, write, }
}

///|
/// Drop the named columns from a binding, preserving declaration order.
///
/// Commonly used to omit an auto-increment primary key such as `id` on INSERT
/// so the database assigns it.
pub fn[In] Binding::without(
  self : Binding[In],
  names : Array[String],
) -> Binding[In] {
  let keep = []
  for i, c in self.columns {
    if !names.contains(c) {
      keep.push(i)
    }
  }
  {
    columns: keep.map(i => self.columns[i]),
    write: v => {
      let all = (self.write)(v)
      keep.map(i => all[i])
    },
  }
}

///|
/// Adapt a binding to accept a different input type.
///
/// Contravariant counterpart of `Selection::map`: `Selection::map` converts
/// rows into domain values on read, and `Binding::contramap` converts domain
/// values back into rows on write. `f` is infallible because domain values are
/// already validated and can always be flattened to a row.
pub fn[A, B] Binding::contramap(self : Binding[A], f : (B) -> A) -> Binding[B] {
  { columns: self.columns, write: v => (self.write)(f(v)), }
}
