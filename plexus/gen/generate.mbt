///|
#derive(Debug)
pub(all) suberror GenError {
  /// The input file is not valid MoonBit.
  ParseFailed(name~ : String, diagnostics~ : Int32)
}

///|
/// Parse a MoonBit source file and lower all `#plexus.table` definitions.
///
/// Shared by both code generation and DDL generation so they see the same
/// entity definitions.
pub fn entities_of(
  source : String,
  name~ : String = "<input>",
) -> Array[EntitySpec] raise Error {
  let (impls, reports) = @parser.parse_string(source, name~)
  if reports.length() > 0 {
    raise ParseFailed(name~, diagnostics=reports.length())
  }
  collect_entities(impls)
}

///|
/// Parse an entity source file and return its generated companion code.
///
/// Pure string-to-string transformation; file IO is handled by `plexus-cli`.
pub fn generate(
  source : String,
  name~ : String = "<input>",
) -> String raise Error {
  emit_file(entities_of(source, name~))
}
