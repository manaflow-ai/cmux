#!/usr/bin/env node
// Builds the chat's GitHub reference store (cmux-tui crate cmux-github-refs) as the wasm
// githubRefsStore.ts compiles, inlined as base64 in src/githubRefs.wasm.ts (shiki's wasm is inlined
// the same way), so the page has it at once, with no fetch before the first reply draws.
//
// The output is build output, ignored by git (RFD 0048 option 1; scripts/ci/generated-files.json
// "github-refs-wasm"): postinstall, typecheck, build, the test preload and build-web-bundles.sh run
// this first. It is skipped when the file's `source` line matches the crate's sources, so a warm run
// costs one hash of a few files. Needs cargo; adds the wasm32-unknown-unknown target when rustup
// lacks it. --best-effort (postinstall) warns instead of failing.
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  renameSync,
  rmSync,
  symlinkSync,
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

// A toolchain linked from the fleet's read-only toolchain store cannot take a target: `rustup target add` fails
// "Read-only file system" or "Cross-device link" (NIGHTLY run 48524142823, nightly-next-prebuild on a nightly-only
// mini; macos-cross-parity run 48495863092). Then the target's rust-std for this exact channel is unpacked into a
// sysroot under the cargo target dir, whose other targets link to the toolchain's own, and only the wasm build
// reads it (--sysroot in the wasm target's RUSTFLAGS). The host toolchain is untouched.
function overlaySysroot(run, target) {
  const sysroot = run("rustc", ["--print", "sysroot"]).trim();
  if (existsSync(join(sysroot, "lib", "rustlib", TARGET, "lib")) && !process.env.CMUX_GITHUB_REFS_WASM_OVERLAY)
    return null;
  const channel = /^\s*channel\s*=\s*"([^"]+)"/m.exec(readFileSync(join(tui, "rust-toolchain.toml"), "utf8"))?.[1];
  if (!channel) throw new Error(`no channel in cmux-tui/rust-toolchain.toml for the ${TARGET} rust-std`);
  const root = join(target, "wasm-sysroot", channel);
  const rustlib = join(root, "lib", "rustlib");
  if (existsSync(join(rustlib, TARGET, "lib"))) return root;
  rmSync(root, { recursive: true, force: true });
  mkdirSync(rustlib, { recursive: true });
  for (const entry of readdirSync(join(sysroot, "lib", "rustlib"))) {
    if (entry !== TARGET) symlinkSync(join(sysroot, "lib", "rustlib", entry), join(rustlib, entry));
  }
  const name = `rust-std-${channel}-${TARGET}`;
  const url = `https://static.rust-lang.org/dist/${name}.tar.xz`;
  const tmp = mkdtempSync(join(target, "wasm-sysroot", ".dl-"));
  try {
    const archive = join(tmp, `${name}.tar.xz`);
    const get = (from, to) =>
      execFileSync("curl", ["-fsSL", "--retry", "3", "--max-time", "300", "-o", to, from], {
        stdio: ["ignore", "inherit", "inherit"],
      });
    get(url, archive);
    get(`${url}.sha256`, `${archive}.sha256`);
    const want = readFileSync(`${archive}.sha256`, "utf8").trim().split(/\s+/)[0];
    const got = createHash("sha256").update(readFileSync(archive)).digest("hex");
    if (want !== got) throw new Error(`${url}: sha256 ${got} is not the published ${want}`);
    execFileSync("tar", ["-xJf", archive, "-C", tmp], { stdio: ["ignore", "inherit", "inherit"] });
    renameSync(join(tmp, name, `rust-std-${TARGET}`, "lib", "rustlib", TARGET), join(rustlib, TARGET));
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
  console.warn(
    `gen-github-refs-wasm: the ${channel} toolchain at ${sysroot} has no ${TARGET} and cannot take one; built with ${url} unpacked in ${root}`,
  );
  return root;
}

function build(key) {
  const env = { ...process.env, ...PROFILE };
  const run = (cmd, args) =>
    execFileSync(cmd, args, { cwd: tui, env, stdio: ["ignore", "pipe", "inherit"] }).toString();
  try {
    if (!run("rustup", ["target", "list", "--installed"]).split("\n").includes(TARGET))
      run("rustup", ["target", "add", TARGET]);
  } catch {
    // No rustup, or a read-only toolchain: the overlay below supplies the target.
  }
  const target = process.env.CARGO_TARGET_DIR || join(tui, "target");
  env.CARGO_TARGET_DIR = target;
  const overlay = overlaySysroot(run, target);
  if (overlay) {
    const key = "CARGO_TARGET_WASM32_UNKNOWN_UNKNOWN_RUSTFLAGS";
    env[key] = `${env[key] ? `${env[key]} ` : ""}--sysroot=${overlay}`;
  }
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
