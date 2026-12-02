///|
let cli : @argparse.Command = Command(
  "plexus-cli",
  about="DDL and migrations for plexus entities",
  arg_required_else_help=true,
  subcommand_required=true,
  options=[
    OptionArg(
      "config",
      about="Path to the config file (default: plexus.json)",
      action=Append,
      allow_hyphen_values=true,
      global=true,
    ),
    OptionArg(
      "schema",
      about="File or directory to scan (repeatable, overrides the config)",
      action=Append,
      allow_hyphen_values=true,
      global=true,
    ),
    OptionArg(
      "out",
      about="Migrations directory (overrides the config)",
      action=Append,
      allow_hyphen_values=true,
      global=true,
    ),
    OptionArg(
      "dialect",
      about="sqlite or postgres (overrides the config)",
      action=Append,
      global=true,
    ),
  ],
  subcommands=[
    Command("generate", about="Diff the schema and write a migration", options=[
      OptionArg(
        "name",
        about="Name the migration with this slug",
        action=Append,
        allow_hyphen_values=true,
      ),
    ]),
    Command("status", about="Show the pending schema changes"),
    Command("ddl", about="Print CREATE statements for the whole schema"),
    Command(
      "codegen",
      about="Regenerate the .g.mbt companions or generate code for one file",
      positionals=[
        PositionArg("file", about="Entity source file", requires=["output"]),
      ],
      options=[
        OptionArg(
          "output",
          short='o',
          about="Destination for the generated code",
          action=Append,
          allow_hyphen_values=true,
          requires=["file"],
        ),
      ],
    ),
    Command(
      "init",
      about="Write plexus.json and create the migrations directory",
    ),
  ],
)

///|
priv suberror CliError {
  /// A file the command needs is not there.
  NotFound(path~ : String)
}

///|
impl Show for CliError with fn output(self, logger) {
  let NotFound(path~) = self
  logger.write_string("\{path}: no such file")
}

///|
async fn main {
  try {
    guard cli.parse().subcommand is Some((command, args)) else {
      abort("expected a subcommand")
    }
    let values = args.values
    let config = load_config(values)
    match command {
      "generate" => generate(config, name=last_value(values, "name"))
      "status" => status(config)
      "ddl" => print_ddl(config)
      "codegen" =>
        codegen(
          config,
          last_value(values, "file"),
          last_value(values, "output"),
        )
      "init" => scaffold(config)
      _ => abort("unexpected subcommand: \{command}")
    }
  } catch {
    e => {
      println("plexus-cli: \{e}")
      @env.exit(1)
    }
  }
}

///|
/// A single-value option takes its last occurrence.
fn last_value(values : Map[String, Array[String]], name : String) -> String? {
  values.get(name).bind(Array::last)
}

///|
/// Read the config file, then let the flags override it.
///
/// A missing `plexus.json` is not an error unless it was asked for by name: a
/// single-package project can run the tool with flags alone.
async fn load_config(values : Map[String, Array[String]]) -> Config raise Error {
  let config_path = last_value(values, "config")
  let path = config_path.unwrap_or(CONFIG_FILE)
  let base = if @fs.exists(path) {
    Config::from_json_string(@fs.read_text(path))
  } else if config_path is Some(_) {
    raise NotFound(path~)
  } else {
    Config::new()
  }
  {
    dialect: match last_value(values, "dialect") {
      Some(d) => @ddl.dialect_of_name(d)
      None => base.dialect
    },
    schema: values.get_or_default("schema", base.schema),
    out: last_value(values, "out").unwrap_or(base.out),
  }
}

///|
/// Write the next migration, its snapshot, and the journal entry that ties
/// them together.
async fn generate(config : Config, name~ : String?) -> Unit raise Error {
  let journal = read_journal(config)
  let previous = read_previous_snapshot(config, journal)
  let next = snapshot_of_sources(read_schema(config), dialect=config.dialect)
  let plan = plan(
    journal~,
    previous~,
    next~,
    now=@env.now().reinterpret_as_int64(),
    name?,
  )
  match plan.migration {
    None => println("plexus-cli: no schema changes")
    Some(migration) => {
      ensure_dir(config.out)
      ensure_dir(config.meta_dir())
      // The journal is written last: if anything above fails, the directory
      // still describes a consistent history rather than claiming a migration
      // whose file never landed.
      write_text(config.migration_path(migration.tag), migration.sql)
      write_text(config.snapshot_path(migration.idx), migration.snapshot)
      write_text(config.journal_path(), plan.journal.to_json_string())
      println(describe(plan.changes))
      println("plexus-cli: wrote \{config.migration_path(migration.tag)}")
    }
  }
}

///|
/// The same diff as `generate`, without writing anything.
async fn status(config : Config) -> Unit raise Error {
  let journal = read_journal(config)
  let previous = read_previous_snapshot(config, journal)
  let next = snapshot_of_sources(read_schema(config), dialect=config.dialect)
  let changes = @ddl.diff(previous, next)
  println(describe(changes))
  if !changes.is_empty() {
    println("run `plexus-cli generate` to write the migration")
  }
}

///|
/// The whole schema as `CREATE TABLE` statements, for a fresh database.
async fn print_ddl(config : Config) -> Unit raise Error {
  let next = snapshot_of_sources(read_schema(config), dialect=config.dialect)
  println(
    @ddl.migration_sql(
      @ddl.statements(@ddl.Snapshot::empty(config.dialect), next),
    ).trim_end(chars="\n"),
  )
}

///|
/// Regenerate the `.g.mbt` companion of every schema file.
///
/// With an explicit input the output must be named too: writing next to a file
/// the user pointed at by hand is the kind of surprise a generator should not
/// spring.
async fn codegen(
  config : Config,
  input : String?,
  output : String?,
) -> Unit raise Error {
  match (input, output) {
    (None, None) => {
      let mut count = 0
      for source in read_schema(config) {
        let (path, text) = source
        // A file with no entities gets no companion: an empty generated file
        // beside every source is noise, and deleting one by hand should not
        // make it come back.
        let specs = @gen.entities_of(text, name=path)
        if specs.is_empty() {
          continue
        }
        write_text(companion_path(path), @gen.emit_file(specs))
        count = count + 1
      }
      println("plexus-cli: generated \{count} file(s)")
    }
    (Some(input), Some(output)) => {
      let source = @fs.read_text(input)
      write_text(output, @gen.generate(source, name=input))
    }
    _ => abort("codegen input and output must be supplied together")
  }
}

///|
/// Write a config file and an empty migrations directory.
async fn scaffold(config : Config) -> Unit raise Error {
  if !@fs.exists(CONFIG_FILE) {
    write_text(CONFIG_FILE, config.to_json_string())
    println("plexus-cli: wrote \{CONFIG_FILE}")
  }
  ensure_dir(config.out)
  ensure_dir(config.meta_dir())
  if !@fs.exists(config.journal_path()) {
    write_text(
      config.journal_path(),
      Journal::new(config.dialect).to_json_string(),
    )
    println("plexus-cli: wrote \{config.journal_path()}")
  }
}

///|
/// `.../accounts.mbt` -> `.../accounts.g.mbt`
fn companion_path(path : String) -> String {
  if path.has_suffix(".mbt") {
    path[:path.length() - 4].to_owned() + ".g.mbt"
  } else {
    path + ".g.mbt"
  }
}

///|
/// Read the journal, defaulting to an empty history.
async fn read_journal(config : Config) -> Journal raise Error {
  let path = config.journal_path()
  guard @fs.exists(path) else { return Journal::new(config.dialect) }
  let journal = Journal::from_json_string(@fs.read_text(path))
  // Compared by name rather than by value: the names are what the mismatch has
  // to report anyway, and it saves this package an import it has no other use
  // for.
  let written_for = @ddl.dialect_name(journal.dialect)
  let asked_for = @ddl.dialect_name(config.dialect)
  guard written_for == asked_for else {
    raise DialectMismatch(journal=written_for, config=asked_for)
  }
  journal
}

///|
/// The snapshot the last migration left behind.
async fn read_previous_snapshot(
  config : Config,
  journal : Journal,
) -> @ddl.Snapshot raise Error {
  match journal.last() {
    None => @ddl.Snapshot::empty(config.dialect)
    Some(entry) => {
      let path = config.snapshot_path(entry.idx)
      guard @fs.exists(path) else {
        raise @ddl.BadSnapshot(
          reason="\{path} is missing, but the journal lists `\{entry.tag}`",
        )
      }
      @ddl.Snapshot::from_json_string(@fs.read_text(path))
    }
  }
}

///|
/// Every entity source the config points at, as `(path, contents)`.
async fn read_schema(config : Config) -> Array[(String, String)] raise Error {
  let sources = []
  for path in config.schema {
    guard @fs.exists(path) else { raise NotFound(path~) }
    if @fs.kind(path) is Directory {
      collect_dir(path, sources)
    } else {
      sources.push((path, @fs.read_text(path)))
    }
  }
  sources.sort_by_key(s => s.0)
  sources
}

///|
/// Walk a directory for entity sources.
///
/// Generated files and test files are skipped: regenerating from a `.g.mbt`
/// would double every table, and a test file has no business defining schema.
async fn collect_dir(
  dir : String,
  into : Array[(String, String)],
) -> Unit raise Error {
  for entry in @fs.readdir(dir) {
    let path = dir + "/" + entry
    if @fs.kind(path) is Directory {
      collect_dir(path, into)
    } else if is_entity_source(entry) {
      into.push((path, @fs.read_text(path)))
    }
  }
}

///|
fn is_entity_source(name : String) -> Bool {
  name.has_suffix(".mbt") &&
  !name.has_suffix(".g.mbt") &&
  !name.has_suffix("_test.mbt") &&
  !name.has_suffix("_wbtest.mbt")
}

///|
async fn write_text(path : String, content : String) -> Unit {
  @fs.write_text(path, content, permission=0o666)
}

///|
async fn ensure_dir(path : String) -> Unit {
  @fs.mkdir(path, permission=0o777, recursive=true, allow_existing=true)
}
