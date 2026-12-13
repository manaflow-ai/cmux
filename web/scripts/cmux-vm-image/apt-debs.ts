#!/usr/bin/env bun
/**
 * Write apt.ubuntu.debs in images/cmux-vm/inputs.lock.json: for every Ubuntu pin (apt.ubuntu.packages, the
 * first-use closures, devTree.apt), its .deb's pool path, sha256 and size from the lock's dated snapshot.
 * Run from web/ after changing a pin or the snapshot date:
 *   bun ../images/cmux-vm/apt-debs.ts [--lock <path>] [--check] [--repin [--snapshot YYYYMMDDTHHMMSSZ]]
 * --check writes nothing and exits 1 when the lock's records differ from the snapshot's, or a pin has no .deb in it.
 * --repin moves every pin to the newest version the snapshot carries for its name (and --snapshot first moves the
 * lock to that snapshot), so the pins are one snapshot's state. A pin left at an older snapshot's version is how
 * the image bakes broke on 2026-12-12: Ubuntu's gcc-14 security update reached the base image, and the locked
 * libgfortran5, which needs gcc-14-base at its own exact version, no longer installed on it.
 *
 * The index is the snapshot's signed one: InRelease is checked with gpgv against the lock's keyring
 * (apt.ubuntu.signedBy, present on any Ubuntu host), and each Packages.xz against InRelease's SHA256.
 * The bake then fetches each file by these records and never reads an index (bake.ts installUbuntuDebs).
 * The indexes download in parallel: snapshot.ubuntu.com serves about 110 KB/s per connection.
 */
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { type AptDeb, DEFAULT_LOCK_PATH, parseInputsLock, ubuntuPins } from "./lock";

const ARCH = "amd64";

async function fetchBytes(url: string): Promise<Buffer> {
  for (let attempt = 1; ; attempt++) {
    try {
      const res = await fetch(url);
      if (!res.ok) throw new Error(`${url}: HTTP ${res.status}`);
      return Buffer.from(await res.arrayBuffer());
    } catch (error) {
      if (attempt >= 3) throw error;
    }
  }
}

/** The Release text of a signed InRelease, or a thrown error when gpgv refuses it. */
function verifiedRelease(inRelease: Buffer, keyring: string, dir: string, suite: string): string {
  const signed = path.join(dir, `${suite}.InRelease`);
  const out = path.join(dir, `${suite}.Release`);
  writeFileSync(signed, inRelease);
  const gpgv = spawnSync("gpgv", ["--keyring", keyring, "--output", out, signed], { encoding: "utf8" });
  if (gpgv.status !== 0) throw new Error(`gpgv refused ${suite}/InRelease: ${gpgv.stderr}`);
  return readFileSync(out, "utf8");
}

/** Packages-file paragraphs -> `name=version` -> deb, for amd64 and all. */
export function parsePackages(text: string): Map<string, AptDeb> {
  const debs = new Map<string, AptDeb>();
  for (const para of text.split("\n\n")) {
    const field = (name: string) => para.match(new RegExp(`^${name}: (.*)$`, "m"))?.[1];
    const [pkg, version, arch, filename, sha256, size] = ["Package", "Version", "Architecture", "Filename", "SHA256", "Size"].map(field);
    if (!pkg || !version || !filename || !sha256 || !size || (arch !== ARCH && arch !== "all")) continue;
    debs.set(`${pkg}=${version}`, { path: filename, sha256, size: Number(size) });
  }
  return debs;
}

/** The lock's debs block, one pin per line, as the lock carries it. */
export function debsBlock(debs: ReadonlyMap<string, AptDeb>, indent = "      "): string {
  const lines = [...debs.entries()]
    .sort(([a], [b]) => a.localeCompare(b))
    .map(([pin, d]) => `${indent}  ${JSON.stringify(pin)}: { "path": ${JSON.stringify(d.path)}, "sha256": ${JSON.stringify(d.sha256)}, "size": ${d.size} }`);
  return `${indent}"debs": {\n${lines.join(",\n")}\n${indent}}`;
}

/** The lock text with its apt.ubuntu.debs block replaced (or added after apt.ubuntu.firstUse). */
export function withDebsBlock(lockText: string, block: string): string {
  const existing = /^ {6}"debs": \{\n[\s\S]*?\n {6}\}/m;
  if (existing.test(lockText)) return lockText.replace(existing, () => block);
  const firstUseEnd = /(^ {6}"firstUse": \{\n[\s\S]*?\n {6}\})(\n {4}\},\n {4}"pgdg")/m;
  if (!firstUseEnd.test(lockText)) throw new Error("cannot find apt.ubuntu.firstUse's end to add debs after");
  return lockText.replace(firstUseEnd, (_, firstUse: string, rest: string) => `${firstUse},\n${block}${rest}`);
}

/** dpkg's version order (deb-version(7)): epoch, then upstream and revision, each by dpkg's ~-first lexical rule. */
export function compareDebianVersions(a: string, b: string): number {
  const split = (v: string) => {
    const colon = v.indexOf(":");
    const epoch = colon >= 0 ? Number(v.slice(0, colon)) : 0;
    const rest = colon >= 0 ? v.slice(colon + 1) : v;
    const dash = rest.lastIndexOf("-");
    return { epoch, upstream: dash >= 0 ? rest.slice(0, dash) : rest, revision: dash >= 0 ? rest.slice(dash + 1) : "0" };
  };
  const order = (c: string | undefined) => (c === undefined ? 0 : c === "~" ? -1 : /[A-Za-z]/.test(c) ? c.charCodeAt(0) : c.charCodeAt(0) + 256);
  const part = (x: string, y: string): number => {
    let i = 0;
    let j = 0;
    while (i < x.length || j < y.length) {
      while ((i < x.length && !/\d/.test(x[i]!)) || (j < y.length && !/\d/.test(y[j]!))) {
        const cx = i < x.length && !/\d/.test(x[i]!) ? x[i] : undefined;
        const cy = j < y.length && !/\d/.test(y[j]!) ? y[j] : undefined;
        const d = order(cx) - order(cy);
        if (d !== 0) return d;
        if (cx !== undefined) i++;
        if (cy !== undefined) j++;
      }
      let nx = "";
      let ny = "";
      while (i < x.length && /\d/.test(x[i]!)) nx += x[i++];
      while (j < y.length && /\d/.test(y[j]!)) ny += y[j++];
      const d = Number(nx || "0") - Number(ny || "0");
      if (d !== 0) return d;
    }
    return 0;
  };
  const x = split(a);
  const y = split(b);
  return x.epoch - y.epoch || part(x.upstream, y.upstream) || part(x.revision, y.revision);
}

/** name -> the newest version a snapshot's indexes carry for it (all suites merged). */
export function newestVersions(index: ReadonlyMap<string, AptDeb>): Map<string, string> {
  const newest = new Map<string, string>();
  for (const pin of index.keys()) {
    const at = pin.indexOf("=");
    const name = pin.slice(0, at);
    const version = pin.slice(at + 1);
    const seen = newest.get(name);
    if (seen === undefined || compareDebianVersions(version, seen) > 0) newest.set(name, version);
  }
  return newest;
}

/**
 * The lock text with every Ubuntu pin (apt.ubuntu.packages, firstUse, graduated, devTree.apt) at `newest`'s version
 * for its name; a name the snapshot does not carry keeps its pin (and --check then names it). Only the pin entries
 * change: an entry is rewritten only where the lock carries `"name": "version"` exactly as many times as its pin
 * sections do, so a same-looking line elsewhere (base.basePackages records the base, not a pin) is never moved.
 */
export function repinnedLock(lockText: string, newest: ReadonlyMap<string, string>): { text: string; moved: string[] } {
  const raw = JSON.parse(lockText);
  const ubuntu = raw.apt.ubuntu;
  const sections: Record<string, string>[] = [ubuntu.packages, ...Object.values(ubuntu.firstUse ?? {}), ubuntu.graduated, raw.devTree?.apt].filter(
    (s): s is Record<string, string> => typeof s === "object" && s !== null,
  );
  const want = new Map<string, number>();
  for (const s of sections) for (const [name, version] of Object.entries(s)) want.set(`${name}=${version}`, (want.get(`${name}=${version}`) ?? 0) + 1);
  let text = lockText;
  const moved: string[] = [];
  for (const [pin, count] of want) {
    const at = pin.indexOf("=");
    const name = pin.slice(0, at);
    const version = pin.slice(at + 1);
    const to = newest.get(name);
    if (to === undefined || to === version) continue;
    const entry = `${JSON.stringify(name)}: ${JSON.stringify(version)}`;
    const re = new RegExp(`(?<=[{,]\\s*)${entry.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}(?=\\s*[,}\\n])`, "gm");
    const hits = [...text.matchAll(re)].length;
    const base = raw.base?.basePackages?.[name] === version ? 1 : 0;
    if (hits !== count + base) throw new Error(`cannot repin ${pin}: the lock has ${hits} entries for it, its pin sections ${count}`);
    if (base) {
      // Rewrite only the pin sections' entries: walk the matches and skip the one inside base.basePackages.
      const baseStart = text.indexOf('"basePackages"');
      const baseEnd = text.indexOf("}", baseStart);
      text = text.replace(re, (m: string, offset: number) => (offset > baseStart && offset < baseEnd ? m : `${JSON.stringify(name)}: ${JSON.stringify(to)}`));
    } else {
      text = text.replace(re, () => `${JSON.stringify(name)}: ${JSON.stringify(to)}`);
    }
    moved.push(`${name} ${version} -> ${to}`);
  }
  return { text, moved };
}

/** The lock text moved to another dated snapshot: apt.ubuntu.snapshot and its uri. */
export function withSnapshot(lockText: string, snapshot: string): string {
  if (!/^\d{8}T\d{6}Z$/.test(snapshot)) throw new Error(`--snapshot ${snapshot}: want YYYYMMDDTHHMMSSZ`);
  const raw = JSON.parse(lockText);
  const old = String(raw.apt.ubuntu.snapshot);
  const text = lockText.replace(`"uri": "https://snapshot.ubuntu.com/ubuntu/${old}/"`, `"uri": "https://snapshot.ubuntu.com/ubuntu/${snapshot}/"`).replace(`"snapshot": "${old}"`, `"snapshot": "${snapshot}"`);
  const moved = JSON.parse(text);
  if (moved.apt.ubuntu.snapshot !== snapshot || moved.apt.ubuntu.uri !== `https://snapshot.ubuntu.com/ubuntu/${snapshot}/`) throw new Error("cannot place the new snapshot in the lock");
  return text;
}

export async function main(argv = process.argv): Promise<number> {
  const lockIndex = argv.indexOf("--lock");
  const lockPath = path.resolve(lockIndex >= 0 ? argv[lockIndex + 1]! : DEFAULT_LOCK_PATH);
  const check = argv.includes("--check");
  const repin = argv.includes("--repin");
  const snapshotIndex = argv.indexOf("--snapshot");
  if (snapshotIndex >= 0 && !repin) throw new Error("--snapshot moves the lock to another snapshot, so its pins move too: pass --repin with it");
  if (check && repin) throw new Error("--check writes nothing; --repin writes the lock: pass one");
  const original = readFileSync(lockPath, "utf8");
  let text = snapshotIndex >= 0 ? withSnapshot(original, argv[snapshotIndex + 1] ?? "") : original;
  const raw = JSON.parse(text);
  const ubuntu = raw.apt.ubuntu;
  const base = String(ubuntu.uri).replace(/\/?$/, "/");
  const dir = mkdtempSync(path.join(tmpdir(), "apt-debs-"));
  const index = new Map<string, AptDeb>();
  try {
    for (const suite of ubuntu.suites as string[]) {
      const release = verifiedRelease(await fetchBytes(`${base}dists/${suite}/InRelease`), ubuntu.signedBy, dir, suite);
      const sha256Section = release.split(/^SHA256:$/m)[1] ?? "";
      const indexes = await Promise.all(
        (ubuntu.components as string[]).map(async (component) => {
          const rel = `${component}/binary-${ARCH}/Packages.xz`;
          const bytes = await fetchBytes(`${base}dists/${suite}/${rel}`);
          const sha = createHash("sha256").update(bytes).digest("hex");
          if (!new RegExp(`^ ${sha}\\s+${bytes.length} ${rel.replace(/[.+]/g, "\\$&")}$`, "m").test(sha256Section)) throw new Error(`${suite}/${rel}: sha256 is not the signed Release's`);
          const xz = spawnSync("xz", ["-dc"], { input: bytes, maxBuffer: 1 << 30 });
          if (xz.status !== 0) throw new Error(`${suite}/${rel}: xz failed`);
          return xz.stdout.toString("utf8");
        }),
      );
      for (const packages of indexes) for (const [pin, deb] of parsePackages(packages)) index.set(pin, deb);
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
  if (repin) {
    const result = repinnedLock(text, newestVersions(index));
    text = result.text;
    for (const line of result.moved) console.log(`repin: ${line}`);
  }
  const pins = ubuntuPins(JSON.parse(text).apt, JSON.parse(text).devTree);
  const found = new Map<string, AptDeb>();
  for (const pin of pins) {
    const deb = index.get(pin);
    if (deb) found.set(pin, deb);
  }
  const missing = pins.filter((pin) => !found.has(pin));
  if (missing.length > 0) {
    console.error(`snapshot ${ubuntu.snapshot} has no .deb for ${missing.length} pins: ${missing.join(", ")}${repin ? "" : " (bun ../images/cmux-vm/apt-debs.ts --repin moves every pin to the snapshot's version)"}`);
    return 1;
  }
  const updated = withDebsBlock(text, debsBlock(found));
  parseInputsLock(updated);
  if (check) {
    if (updated === original) return 0;
    console.error(`apt.ubuntu.debs differs from snapshot ${ubuntu.snapshot}; run bun ../images/cmux-vm/apt-debs.ts`);
    return 1;
  }
  if (updated !== original) writeFileSync(lockPath, updated);
  console.log(`apt.ubuntu.debs: ${found.size} pins from snapshot ${ubuntu.snapshot}${updated === original ? " (unchanged)" : ""}`);
  return 0;
}
