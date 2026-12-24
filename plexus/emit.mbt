///|
/// Error raised by `to_sql` when a statement is malformed and cannot be
/// rendered as valid SQL.
#derive(Debug)
pub(all) suberror StatementError {
  /// An INSERT was built with no rows, which has no valid SQL form.
  EmptyInsert(table~ : String)
  /// A row supplied a different number of values than the binding has columns.
  ArityMismatch(table~ : String, expected~ : Int32, got~ : Int32)
  /// An UPDATE was built without any assignment.
  EmptyUpdate(table~ : String)
  /// Two tables in one query claim the same alias, so column references in the
  /// generated SQL would be ambiguous. Self-joins need distinct aliases, which
  /// plexus cannot yet assign (see `Table` docs).
  DuplicateAlias(tbl~ : String)
}

///|
/// Renders expressions to SQL text while collecting bound parameter values.
///
/// Rendering and parameter collection happen in a single pass so placeholders
/// and `params` always stay in the same order.
pub struct Emitter {
  dialect : Dialect
  params : Array[SqlValue]
}

///|
pub fn Emitter::new(dialect : Dialect) -> Emitter {
  { dialect, params: [], }
}

///|
/// Bind one value and return its SQL placeholder.
fn Emitter::param(self : Emitter, v : SqlValue) -> String {
  self.params.push(v)
  match self.dialect {
    Sqlite => "?"
    Postgres => "$\{self.params.length()}"
  }
}

///|
/// SQL operator precedence. Higher number means tighter binding.
fn prec(op : BinOp) -> Int32 {
  match op {
    BinOp::Or => 1
    BinOp::And => 2
    _ => ATOM // = <> < > <= >= IS IN LIKE
  }
}

///|
/// Precedence for all operators other than `AND` and `OR`.
const ATOM = 4

///|
/// Wrap `s` in parentheses if its precedence is lower than `parent`.
fn bracket(s : String, own~ : Int32, parent~ : Int32) -> String {
  if own < parent {
    "(" + s + ")"
  } else {
    s
  }
}

///|
/// Render an expression, adding parentheses only when required by precedence.
pub fn Emitter::expr(
  self : Emitter,
  e : RawExpr,
  parent~ : Int32 = 0,
) -> String {
  match e {
    Col(tbl~, name~) => "\{tbl}.\"\{name}\""
    Lit(v) => self.param(v)
    Bin(op, l, r) => {
      let own = prec(op)
      // Evaluate left before right so bound parameters match placeholder order.
      let l = self.expr(l, parent=own)
      let r = self.expr(r, parent=own)
      bracket("\{l} \{op} \{r}", own~, parent~)
    }
    Unary(op, x) =>
      bracket("\{self.expr(x, parent=ATOM)} \{op}", own=ATOM, parent~)
    InList(x, vs) => {
      let x = self.expr(x, parent=ATOM)
      "\{x} IN (\{vs.map(v => self.param(v)).join(", ")})"
    }
    Agg(f, None) => "\{f}(*)"
    Agg(f, Some(x)) => "\{f}(\{self.expr(x)})"
  }
}

///|
/// Render `WHERE a AND b`, or an empty string when `wheres` is empty.
///
/// Shared by SELECT, UPDATE, and DELETE. `indent` precedes `WHERE`, and each
/// subsequent `AND` condition is indented two spaces further.
fn Emitter::where_clause(
  self : Emitter,
  wheres : Array[RawExpr],
  indent~ : String,
) -> String {
  let count = wheres.length()
  guard count > 0 else { "" }
  let parent = if count == 1 { 0 } else { prec(BinOp::And) }
  let conditions = wheres.map(w => self.expr(w, parent~))
  "\n\{indent}WHERE " + conditions.join("\n\{indent}  AND ")
}
