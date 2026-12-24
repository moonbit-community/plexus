///|
/// Foreign key specification from `#plexus.column(references="accounts.id", on_delete="cascade")`.
#derive(Debug, Eq)
pub struct RefSpec {
  /// Referenced database table name.
  table : String
  /// Referenced column name.
  column : String
  /// Referential action normalized to uppercase (e.g. `CASCADE`).
  on_delete : String?
  on_update : String?
}

///|
/// Single column of an entity in declaration order.
///
/// Declaration order determines both the SQL projection order and the
/// positional decoder indices.
#derive(Debug, Eq)
pub struct FieldSpec {
  /// MoonBit field name, e.g. `deleted_at`.
  name : String
  /// MoonBit type rendered back to source, e.g. `String?`.
  ty : String
  /// Database column name. Defaults to `name`.
  column : String
  is_primary : Bool
  /// `true` when the MoonBit field type is an `Option`.
  ///
  /// Derived from the type itself so schema nullability always matches the row
  /// decoder.
  nullable : Bool
  /// Explicit SQL type from `#plexus.column(sql_type="...")`.
  ///
  /// When `None`, the type is inferred from the MoonBit type (only supported
  /// for built-in `SqlEncode` types).
  sql_type : String?
  /// Raw SQL expression from `#plexus.column(default="...")`, emitted verbatim
  /// after `DEFAULT`.
  default_sql : String?
  unique : Bool
  autoincrement : Bool
  references : RefSpec?
}

///|
/// Secondary index declared on an entity with `#plexus.index(...)`.
#derive(Debug, Eq)
pub struct IndexSpec {
  name : String
  /// Database column names, in index order.
  columns : Array[String]
  unique : Bool
}

///|
/// Lowered representation of a `#plexus.table` struct for code and DDL
/// generation.
///
/// Describes the flat database row type; domain types map to and from it
/// separately.
#derive(Debug, Eq)
pub struct EntitySpec {
  /// MoonBit type name, e.g. `User`.
  type_name : String
  /// Table name in the database.
  table : String
  /// Table alias used when emitting SQL.
  tbl : String
  /// Name of the generated column-handle struct.
  cols_name : String
  fields : Array[FieldSpec]
  indexes : Array[IndexSpec]
}

///|
#derive(Debug)
pub(all) suberror EntityError {
  /// `#plexus.table` was placed on a type that is not a record struct.
  NotARecord(type_name~ : String)
  /// `#plexus.table` is missing a required `name` argument.
  MissingTable(type_name~ : String)
  /// More than one field is marked with `#plexus.id`.
  DuplicatePrimaryKey(type_name~ : String)
  /// An attribute argument has an unsupported value.
  InvalidArg(type_name~ : String, key~ : String, value~ : String)
  /// `#plexus.index` references a field that does not exist on the struct.
  UnknownIndexColumn(type_name~ : String, column~ : String)
  /// `#plexus.index` specifies no columns.
  EmptyIndex(type_name~ : String)
  /// An attribute argument name cannot be round-tripped by `moon fmt`.
  ReservedArg(type_name~ : String, key~ : String, use_instead~ : String)
}

///|
/// Collect all `#plexus.table` declarations in a parsed file.
///
/// Declarations without the attribute are ignored.
pub fn collect_entities(
  impls : @list.List[@syntax.Impl],
) -> Array[EntitySpec] raise Error {
  let specs = []
  for im in impls {
    if im is TopTypeDef(decl) {
      if entity_attr(decl.attrs) is Some(attr) {
        specs.push(lower_entity(decl, attr))
      }
    }
  }
  specs
}

///|
/// Find the `#plexus.table` attribute among a declaration's attributes.
fn entity_attr(
  attrs : @list.List[@attribute.Attribute],
) -> Attr? raise AttrError {
  for a in attrs {
    if parse_attr(a.raw) is Some(parsed) && parsed.name == "table" {
      return Some(parsed)
    }
  }
  None
}

///|
/// Lower one annotated struct into an `EntitySpec`.
fn lower_entity(decl : @syntax.TypeDecl, attr : Attr) -> EntitySpec raise Error {
  let type_name = decl.tycon
  guard decl.components is Record(fields~, ..) else {
    raise NotARecord(type_name~)
  }
  let table = match attr.arg("name") {
    Some(t) => t
    None => raise MissingTable(type_name~)
  }
  // Default table alias used in SQL (e.g. `FROM "users" AS u`), derived from
  // the table name so it stays stable across type renames.
  let tbl = attr.arg("alias").unwrap_or(default_alias(table))
  // Column-handle struct name defaults to `<TypeName>Cols` and can be
  // overridden with `cols="..."`.
  let cols_name = attr.arg("cols").unwrap_or(type_name + "Cols")
  let specs = []
  let mut seen_primary = false
  for f in fields {
    let name = f.name.label
    let mut column = name
    let mut is_primary = false
    let mut sql_type = None
    let mut default_sql = None
    let mut unique = false
    let mut autoincrement = false
    let mut references = None
    for a in f.attrs {
      if parse_attr(a.raw) is Some(parsed) {
        match parsed.name {
          "id" => {
            if seen_primary {
              raise DuplicatePrimaryKey(type_name~)
            }
            seen_primary = true
            is_primary = true
          }
          "column" => {
            if parsed.arg("name") is Some(n) {
              column = n
            }
            // Reject `type=` because `moon fmt` rewrites
            // `#plexus.column(type="...")` into `##plexus.column(...)`, which
            // fails to lex.
            if parsed.arg("type") is Some(_) {
              raise ReservedArg(type_name~, key="type", use_instead="sql_type")
            }
            sql_type = parsed.arg("sql_type")
            default_sql = parsed.arg("default")
            unique = attr_bool(parsed, "unique", type_name)
            autoincrement = attr_bool(parsed, "autoincrement", type_name)
            references = lower_ref(parsed, type_name)
          }
          // Ignore unknown attribute names for forward compatibility.
          _ => ()
        }
      }
    }
    specs.push({
      name,
      ty: render_type(f.ty),
      column,
      is_primary,
      nullable: f.ty is Option(_),
      sql_type,
      default_sql,
      unique,
      autoincrement,
      references,
    })
  }
  {
    type_name,
    table,
    tbl,
    cols_name,
    fields: specs,
    indexes: lower_indexes(decl.attrs, type_name, table, specs),
  }
}

///|
/// Parse a boolean attribute argument (`"true"` or `"false"`).
///
/// Rejects unrecognized values instead of silently defaulting to `false`.
fn attr_bool(
  attr : Attr,
  key : String,
  type_name : String,
) -> Bool raise EntityError {
  match attr.arg(key) {
    None => false
    Some(v) =>
      if v == "true" {
        true
      } else if v == "false" {
        false
      } else {
        raise InvalidArg(type_name~, key~, value=v)
      }
  }
}

///|
/// Parse `references="table.column"` and optional referential actions.
fn lower_ref(attr : Attr, type_name : String) -> RefSpec? raise EntityError {
  guard attr.arg("references") is Some(target) else { return None }
  guard target.split_once(".") is Some((table, column)) else {
    raise InvalidArg(type_name~, key="references", value=target)
  }
  guard !table.is_empty() && !column.is_empty() else {
    raise InvalidArg(type_name~, key="references", value=target)
  }
  Some({
    table: table.to_owned(),
    column: column.to_owned(),
    on_delete: ref_action(attr, "on_delete", type_name),
    on_update: ref_action(attr, "on_update", type_name),
  })
}

///|
/// Normalize a SQL referential action to uppercase and reject unknown values.
fn ref_action(
  attr : Attr,
  key : String,
  type_name : String,
) -> String? raise EntityError {
  guard attr.arg(key) is Some(raw) else { return None }
  let action = raw.trim().to_upper().to_owned()
  let known = ["CASCADE", "RESTRICT", "SET NULL", "SET DEFAULT", "NO ACTION"]
  if known.contains(action) {
    Some(action)
  } else {
    raise InvalidArg(type_name~, key~, value=raw)
  }
}

///|
/// Lower all `#plexus.index(...)` attributes on a struct.
///
/// Index columns reference MoonBit field names and resolve to their database
/// column names.
fn lower_indexes(
  attrs : @list.List[@attribute.Attribute],
  type_name : String,
  table : String,
  fields : Array[FieldSpec],
) -> Array[IndexSpec] raise Error {
  let indexes = []
  for a in attrs {
    guard parse_attr(a.raw) is Some(parsed) && parsed.name == "index" else {
      continue
    }
    let columns = []
    for part in parsed.arg("columns").unwrap_or("").split(",") {
      let field = part.trim().to_owned()
      if field.is_empty() {
        continue
      }
      match fields.search_by(f => f.name == field) {
        Some(i) => columns.push(fields[i].column)
        None => raise UnknownIndexColumn(type_name~, column=field)
      }
    }
    if columns.is_empty() {
      raise EmptyIndex(type_name~)
    }
    indexes.push({
      name: parsed.arg("name").unwrap_or(default_index_name(table, columns)),
      columns,
      unique: attr_bool(parsed, "unique", type_name),
    })
  }
  indexes
}

///|
/// Derive an index name from what it indexes: `idx_users_email`.
fn default_index_name(table : String, columns : Array[String]) -> String {
  "idx_" + table + "_" + columns.join("_")
}

///|
/// Derive a table alias from a table name: `users` -> `u`.
fn default_alias(table : String) -> String {
  if table.is_empty() {
    "t"
  } else {
    table[:1].to_owned()
  }
}

///|
/// Render a parsed MoonBit type back to source text for generated `Column[_]`
/// and field signatures.
pub fn render_type(t : @syntax.Type) -> String {
  match t {
    Name(constr_id~, tys~, ..) => {
      let base = match constr_id.id {
        Ident(name~) => name
        Dot(pkg~, id~) => "@\{pkg}.\{id}"
      }
      if tys.is_empty() {
        base
      } else {
        base + "[" + tys.map(render_type).to_array().join(", ") + "]"
      }
    }
    Option(ty~, ..) => render_type(ty) + "?"
    Tuple(tys~, ..) => "(" + tys.map(render_type).to_array().join(", ") + ")"
    // Unsupported types (arrows, objects, `_`) render as `_` so they trigger a
    // compile error in the generated file.
    _ => "_"
  }
}

///|
pub impl Show for EntityError with fn output(self, logger) {
  logger.write_string(
    match self {
      NotARecord(type_name~) =>
        "`\{type_name}`: #plexus.table only goes on a record struct"
      MissingTable(type_name~) =>
        "`\{type_name}`: #plexus.table needs `name=\"...\"`"
      DuplicatePrimaryKey(type_name~) =>
        "`\{type_name}`: more than one field is marked #plexus.id"
      InvalidArg(type_name~, key~, value~) =>
        "`\{type_name}`: `\{key}=\"\{value}\"` is not a value plexus accepts"
      UnknownIndexColumn(type_name~, column~) =>
        "`\{type_name}`: #plexus.index names `\{column}`, which is not a field"
      EmptyIndex(type_name~) => "`\{type_name}`: #plexus.index has no columns"
      ReservedArg(type_name~, key~, use_instead~) =>
        "`\{type_name}`: `\{key}=` cannot be used in an attribute, because `moon fmt` rewrites it into something that will not lex; write `\{use_instead}=` instead"
    },
  )
}
