// Wire values and conversion traits between MoonBit types and SQL.
//
// `SqlEncode` and `SqlDecode` handle serialization; `SqlOrd` and `SqlNum`
// are empty marker traits restricting comparison and arithmetic operators to
// types SQL supports.

///|
/// A value sent to or received from the database.
#derive(Debug, Eq)
pub(all) enum SqlValue {
  VNull
  VInt(Int64)
  VDouble(Double)
  VText(String)
  VBool(Bool)
  VBytes(Bytes)
}

///|
/// SQL dialect, controlling parameter placeholder syntax.
#derive(Debug, Eq)
pub(all) enum Dialect {
  Sqlite
  Postgres
}

///|
/// Error raised when a database value cannot be decoded into the expected type.
#derive(Debug)
pub(all) suberror DecodeError {
  MissingColumn(String)
  TypeMismatch(column~ : String, expected~ : String)
  Malformed(String)
}

///|
/// Encodes a MoonBit value as a `SqlValue`.
pub(open) trait SqlEncode {
  fn to_sql_value(Self) -> SqlValue
}

///|
/// Decodes a `SqlValue` into a MoonBit value.
///
/// The second argument is the column name, used in `DecodeError` messages.
pub(open) trait SqlDecode {
  fn decode(SqlValue, String) -> Self raise DecodeError
}

///|
/// Marker trait for types that support SQL ordering (`gt`, `gte`, `lt`, `lte`,
/// `asc`, `desc`).
pub(open) trait SqlOrd {}

///|
/// Marker trait for numeric types that support SQL arithmetic (`sum`, `avg`).
///
/// Narrower than `SqlOrd` so non-numeric orderable types like `String` cannot
/// be summed or averaged.
pub(open) trait SqlNum {}

///|
pub impl SqlEncode for Int32 with fn to_sql_value(self) {
  VInt(self.to_int64())
}

///|
pub impl SqlEncode for Int64 with fn to_sql_value(self) {
  VInt(self)
}

///|
pub impl SqlEncode for String with fn to_sql_value(self) {
  VText(self)
}

///|
pub impl SqlEncode for Bool with fn to_sql_value(self) {
  VBool(self)
}

///|
pub impl SqlEncode for Double with fn to_sql_value(self) {
  VDouble(self)
}

///|
/// Encode `None` as SQL `NULL` and `Some(x)` using `T`'s encoder.
pub impl[T : SqlEncode] SqlEncode for T? with fn to_sql_value(self) {
  match self {
    None => VNull
    Some(x) => SqlEncode::to_sql_value(x)
  }
}

///|
pub impl SqlDecode for Int32 with fn decode(v, k) {
  match v {
    VInt(n) => n.to_int()
    _ => raise TypeMismatch(column=k, expected="Int")
  }
}

///|
pub impl SqlDecode for String with fn decode(v, k) {
  match v {
    VText(s) => s
    _ => raise TypeMismatch(column=k, expected="String")
  }
}

///|
/// Accept both `VDouble` and `VInt` so integer columns can be decoded as
/// `Double` regardless of the numeric variant returned by the driver.
pub impl SqlDecode for Double with fn decode(v, k) {
  match v {
    VDouble(d) => d
    VInt(n) => n.to_double()
    _ => raise TypeMismatch(column=k, expected="Double")
  }
}

///|
pub impl SqlDecode for Bool with fn decode(v, k) {
  match v {
    VBool(b) => b
    VInt(n) => n != 0L
    _ => raise TypeMismatch(column=k, expected="Bool")
  }
}

///|
/// Decode SQL `NULL` as `None` and any other value using `T`'s decoder.
pub impl[T : SqlDecode] SqlDecode for T? with fn decode(v, k) {
  match v {
    VNull => None
    other => Some(SqlDecode::decode(other, k))
  }
}

///|
pub impl SqlOrd for Int32

///|
pub impl SqlOrd for Int64

///|
pub impl SqlOrd for String

///|
pub impl SqlOrd for Double

///|
/// Nullable columns remain orderable and comparable (for example,
/// `ORDER BY submitted_at DESC`).
pub impl[T : SqlOrd] SqlOrd for T?

///|
pub impl SqlNum for Int32

///|
pub impl SqlNum for Int64

///|
pub impl SqlNum for Double
