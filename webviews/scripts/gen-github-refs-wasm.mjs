#!/usr/bin/env node
// Builds the chat's GitHub reference store (cmux-tui crate cmux-github-refs) as the wasm
// githubRefsStore.ts compiles, inlined as base64 in src/githubRefs.wasm.ts (shiki's wasm is inlined
// the same way), so the page has it at once, with no fetch before the first reply draws.
//
// The output is build output, ignored by git (RFD 0048 option 1; scripts/ci/generated-files.json
// "github-refs-wasm"): postinstall, typecheck, build, the test preload and build-web-bundles.sh run
// this first. It is skipped when the file's `source` line matches the crate's sources, so a warm run
// costs one hash of a few files. Needs cargo; adds the wasm32-unknown-unknown target when rustup
// What it reads outside webviews/, which the web bundle key hashes and the publish job checks out
// (scripts/cmux-next/web-bundle-key.py build_generators):
// web-bundle-inputs: cmux-tui/crates/cmux-github-refs cmux-tui/rust-toolchain.toml
// lacks it. --best-effort (postinstall) warns instead of failing, a missing crate included.
//
// The crate builds alone, from a standalone copy of its manifest under the target dir, never through the
// cmux-tui workspace: cargo loads every workspace member and path dependency first, so a sparse checkout
// (cmux-next web bundle publish's push path, run 48526127320) would need the whole workspace for one crate with
// no dependencies. It needs only the crate's Cargo.toml and src/ and cmux-tui/rust-toolchain.toml
// (tests/test_github_refs_wasm_sparse.py). Every release profile setting is set here, so a full tree and a sparse
// one build the same wasm.
//
// The target is installed here, never assumed from a runner image. A fleet Mac's toolchain is a symlink
// into a shared toolchain volume, so `rustup target add` there unpacks in ~/.rustup/tmp and fails on
// the rename across volumes ("Cross-device link (os error 18)", NIGHTLY run 48538365831, 2026-12-10).
// When the target is still missing after that, the pinned toolchain goes into a private RUSTUP_HOME
// (one volume, so the rename works) and cargo builds with it. A later run reuses that home.
//
// Nothing compiles when the module for the key already exists somewhere: a fresh tree (`cmux app try`'s dev
// server, a new worktree) first reads the content-keyed cache (~/.cache/cmux/github-refs-wasm/<key>.ts), then
// fetches, within a few seconds, the copy the web-bundle publish job uploads at
// files.cmux.com/cmux-next-web/github-refs-wasm/<key>.ts. Only a miss builds, and every build or fetch writes the
// cache. Probe run 48624142702 (2026-12-10): the first `cmux app try` hung 1800 s while this script's
// postinstall build ran cargo and rustc.
// --print-key prints the source key and exits (the publish job and tests read it).
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  copyFileSync,
  cpSync,
  existsSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  realpathSync,
  renameSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { dirname, join, resolve } from "node:path";
import { homedir } from "node:os";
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
    console.warn(
      `gen-github-refs-wasm: rustup target add ${TARGET} failed (${error instanceof Error ? error.message.split("\n")[0] : String(error)}); trying a private RUSTUP_HOME`,
    );
  }
  if (hasTarget(run)) return;
  const home = process.env.CMUX_WASM_RUSTUP_HOME || join(homedir(), ".cache", "cmux", "rustup-wasm");
  env.RUSTUP_HOME = home;
  if (hasTarget(run)) return; // an earlier run installed it there
  try {
    run("rustup", ["toolchain", "install", channel(), "--profile", "minimal", "--target", TARGET, "--no-self-update"]);
  } catch (error) {
    throw new Error(
      `rustup could not install ${channel()} with ${TARGET} in ${home}: ${error instanceof Error ? error.message : String(error)}`,
    );
  }
  if (!hasTarget(run)) throw new Error(`${TARGET} is still missing from ${channel()} in ${home}`);
}

const HEADER =
  "// Generated by webviews/scripts/gen-github-refs-wasm.mjs from cmux-tui crate cmux-github-refs: do not edit.\n";

function moduleText(key, wasm) {
  return `${HEADER}// source ${key}\nexport const GITHUB_REFS_WASM =\n  "${wasm.toString("base64")}";\n`;
}

// A cached or fetched module is data only: exactly the four lines moduleText writes, for this key, holding a
// wasm module. Anything else is refused, so a bad or foreign copy can never put code in the page.
function valid(key, text) {
  if (typeof text !== "string") return false;
  const m = text.match(
    /^([^\n]*\n)\/\/ source ([0-9a-f]{16})\nexport const GITHUB_REFS_WASM =\n {2}"([A-Za-z0-9+/]+={0,2})";\n$/,
  );
  if (!m || m[1] !== HEADER || m[2] !== key) return false;
  const wasm = Buffer.from(m[3], "base64");
  return wasm.length > 8 && wasm.subarray(0, 4).equals(Buffer.from([0, 0x61, 0x73, 0x6d]));
}

function write(path, text) {
  mkdirSync(dirname(path), { recursive: true });
  const tmp = `${path}.${process.pid}.tmp`;
  writeFileSync(tmp, text);
  renameSync(tmp, path);
}

const cacheDir = process.env.CMUX_GITHUB_REFS_WASM_CACHE || join(homedir(), ".cache", "cmux", "github-refs-wasm");
const fetchBase = (
  process.env.CMUX_GITHUB_REFS_WASM_BASE ||
  `${process.env.CMUX_WEB_BUNDLES_BASE || "https://files.cmux.com/cmux-next-web"}/github-refs-wasm`
).replace(/\/+$/, "");
// The whole fetch, headers and body, is bounded: a slow or dead network costs at most this, then the build runs.
const FETCH_MS = Number(process.env.CMUX_GITHUB_REFS_WASM_FETCH_TIMEOUT_MS) || 5000;

function fromCache(key) {
  try {
    const text = readFileSync(join(cacheDir, `${key}.ts`), "utf8");
    return valid(key, text) ? text : null;
  } catch {
    return null;
  }
}

async function fromPublished(key) {
  if (process.env.CMUX_GITHUB_REFS_WASM_FETCH === "0" || typeof fetch !== "function") return null;
  try {
    const response = await fetch(`${fetchBase}/${key}.ts`, { signal: AbortSignal.timeout(FETCH_MS) });
    if (!response.ok) return null;
    const text = await response.text();
    if (valid(key, text)) return text;
    console.warn(`gen-github-refs-wasm: ${fetchBase}/${key}.ts is not the module for ${key}; building`);
  } catch {
    // Offline, timed out or refused: build.
  }
  return null;
}

function remember(key, text) {
  try {
    write(join(cacheDir, `${key}.ts`), text);
  } catch (error) {
    console.warn(
      `gen-github-refs-wasm: could not cache ${key} in ${cacheDir}: ${error instanceof Error ? error.message : String(error)}`,
    );
  }
}

function build(key) {
  const env = { ...process.env, ...PROFILE };
  const target = process.env.CARGO_TARGET_DIR || join(tui, "target");
  env.CARGO_TARGET_DIR = target;
  // One folder per run: the bundle builders run side by side and each makes this file, so a shared folder would
  // be removed under another run's cargo. The crate has no panics and the module is stripped, so the folder's name
  // is not in the wasm; the toolchain file beside it pins rustc.
  const standalone = join(target, `github-refs-standalone-${process.pid}`);
  rmSync(standalone, { recursive: true, force: true });
  mkdirSync(standalone, { recursive: true });
  cpSync(join(crate, "src"), join(standalone, "src"), { recursive: true });
  copyFileSync(join(tui, "rust-toolchain.toml"), join(standalone, "rust-toolchain.toml"));
  writeFileSync(join(standalone, "Cargo.toml"), standaloneManifest());
  const run = (cmd, args) =>
    execFileSync(cmd, args, { cwd: standalone, env, stdio: ["ignore", "pipe", "inherit"] }).toString();
  try {
    ensureTarget(env, run);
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
    return moduleText(key, readFileSync(join(target, TARGET, "release", "cmux_github_refs.wasm")));
  } finally {
    rmSync(standalone, { recursive: true, force: true });
  }
}

/** Fast in-process freshness check used by test/preload.ts to avoid spawning a subprocess when current. */
export function isGithubRefsWasmCurrent() {
  if (missingInputs()) return false;
  const key = sources();
  return (
    !(key instanceof Error) && existsSync(out) && readFileSync(out, "utf8").split("\n", 2)[1] === `// source ${key}`
  );
}

const canonical = (p) => {
  try {
    return realpathSync(p);
  } catch {
    return resolve(p);
  }
};

if (process.argv[1] && canonical(process.argv[1]) === canonical(fileURLToPath(import.meta.url))) {
  // A sparse checkout without the crate (gallery-advisory.yml's capture job checks out webviews but no cmux-tui crate) has nothing
  // to hash or build: --best-effort warns and leaves the store as it is, as for a missing cargo.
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
  if (process.argv.includes("--print-key")) {
    console.log(key);
    process.exit(0);
  }
  const current = existsSync(out) && readFileSync(out, "utf8").split("\n", 2)[1] === `// source ${key}`;
  if (!current) {
    try {
      if (key instanceof Error) throw key;
      let text = fromCache(key);
      if (!text) {
        text = (await fromPublished(key)) || build(key);
        remember(key, text);
      }
      write(out, text);
    } catch (error) {
      const message = `gen-github-refs-wasm: ${error instanceof Error ? error.message : String(error)} (needs cargo and \`rustup target add ${TARGET}\`)`;
      if (!bestEffort) {
        console.error(message);
        process.exit(1);
      }
      console.warn(`${message}; continuing (--best-effort)`);
    }
  }
}
