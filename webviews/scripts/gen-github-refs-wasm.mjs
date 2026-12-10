#!/usr/bin/env node
// Builds the chat's GitHub reference store (cmux-tui crate cmux-github-refs) as the wasm
// githubRefsStore.ts compiles, inlined as base64 in src/githubRefs.wasm.ts (shiki's wasm is inlined
// the same way), so the page has it at once, with no fetch before the first reply draws.
//
// The output is build output, ignored by git (RFD 0048 option 1; scripts/ci/generated-files.json
// "github-refs-wasm"): postinstall, typecheck, build, the test preload and build-web-bundles.sh run
// this first. It is skipped when the file's `source` line matches the crate's sources, so a warm run
// costs one hash of a few files. Needs cargo; adds the wasm32-unknown-unknown target when rustup
// lacks it. --best-effort (postinstall) warns instead of failing. --typecheck (`bun run typecheck`) never
// fails either: a type check needs only the module's shape, so with no cargo on PATH (a Linux runner that only
// typechecks, Nightly job 149336529363) it builds nothing, keeps a store already there or writes a placeholder
// module, and says so. The placeholder's source line never matches, so the next real build replaces it.
//
// The target is installed here, never assumed from a runner image. A fleet Mac's toolchain is a symlink
// into a shared toolchain volume, so `rustup target add` there unpacks in ~/.rustup/tmp and fails on
// the rename across volumes ("Cross-device link (os error 18)", NIGHTLY run 48538365831, 2026-12-10).
// When the target is still missing after that, the pinned toolchain goes into a private RUSTUP_HOME
// (one volume, so the rename works) and cargo builds with it. A later run reuses that home.
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, readdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { homedir } from "node:os";
import { fileURLToPath } from "node:url";

const webviews = join(dirname(fileURLToPath(import.meta.url)), "..");
const tui = join(webviews, "..", "cmux-tui");
const crate = join(tui, "crates", "cmux-github-refs");
const out = join(webviews, "src", "githubRefs.wasm.ts");
const TARGET = "wasm32-unknown-unknown";
const typecheckOnly = process.argv.includes("--typecheck");
const bestEffort = typecheckOnly || process.argv.includes("--best-effort");

function onPath(cmd) {
  return (process.env.PATH || "").split(":").some((dir) => dir && existsSync(join(dir, cmd)));
}

// --typecheck: a module of the right shape for tsc when there is no store, never shipped (its source line
// never matches a crate hash, so any build rebuilds it).
function placeholderForTypecheck() {
  if (!typecheckOnly || existsSync(out)) return;
  writeFileSync(
    out,
    "// Placeholder written by gen-github-refs-wasm.mjs --typecheck (no wasm built here): types only, do not ship.\n" +
      "// source none\n" +
      'export const GITHUB_REFS_WASM =\n  "";\n',
  );
  console.warn(`gen-github-refs-wasm: wrote a placeholder ${out} for the type check`);
}

// Speed, not size: every reply links through it (opt-level s drew 2x slower).
const PROFILE = { CARGO_PROFILE_RELEASE_STRIP: "true", CARGO_PROFILE_RELEASE_OPT_LEVEL: "3" };

function sources() {
  const files = [join(crate, "Cargo.toml"), join(tui, "rust-toolchain.toml")];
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

// The target's standard library is in the sysroot rustc reports: the truth, whatever rustup's
// component list says about a toolchain another volume holds.
function hasTarget(run) {
  try {
    const sysroot = run("rustc", ["--print", "sysroot"]).trim();
    return existsSync(join(sysroot, "lib", "rustlib", TARGET, "lib"));
  } catch {
    return false;
  }
}

function channel() {
  const m = readFileSync(join(tui, "rust-toolchain.toml"), "utf8").match(/^\s*channel\s*=\s*"([^"]+)"/m);
  if (!m) throw new Error("cmux-tui/rust-toolchain.toml names no channel");
  return m[1];
}

function ensureTarget(env, run) {
  if (hasTarget(run)) return;
  try {
    run("rustup", ["target", "add", TARGET]); // idempotent
  } catch (error) {
    console.warn(`gen-github-refs-wasm: rustup target add ${TARGET} failed (${error instanceof Error ? error.message.split("\n")[0] : String(error)}); trying a private RUSTUP_HOME`);
  }
  if (hasTarget(run)) return;
  const home = process.env.CMUX_WASM_RUSTUP_HOME || join(homedir(), ".cache", "cmux", "rustup-wasm");
  env.RUSTUP_HOME = home;
  try {
    run("rustup", ["toolchain", "install", channel(), "--profile", "minimal", "--target", TARGET, "--no-self-update"]);
  } catch (error) {
    throw new Error(`rustup could not install ${channel()} with ${TARGET} in ${home}: ${error instanceof Error ? error.message : String(error)}`);
  }
  if (!hasTarget(run)) throw new Error(`${TARGET} is still missing from ${channel()} in ${home}`);
}

function build(key) {
  const env = { ...process.env, ...PROFILE };
  const run = (cmd, args) =>
    execFileSync(cmd, args, { cwd: tui, env, stdio: ["ignore", "pipe", "inherit"] }).toString();
  ensureTarget(env, run);
  const target = process.env.CARGO_TARGET_DIR || join(tui, "target");
  env.CARGO_TARGET_DIR = target;
  run("cargo", [
    "build",
    "--manifest-path",
    join(tui, "Cargo.toml"),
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

// A sparse checkout without the crate (gallery-advisory.yml's capture job checks out webviews but no cmux-tui crate) has nothing
// to hash or build: --best-effort warns and leaves the store as it is, as for a missing cargo.
if (!existsSync(join(crate, "src"))) {
  const message = `gen-github-refs-wasm: ${join(crate, "src")} is not in this checkout`;
  if (!bestEffort) {
    console.error(message);
    process.exit(1);
  }
  console.warn(`${message}; continuing (--best-effort)`);
  placeholderForTypecheck();
  process.exit(0);
}

const key = sources();
const current = existsSync(out) && readFileSync(out, "utf8").split("\n", 2)[1] === `// source ${key}`;
if (!current && typecheckOnly && !onPath("cargo")) {
  console.warn("gen-github-refs-wasm: no cargo on PATH; the type check builds no wasm (--typecheck)");
  placeholderForTypecheck();
} else if (!current) {
  try {
    build(key);
  } catch (error) {
    const message = `gen-github-refs-wasm: ${error instanceof Error ? error.message : String(error)} (needs cargo and \`rustup target add ${TARGET}\`)`;
    if (!bestEffort) {
      console.error(message);
      process.exit(1);
    }
    console.warn(`${message}; continuing (--best-effort)`);
    placeholderForTypecheck();
  }
}
