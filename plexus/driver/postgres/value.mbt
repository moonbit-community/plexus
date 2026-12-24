// Conversions between plexus `SqlValue` and PostgreSQL wire types.
//
// Outgoing parameters are typed by the server based on query context: the
// client asks whether our `SqlValue` fits the inferred PostgreSQL type and
// encodes it accordingly. Incoming result cells carry a column type in the
// row description, which determines the `SqlValue` variant we produce.

///|
/// PostgreSQL type OIDs for types supported by `SqlValue`.
///
/// Defined locally because the client keeps its OID constants private; these
/// values are fixed in PostgreSQL's `pg_type` catalog.
const BOOL_OID : UInt32 = 16

///|
const BYTEA_OID : UInt32 = 17

///|
const NAME_OID : UInt32 = 19

///|
const INT8_OID : UInt32 = 20

///|
const INT2_OID : UInt32 = 21

///|
const INT4_OID : UInt32 = 23

///|
const TEXT_OID : UInt32 = 25

///|
const JSON_OID : UInt32 = 114

///|
const FLOAT4_OID : UInt32 = 700

///|
const FLOAT8_OID : UInt32 = 701

///|
const VARCHAR_OID : UInt32 = 1043

///|
const JSONB_OID : UInt32 = 3802

///|
/// Bound query parameter wrapping `@plexus.SqlValue`.
///
/// The postgres client's scalar `ToSql` impls tie `Int` to `int2`/`int4` and
/// `Int64` to `int8`, whereas plexus represents all integers as `VInt(Int64)`.
/// `Param` inspects the server-inferred type OID and dispatches to the
/// matching encoder.
#derive(Eq, Debug)
pub(all) struct Param(@plexus.SqlValue)

///|
/// Wrap plexus's parameter list for the client.
pub fn params(values : Array[@plexus.SqlValue]) -> Array[&@client.ToSql] {
  values.map(v => Param(v) as &@client.ToSql)
}

///|
/// Accept `VNull` for any type; otherwise delegate to the scalar `ToSql` impls
/// or match integer OIDs.
pub impl @client.ToSql for Param with fn accepts(self, type_) {
  match self.0 {
    VNull => true
    VInt(_) =>
      match type_.oid {
        INT2_OID | INT4_OID | INT8_OID => true
        _ => false
      }
    VDouble(d) => @client.ToSql::accepts(d, type_)
    VText(s) => @client.ToSql::accepts(s, type_)
    VBool(b) => @client.ToSql::accepts(b, type_)
    VBytes(b) => @client.ToSql::accepts(b, type_)
  }
}

///|
pub impl @client.ToSql for Param with fn moonbit_type_name(self) {
  match self.0 {
    VNull => "SqlValue::VNull"
    VInt(_) => "SqlValue::VInt"
    VDouble(_) => "SqlValue::VDouble"
    VText(_) => "SqlValue::VText"
    VBool(_) => "SqlValue::VBool"
    VBytes(_) => "SqlValue::VBytes"
  }
}

///|
pub impl @client.ToSql for Param with fn to_sql(self, type_, buf) {
  match self.0 {
    VNull => @proto.IsNull::Yes
    // Encode `int8` directly as `Int64`, and narrower integer types
    // (`int2`/`int4`) via `Int`.
    VInt(n) =>
      if type_.oid == INT8_OID {
        @client.ToSql::to_sql(n, type_, buf)
      } else {
        @client.ToSql::to_sql(n.to_int(), type_, buf)
      }
    VDouble(d) => @client.ToSql::to_sql(d, type_, buf)
    VText(s) => @client.ToSql::to_sql(s, type_, buf)
    VBool(b) => @client.ToSql::to_sql(b, type_, buf)
    VBytes(b) => @client.ToSql::to_sql(b, type_, buf)
  }
}

///|
/// Decode one result cell into the `SqlValue` matching its PostgreSQL column
/// type.
///
/// Raises `QueryFailed` for unsupported PostgreSQL types so callers can cast
/// them explicitly (for example `col::text`).
fn cell(
  row : @client.Row,
  index : Int32,
  sql : String,
) -> @plexus.SqlValue raise @plexus.DbError {
  if row.get_raw(index) is None {
    return VNull
  }
  let type_ = row.columns()[index].type_
  try {
    match type_.oid {
      BOOL_OID => {
        let b : Bool = row.get(index)
        VBool(b)
      }
      INT2_OID | INT4_OID => {
        let n : Int32 = row.get(index)
        VInt(n.to_int64())
      }
      INT8_OID => {
        let n : Int64 = row.get(index)
        VInt(n)
      }
      FLOAT4_OID | FLOAT8_OID => {
        let d : Double = row.get(index)
        VDouble(d)
      }
      BYTEA_OID => {
        let b : Bytes = row.get(index)
        VBytes(b)
      }
      JSON_OID | JSONB_OID => {
        let j : Json = row.get(index)
        VText(j.stringify())
      }
      _ =>
        if is_text(type_) {
          let s : String = row.get(index)
          VText(s)
        } else {
          raise @plexus.QueryFailed(
            sql~,
            message="column \{index} has PostgreSQL type \"\{type_.name}\", which plexus has no SqlValue for; cast it in the query, for example `\{row.columns()[index].name}::text`",
          )
        }
    }
  } catch {
    e => raise as_db_error(sql, e)
  }
}

///|
/// Return true for PostgreSQL types the client decodes as `String` (matched by
/// OID or type name).
fn is_text(type_ : @client.Type) -> Bool {
  match type_.oid {
    NAME_OID | TEXT_OID | VARCHAR_OID => true
    _ =>
      match type_.name {
        "bpchar" | "citext" | "lquery" | "ltree" | "ltxtquery" | "unknown" =>
          true
        _ => false
      }
  }
}

///|
/// Map a postgres client error into `@plexus.DbError`, separating connection
/// failures (`ConnectionFailed`) from statement failures (`QueryFailed`).
fn as_db_error(sql : String, e : Error) -> @plexus.DbError {
  match e {
    @client.Closed(m) | @client.Authentication(m) | @client.Ssl(m) =>
      @plexus.ConnectionFailed(m)
    @client.Database(d) =>
      @plexus.QueryFailed(
        sql~,
        message=match d.code {
          Some(code) => "\{code}: \{d.message}"
          None => d.message
        },
      )
    @client.WrongType(w) =>
      @plexus.QueryFailed(
        sql~,
        message="cannot read PostgreSQL \"\{w.postgres_type.name}\" as \{w.moonbit_type}",
      )
    @client.Protocol(m)
    | @client.Encode(m)
    | @client.Decode(m)
    | @client.ColumnNotFound(m)
    | @client.RowCount(m)
    | @client.UnexpectedMessage(m) => @plexus.QueryFailed(sql~, message=m)
    other =>
      @plexus.QueryFailed(sql~, message="unexpected client failure: \{other}")
  }
}
