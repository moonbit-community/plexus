import { execFileSync } from "node:child_process";
import {
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";

const root = fileURLToPath(new URL("../", import.meta.url));
const cli = join(root, "plexus-cli");
const fixtures = join(root, "e2etests");
const configName = "plexus.json";
const journalPath = join("meta", "_journal.json");
const usage = "Usage: node scripts/e2etests.mjs [--target native|wasm] (default: native)";

function moon(cwd, ...args) {
  execFileSync("moon", args, { cwd, stdio: "inherit" });
}

function regenerate(cwd, target) {
  const runCli = (...args) => moon(cwd, "run", "--target", target, cli, "--", ...args);
  const config = JSON.parse(readFileSync(join(cwd, configName), "utf8"));
  const out = resolve(cwd, config.out ?? "migrations");
  const journal = join(out, journalPath);
  const entries = existsSync(journal) ? JSON.parse(readFileSync(journal, "utf8")).entries : [];
  if (entries.length > 1) {
    throw new Error(`${journal} requires the schema for each migration to regenerate its history`);
  }

  const initial = entries[0];
  const tag = initial?.tag ?? "0000_initial";
  const stage = mkdtempSync(join(tmpdir(), "plexus-e2etests-"));
  try {
    // Generate against an empty history so CLI changes can refresh an existing fixture.
    runCli("generate", "--name", tag.slice("0000_".length), "--out", stage);
    runCli("codegen");
    moon(cwd, "fmt", ".");

    const stagedJournal = join(stage, journalPath);
    if (existsSync(stagedJournal)) {
      const sql = `${tag}.sql`;
      const snapshot = join("meta", "0000_snapshot.json");
      const generated = readFileSync(stagedJournal, "utf8");
      // The CLI records wall-clock time. Keep the fixture stable across runs and targets.
      const normalized = generated.replace(/("when":\s*)-?\d+/, (_, key) => `${key}${initial?.when ?? 0}`);
      mkdirSync(join(out, "meta"), { recursive: true });
      copyFileSync(join(stage, sql), join(out, sql));
      copyFileSync(join(stage, snapshot), join(out, snapshot));
      writeFileSync(journal, normalized);
    }
  } finally {
    rmSync(stage, { recursive: true, force: true });
  }
}

function main() {
  const { values } = parseArgs({
    options: {
      target: { type: "string", default: "native" },
      help: { type: "boolean", short: "h" },
    },
  });
  if (values.help) {
    console.log(usage);
    return;
  }
  const { target } = values;
  if (target !== "native" && target !== "wasm") {
    throw new Error(`Unsupported target ${target}\n${usage}`);
  }

  for (const entry of readdirSync(fixtures, { withFileTypes: true })) {
    const cwd = join(fixtures, entry.name);
    if (entry.isDirectory() && existsSync(join(cwd, configName))) {
      console.log(`Regenerating ${entry.name} with ${target}`);
      regenerate(cwd, target);
    }
  }
}

try {
  main();
} catch (error) {
  console.error(error.message);
  process.exitCode = 1;
}
