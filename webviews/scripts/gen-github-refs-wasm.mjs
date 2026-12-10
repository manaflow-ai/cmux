#!/usr/bin/env node
// Builds the chat's GitHub reference store (cmux-tui crate cmux-github-refs) as the wasm
// githubRefsStore.ts compiles, inlined as base64 in src/githubRefs.wasm.ts (shiki's wasm is inlined
// the same way), so the page has it at once, with no fetch before the first reply draws.
//
// The output is build output, ignored by git (RFD 0048 option 1; scripts/ci/generated-files.json
// "github-refs-wasm"): postinstall, typecheck, build, the test preload and build-web-bundles.sh run
// this first. It is skipped when the file's `source` line matches the crate's sources, so a warm run
// costs one hash of a few files. Needs cargo; adds the wasm32-unknown-unknown target when rustup
// lacks it, into a rustup home of its own when the toolchain cannot take it (ensureTarget). --best-effort
// (postinstall) warns instead of failing, a missing crate included.
//
// The crate builds alone, from a standalone copy of its manifest under the target dir, never through the
// cmux-tui workspace: cargo loads every workspace member and path dependency first, so a sparse checkout
// (cmux-next web bundle publish's push path, run 48526127320) would need the whole workspace for one crate with
// no dependencies. It needs only the crate's Cargo.toml and src/ and cmux-tui/rust-toolchain.toml
// (tests/test_github_refs_wasm_sparse.py). Every release profile setting is set here, so a full tree and a sparse
// one build the same wasm.
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  copyFileSync,
  cpSync,
  existsSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  renameSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const webviews = join(dirname(fileURLToPath(import.meta.url)), "..");
const tui = join(webviews, "..", "cmux-tui");
const crate = join(tui, "crates", "cmux-github-refs");
const out = join(webviews, "src", "githubRefs.wasm.ts");
const TARGET = "wasm32-unknown-unknown";
const bestEffort = process.argv.includes("--best-effort");

// Speed, not size: every reply links through it (opt-level s drew 2x slower).
// LTO and codegen units are the workspace's release profile's, which the standalone build does not read.
const PROFILE = {
  CARGO_PROFILE_RELEASE_STRIP: "true",
  CARGO_PROFILE_RELEASE_OPT_LEVEL: "3",
  CARGO_PROFILE_RELEASE_LTO: "thin",
  CARGO_PROFILE_RELEASE_CODEGEN_UNITS: "1",
};

/** Why the crate cannot build here, or null: a sparse checkout can leave it out. */
function missingInputs() {
  const lack = [join(crate, "Cargo.toml"), join(crate, "src"), join(tui, "rust-toolchain.toml")].filter(
    (path) => !existsSync(path),
  );
  return lack.length
    ? `cmux-tui crate cmux-github-refs is not in this checkout (missing ${lack.map((p) => p.slice(tui.length + 1)).join(", ")})`
    : null;
}

/** The crate's manifest with no workspace inheritance: [package] fields the workspace gave it, and no [lints]. */
function standaloneManifest() {
  const text = readFileSync(join(crate, "Cargo.toml"), "utf8");
  const workspace = existsSync(join(tui, "Cargo.toml")) ? readFileSync(join(tui, "Cargo.toml"), "utf8") : "";
  const field = (name, fallback) =>
    workspace.match(new RegExp(`\\[workspace\\.package\\][^\\[]*?^${name}\\s*=\\s*"([^"]*)"`, "m"))?.[1] ?? fallback;
  const inherited = { edition: field("edition", "2024"), "rust-version": field("rust-version", "1.91") };
  const out = [];
  let section = "";
  for (const line of text.split("\n")) {
    const header = line.match(/^\s*\[([^\]]+)\]/);
    if (header) section = header[1].trim();
    if (section === "lints") continue;
    const inherit = line.match(/^\s*([A-Za-z-]+)\.workspace\s*=\s*true/);
    if (inherit) {
      if (inherited[inherit[1]]) out.push(`${inherit[1]} = "${inherited[inherit[1]]}"`);
      continue;
    }
    out.push(line);
  }
  if (/^\s*\[(dependencies|build-dependencies)\]\s*$/m.test(out.join("\n")))
    throw new Error("cmux-github-refs gained dependencies: build it through the workspace again");
  return `${out.join("\n").trimEnd()}\n\n[workspace]\n`;
}

function sources() {
  const files = [join(crate, "Cargo.toml"), join(tui, "rust-toolchain.toml")];
  if (!existsSync(join(crate, "src"))) return null;
  const walk = (dir) => {
    for (const entry of readdirSync(dir, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name))) {
      const path = join(dir, entry.name);
      if (entry.isDirectory()) walk(path);
      else if (entry.name.endsWith(".rs")) files.push(path);
    }
  };
  walk(join(crate, "src"));
  const hash = createHash("sha256").update(JSON.stringify(PROFILE));
  for (const file of files) hash.update(file.slice(tui.length)).update("\0").update(readFileSync(file)).update("\0");
  return hash.digest("hex").slice(0, 16);
}

/** Whether rustup (with ENV's RUSTUP_HOME) lists the target; null when there is no rustup. */
function targetInstalled(run) {
  try {
    return run("rustup", ["target", "list", "--installed"]).split("\n").includes(TARGET);
  } catch (error) {
    if (error?.code === "ENOENT") return null;
    throw error;
  }
}

/**
 * Makes the wasm target there for cargo, or throws rustup's reason: cargo with no target only says E0463.
 * When `rustup target add` fails (a toolchain linked into the fleet's shared volume: "Read-only file system" or
 * "Cross-device link (os error 18)", Nightly job 149127232336), the pinned channel and the target go into a rustup home
 * of the build's own under the target dir, once, through scripts/cmux-next/rustup_home.py (loop.py's slots use it
 * too), and ENV builds with that home. No rustup at all: cargo below says whether its toolchain has the target.
 */
function ensureTarget(env, target, run, cwd) {
  const installed = targetInstalled(run);
  if (installed !== false) return;
  let addFailure = "";
  try {
    execFileSync("rustup", ["target", "add", TARGET], { cwd, env, stdio: "pipe" });
    if (targetInstalled(run)) return;
    addFailure = "it exited 0 but the target is not listed";
  } catch (error) {
    addFailure = `${error.stderr?.toString().trim() || error.message}`;
  }
  const home = join(target, "rustup");
  const helper = join(webviews, "..", "scripts", "cmux-next", "rustup_home.py");
  console.warn(
    `gen-github-refs-wasm: \`rustup target add ${TARGET}\` failed (${addFailure}); using RUSTUP_HOME=${home}`,
  );
  try {
    execFileSync(
      "python3",
      ["-I", helper, "--toolchain-file", join(tui, "rust-toolchain.toml"), "--home", home, "--target", TARGET],
      { env, stdio: ["ignore", "pipe", "pipe"] },
    );
  } catch (error) {
    const why = error.stderr?.toString().trim() || error.message;
    throw new Error(`rustup could not add ${TARGET}: ${addFailure}; and a rustup home of our own failed: ${why}`);
  }
  env.RUSTUP_HOME = home;
}

function build(key) {
  const env = { ...process.env, ...PROFILE };
  const target = process.env.CARGO_TARGET_DIR || join(tui, "target");
  env.CARGO_TARGET_DIR = target;
  // A fixed path, so the wasm's file names do not vary by run; the toolchain file beside it pins rustc.
  const standalone = join(target, "github-refs-standalone");
  rmSync(standalone, { recursive: true, force: true });
  mkdirSync(standalone, { recursive: true });
  cpSync(join(crate, "src"), join(standalone, "src"), { recursive: true });
  copyFileSync(join(tui, "rust-toolchain.toml"), join(standalone, "rust-toolchain.toml"));
  writeFileSync(join(standalone, "Cargo.toml"), standaloneManifest());
  const run = (cmd, args) =>
    execFileSync(cmd, args, { cwd: standalone, env, stdio: ["ignore", "pipe", "inherit"] }).toString();
  ensureTarget(env, target, run, standalone);
  run("cargo", [
    "build",
    "--manifest-path",
    join(standalone, "Cargo.toml"),
    "--release",
    "-p",
    "cmux-github-refs",
    "--target",
    TARGET,
  ]);
  const wasm = readFileSync(join(target, TARGET, "release", "cmux_github_refs.wasm"));
  const text =
    "// Generated by webviews/scripts/gen-github-refs-wasm.mjs from cmux-tui crate cmux-github-refs: do not edit.\n" +
    `// source ${key}\n` +
    `export const GITHUB_REFS_WASM =\n  "${wasm.toString("base64")}";\n`;
  writeFileSync(`${out}.tmp`, text);
  renameSync(`${out}.tmp`, out);
}

const missing = missingInputs();
if (missing) {
  const message = `gen-github-refs-wasm: ${missing}`;
  if (!bestEffort) {
    console.error(message);
    process.exit(1);
  }
  console.warn(`${message}; continuing (--best-effort)`);
  process.exit(0);
}
const key = sources();
const current = existsSync(out) && readFileSync(out, "utf8").split("\n", 2)[1] === `// source ${key}`;
if (!current) {
  try {
    build(key);
  } catch (error) {
    const message = `gen-github-refs-wasm: ${error instanceof Error ? error.message : String(error)} (needs cargo and \`rustup target add ${TARGET}\`)`;
    if (!bestEffort) {
      console.error(message);
      process.exit(1);
    }
    console.warn(`${message}; continuing (--best-effort)`);
  }
}
