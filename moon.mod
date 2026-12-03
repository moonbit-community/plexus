// Learn more about moon.mod configuration:
// https://docs.moonbitlang.com/en/latest/toolchain/moon/module.html

name = "moonbit-community/plexus"

version = "0.0.1"

readme = "README.md"

repository = "https://github.com/moonbit-community/plexus"

license = "Apache-2.0"

keywords = [ ]

// The database drivers are tested on the native target.

preferred_target = "native"

description = "A thin, type-safe SQL toolkit for MoonBit"

source = "plexus"

import {
  "moonbitlang/parser@0.4.9",
  "moonbit-community/sqlite3@0.2.5",
  "moonbit-community/postgres@0.1.4",
}
