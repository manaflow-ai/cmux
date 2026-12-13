/**
 * Re-measure the base image's package list and, when it drifted from images/cmux-vm/inputs.lock.json, record it.
 *
 * The bake refuses a base whose kernel or dpkg list differs from the lock's `base.fingerprint` (bake.ts checkBase).
 * Each drift then needed a hand PR (cmux#77636, 7f7f8728... -> f98ea979...). This is the redesign:
 *
 *   measure  boots the lock's base snapshot. A match is done (one VM). A mismatch boots a second VM, and only a
 *            list that is identical on both is recorded: the lock file in this checkout is rewritten with
 *            withFingerprint, exactly what `bake.ts --update-lock` writes, so the bake that follows goes on, and the
 *            step outputs carry the observation to the relock-pr job. A list that differs between the two runs is
 *            not recorded (a warning; the bake then fails on the drift as before).
 *   apply    writes a given observation into a lock (the relock-pr job, on the tip's checkout).
 *
 *   bun scripts/cmux-vm-image/relock.ts measure [--lock P] [--out-dir D]
 *   bun scripts/cmux-vm-image/relock.ts apply --kernel K --sha S --count N [--lock P]
 *
 * Nothing changes silently: the lock change reaches feat-cmux-next only through the pull request that
 * images/cmux-vm/relock-pr.sh opens (or updates), and that PR carries the lock diff.
 */
import { appendFileSync, readFileSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import {
  DEFAULT_LOCK_PATH,
  type BaseObservation,
  type InputsLock,
  fingerprintProblems,
  parseDpkgList,
  parseInputsLock,
  withBaseObservation,
} from "./lock";

/** The same command bake.ts checkBase runs (its DPKG_LIST), so the digest is the one the bake compares. */
export const FINGERPRINT_COMMAND = (dpkgList: string) =>
  `uname -r && ${dpkgList} > /root/base-dpkg.tsv && sha256sum /root/base-dpkg.tsv | cut -d' ' -f1 && wc -l < /root/base-dpkg.tsv`;

const RUNTIME_COMMAND = [
  "printf 'node=%s\\n' \"$(node --version)\"",
  "printf 'npm=%s\\n' \"$(npm --version)\"",
  "printf 'bun=%s\\n' \"$(bun --version)\"",
  "printf 'python3=%s\\n' \"$(python3 --version 2>&1)\"",
  "printf 'uv=%s\\n' \"$(uv --version)\"",
  "printf 'docker=%s\\n' \"$(docker --version)\"",
].join("; ");

export function parseObservation(out: string): BaseObservation {
  const [kernelRelease, dpkgListSha256, count] = out.trim().split("\n").map((line) => line.trim());
  const dpkgPackageCount = Number(count);
  if (!kernelRelease || !/^[0-9a-f]{64}$/.test(dpkgListSha256 ?? "") || !Number.isInteger(dpkgPackageCount) || dpkgPackageCount <= 0) {
    throw new Error(`unreadable base fingerprint output: ${JSON.stringify(out.slice(0, 200))}`);
  }
  return { kernelRelease, dpkgListSha256: dpkgListSha256!, dpkgPackageCount };
}

function parseRuntimes(out: string, expected: readonly string[]): Record<string, string> {
  const values: Record<string, string> = {};
  for (const line of out.trim().split("\n")) {
    const separator = line.indexOf("=");
    if (separator > 0) {
      const name = line.slice(0, separator);
      const value = line.slice(separator + 1).trim();
      if (!value) throw new Error(`base runtime probe returned an empty ${name} value`);
      values[name] = value;
    }
  }
  const missing = expected.filter((name) => !(name in values));
  if (missing.length > 0) throw new Error(`base runtime probe omitted ${missing.join(", ")}`);
  return values;
}

function basePackages(lock: InputsLock, dpkgText: string): Record<string, string> {
  const dpkg = parseDpkgList(dpkgText);
  return Object.fromEntries(Object.keys(lock.base.basePackages).flatMap((name) => {
    const version = dpkg.get(name);
    return version ? [[name, version]] : [];
  }));
}

export function baseObservationProblems(lock: InputsLock, observed: BaseObservation): string[] {
  const problems = fingerprintProblems(lock, observed);
  if (observed.basePackages) {
    for (const [name, expected] of Object.entries(lock.base.basePackages)) {
      const actual = observed.basePackages[name];
      if (actual !== expected) problems.push(`base package ${name}: lock ${expected}, base ${actual ?? "absent"}`);
    }
  }
  if (observed.runtimes) {
    for (const [name, expected] of Object.entries(lock.base.runtimes)) {
      const actual = observed.runtimes[name];
      if (!(actual ?? "").startsWith(expected)) problems.push(`base runtime ${name}: lock ${expected}, base ${actual ?? "absent"}`);
    }
  }
  return problems;
}

function sameRecord(first: Readonly<Record<string, string>> | undefined, second: Readonly<Record<string, string>> | undefined): boolean {
  const a = first ?? {};
  const b = second ?? {};
  const names = [...new Set([...Object.keys(a), ...Object.keys(b)])].sort();
  return names.every((name) => a[name] === b[name]);
}

function sameObservation(first: BaseObservation, second: BaseObservation): boolean {
  return first.kernelRelease === second.kernelRelease &&
    first.dpkgListSha256 === second.dpkgListSha256 &&
    first.dpkgPackageCount === second.dpkgPackageCount &&
    sameRecord(first.basePackages, second.basePackages) &&
    sameRecord(first.runtimes, second.runtimes);
}

export type RelockDecision =
  | { action: "match" }
  | { action: "unstable"; reason: string }
  | { action: "relock"; observed: BaseObservation; problems: string[] };

/** `second` is read only when `first` differs from the lock; pass it lazily so a match costs one VM. */
export async function decideRelock(lockText: string, first: BaseObservation, second: () => Promise<BaseObservation>): Promise<RelockDecision> {
  const problems = baseObservationProblems(parseInputsLock(lockText), first);
  if (problems.length === 0) return { action: "match" };
  const again = await second();
  if (!sameObservation(first, again)) {
    return { action: "unstable", reason: `two boots of the base measured different locked inputs: ${first.dpkgListSha256} (${first.dpkgPackageCount}, kernel ${first.kernelRelease}) and ${again.dpkgListSha256} (${again.dpkgPackageCount}, kernel ${again.kernelRelease})` };
  }
  return { action: "relock", observed: first, problems };
}

function arg(name: string, argv: string[]): string | undefined {
  const i = argv.indexOf(name);
  return i >= 0 ? argv[i + 1] : undefined;
}

function output(lines: Record<string, string>): void {
  const file = process.env.GITHUB_OUTPUT;
  if (!file) return;
  appendFileSync(file, Object.entries(lines).map(([k, v]) => `${k}=${v}\n`).join(""));
}

async function measure(argv: string[]): Promise<number> {
  const lockPath = path.resolve(arg("--lock", argv) ?? DEFAULT_LOCK_PATH);
  const outDir = path.resolve(arg("--out-dir", argv) ?? "cmux-vm-image-out");
  const tag = (process.env.TAG ?? "local").toLowerCase().replace(/[^a-z0-9-]/g, "-").slice(0, 30);
  const lockText = readFileSync(lockPath, "utf8");
  const lock = parseInputsLock(lockText);
  const { Ledger, createVm, deleteVm, firstExec, freestyleClient, run } = await import("./guest");
  const { DPKG_LIST } = await import("./bake");
  const fs = freestyleClient();
  const ledger = new Ledger(path.join(outDir, "relock", "resources.tsv"));
  const once = async (suffix: string): Promise<BaseObservation> => {
    const b = await createVm(fs, ledger, { name: `cmuxnp-dev-vmimg-relock-${tag}-${suffix}`, snapshotId: lock.base.snapshot });
    try {
      await firstExec(b.vm, b.t0);
      const r = await run(b.vm, FINGERPRINT_COMMAND(DPKG_LIST));
      if (r.code !== 0) throw new Error(`base fingerprint exited ${r.code}: ${r.stderr.slice(-300)}`);
      const dpkg = await run(b.vm, "cat /root/base-dpkg.tsv");
      if (dpkg.code !== 0) throw new Error(`base package list read exited ${dpkg.code}: ${dpkg.stderr.slice(-300)}`);
      const runtimes = await run(b.vm, RUNTIME_COMMAND);
      if (runtimes.code !== 0) throw new Error(`base runtime probe exited ${runtimes.code}: ${runtimes.stderr.slice(-300)}`);
      return {
        ...parseObservation(r.stdout),
        basePackages: basePackages(lock, dpkg.stdout),
        runtimes: parseRuntimes(runtimes.stdout, Object.keys(lock.base.runtimes)),
      };
    } finally {
      await deleteVm(b.vm, b.vmId, `relock-${suffix}`, ledger);
    }
  };
  // A mismatch is confirmed on a second VM, started only then: a match costs one boot.
  const first = await once("a");
  const decision = await decideRelock(lockText, first, () => once("b"));
  if (decision.action === "match") {
    console.log(`RELOCK match: the base still carries the lock's fingerprint (${first.dpkgListSha256.slice(0, 12)}, ${first.dpkgPackageCount} packages)`);
    output({ relock: "" });
    return 0;
  }
  if (decision.action === "unstable") {
    console.log(`::warning title=Base fingerprint::${decision.reason}; not recorded, the bake fails on the drift`);
    output({ relock: "" });
    return 0;
  }
  const { observed, problems } = decision;
  writeFileSync(lockPath, withBaseObservation(lockText, observed, new Date().toISOString()));
  console.log(`RELOCK drift, stable on two boots; recorded in ${lockPath} for this bake: ${problems.join("; ")}`);
  console.log(`::notice title=Base lock inputs::the base's fingerprint, packages and runtimes changed; a lock pull request records them (relock-pr)`);
  output({
    relock: "true",
    relock_kernel: observed.kernelRelease,
    relock_sha: observed.dpkgListSha256,
    relock_count: String(observed.dpkgPackageCount),
    relock_base_packages: JSON.stringify(observed.basePackages ?? {}),
    relock_runtimes: JSON.stringify(observed.runtimes ?? {}),
  });
  return 0;
}

function apply(argv: string[]): number {
  const lockPath = path.resolve(arg("--lock", argv) ?? DEFAULT_LOCK_PATH);
  const parseMap = (name: string): Record<string, string> | undefined => {
    const raw = arg(name, argv);
    if (!raw) return undefined;
    const value: unknown = JSON.parse(raw);
    if (!value || typeof value !== "object" || Array.isArray(value) || Object.values(value).some((item) => typeof item !== "string")) {
      throw new Error(`${name} must be a JSON object of string values`);
    }
    return value as Record<string, string>;
  };
  const observed = {
    kernelRelease: arg("--kernel", argv) ?? "",
    dpkgListSha256: arg("--sha", argv) ?? "",
    dpkgPackageCount: Number(arg("--count", argv)),
    basePackages: parseMap("--base-packages-json"),
    runtimes: parseMap("--runtimes-json"),
  };
  parseObservation(`${observed.kernelRelease}\n${observed.dpkgListSha256}\n${observed.dpkgPackageCount}`);
  const lockText = readFileSync(lockPath, "utf8");
  if (baseObservationProblems(parseInputsLock(lockText), observed).length === 0) return 0;
  writeFileSync(lockPath, withBaseObservation(lockText, observed, new Date().toISOString()));
  return 0;
}

export async function main(argv = process.argv): Promise<number> {
  const command = argv[2];
  if (command === "measure") return measure(argv);
  if (command === "apply") return apply(argv);
  throw new Error("usage: relock.ts measure [--lock P] [--out-dir D] | apply --kernel K --sha S --count N [--base-packages-json JSON] [--runtimes-json JSON] [--lock P]");
}

// Bun-only `import.meta.main` is not in TypeScript's ImportMeta type (promote-record.ts).
if (process.argv[1] !== undefined && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) process.exit(await main());
