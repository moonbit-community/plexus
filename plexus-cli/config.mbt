///|
#derive(Debug)
priv suberror MigrationError {
  /// `plexus.json` could not be read.
  BadConfig(reason~ : String)
  /// `meta/_journal.json` could not be read.
  BadJournal(reason~ : String)
  /// The migrations directory and the config disagree about the dialect.
  DialectMismatch(journal~ : String, config~ : String)
}

///|
/// Project configuration for schema locations, output directory, and SQL
/// dialect.
priv struct Config {
  dialect : @plexus.Dialect
  /// Files or directories to scan for `#plexus.table` declarations.
  schema : Array[String]
  /// Directory holding the migrations and their snapshots.
  out : String
}

///|
/// Default config filename when `--config` is not specified.
const CONFIG_FILE = "plexus.json"

///|
/// Return the default configuration used when no config file is present.
fn Config::new() -> Config {
  { dialect: Sqlite, schema: ["src"], out: "migrations", }
}

///|
/// Parse a `plexus.json` config string.
///
/// All fields are optional and fall back to defaults.
fn Config::from_json_string(text : String) -> Config raise MigrationError {
  let json = @json.parse(text) catch {
    e => raise BadConfig(reason="not valid JSON: \{e}")
  }
  guard json is Object(obj) else {
    raise BadConfig(reason="expected a JSON object")
  }
  let base = Config::new()
  let dialect = match obj.get("dialect") {
    None => base.dialect
    Some(String(s)) =>
      @ddl.dialect_of_name(s) catch {
        e => raise BadConfig(reason=Show::to_string(e))
      }
    Some(_) => raise BadConfig(reason="`dialect` must be a string")
  }
  let schema = match obj.get("schema") {
    None => base.schema
    Some(String(s)) => [s]
    Some(Array(items)) => {
      let paths = []
      for item in items {
        guard item is String(s) else {
          raise BadConfig(reason="`schema` entries must be strings")
        }
        paths.push(s)
      }
      paths
    }
    Some(_) => raise BadConfig(reason="`schema` must be a string or an array")
  }
  let out = match obj.get("out") {
    None => base.out
    Some(String(s)) => s
    Some(_) => raise BadConfig(reason="`out` must be a string")
  }
  { dialect, schema, out, }
}

///|
/// Serialize a config to JSON for `plexus-cli init`.
fn Config::to_json_string(self : Config) -> String {
  let schema = self.schema.map(s => "\n    \{quote(s)}").join(",")
  let list = if self.schema.is_empty() { "[]" } else { "[\{schema}\n  ]" }
  "{\n" +
  "  \"dialect\": \{quote(@ddl.dialect_name(self.dialect))},\n" +
  "  \"schema\": \{list},\n" +
  "  \"out\": \{quote(self.out)}\n" +
  "}\n"
}

///|
/// Escape a string as a JSON string literal.
fn quote(s : String) -> String {
  let buf = StringBuilder()
  buf.write_string("\"")
  for c in s {
    match c {
      '"' => buf.write_string("\\\"")
      '\\' => buf.write_string("\\\\")
      _ => buf.write_char(c)
    }
  }
  buf.write_string("\"")
  buf.to_string()
}

///|
impl Show for MigrationError with fn output(self, logger) {
  logger.write_string(
    match self {
      BadConfig(reason~) => "\{CONFIG_FILE}: \{reason}"
      BadJournal(reason~) => "migration journal: \{reason}"
      DialectMismatch(journal~, config~) =>
        "the migrations directory was written for `\{journal}` but the config says `\{config}`"
    },
  )
}
