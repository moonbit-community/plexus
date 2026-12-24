///|
/// A `#plexus.*` attribute parsed from source text.
///
/// `moonbitlang/parser` leaves `parsed` as `None` for user-defined namespaces
/// and strips the namespace in `Attribute::name()`, so we parse `raw` directly
/// to distinguish `#plexus.*` from other namespaces.
#derive(Debug, Eq)
pub struct Attr {
  name : String
  args : Map[String, String]
}

///|
#derive(Debug)
pub(all) suberror AttrError {
  /// Attribute syntax could not be parsed.
  Malformed(raw~ : String, reason~ : String)
}

///|
/// Parse a raw attribute string such as `#plexus.entity(table="users", alias="u")`.
///
/// Returns `None` for attributes outside the `#plexus` namespace.
pub fn parse_attr(raw : String) -> Attr? raise AttrError {
  let text = raw.trim()
  guard text.has_prefix("#" + NAMESPACE + ".") else { None }
  let body = text[NAMESPACE.length() + 2:]
  match body.find("(") {
    None => Some({ name: body.trim().to_owned(), args: Map([]), })
    Some(open) => {
      guard body.has_suffix(")") else {
        raise Malformed(raw~, reason="unterminated argument list")
      }
      Some({
        name: body[:open].trim().to_owned(),
        args: parse_args(body[open + 1:body.length() - 1], raw),
      })
    }
  }
}

///|
/// Attribute namespace handled by this generator.
const NAMESPACE = "plexus"

///|
/// Parse comma-separated `k="v"` attribute arguments into a map.
///
/// Scans character by character so commas inside quoted values (such as SQL
/// expressions like `default="coalesce(a, b)"`) are preserved.
fn parse_args(
  inner : StringView,
  raw : String,
) -> Map[String, String] raise AttrError {
  let args = Map([])
  let cs = []
  for c in inner {
    cs.push(c)
  }
  let n = cs.length()
  let mut i = 0
  fn skip_spaces() {
    while i < n && cs[i].is_whitespace() {
      i = i + 1
    }
  }

  while i < n {
    skip_spaces()
    if i >= n {
      break
    }
    let key_start = i
    while i < n && cs[i] != '=' && !cs[i].is_whitespace() {
      i = i + 1
    }
    let key = take(cs, key_start, i)
    if key.is_empty() {
      raise Malformed(raw~, reason="expected an argument name")
    }
    skip_spaces()
    guard i < n && cs[i] == '=' else {
      raise Malformed(raw~, reason="expected `=` after `\{key}`")
    }
    i = i + 1
    skip_spaces()
    guard i < n && cs[i] == '"' else {
      raise Malformed(raw~, reason="value of `\{key}` must be a quoted string")
    }
    i = i + 1
    let value = StringBuilder()
    let mut closed = false
    while i < n {
      let c = cs[i]
      if c == '"' {
        closed = true
        i = i + 1
        break
      }
      // Unescape backslash-escaped characters so `default="\"n/a\""` becomes
      // `"n/a"`.
      if c == '\\' && i + 1 < n {
        value.write_char(cs[i + 1])
        i = i + 2
      } else {
        value.write_char(c)
        i = i + 1
      }
    }
    guard closed else {
      raise Malformed(raw~, reason="unterminated value for `\{key}`")
    }
    args[key] = value.to_string()
    skip_spaces()
    if i < n {
      guard cs[i] == ',' else {
        raise Malformed(raw~, reason="expected `,` after `\{key}`")
      }
      i = i + 1
    }
  }
  args
}

///|
/// Slice `cs[start..<end]` into a `String`.
fn take(cs : Array[Char], start : Int32, end : Int32) -> String {
  let buf = StringBuilder()
  for i in start..<end {
    buf.write_char(cs[i])
  }
  buf.to_string()
}

///|
/// Look up an optional string argument.
pub fn Attr::arg(self : Attr, key : String) -> String? {
  self.args.get(key)
}
