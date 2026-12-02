///|
/// The entity is the only hand-written schema definition; `entities.g.mbt` is
/// produced from it by `plexus-cli codegen`.
///
/// `pub(all)` matters: callers outside this package build `User` values to
/// hand to `insert`, and a plain `pub` struct is read-only to them.
#plexus.table(name="users", alias="u")
#derive(Debug, Eq)
pub(all) struct User {
  #plexus.id
  id : Int32
  name : String
  age : Int32
  deleted_at : String?
}
