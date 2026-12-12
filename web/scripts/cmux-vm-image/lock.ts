/**
 * The cmux VM image input lock (images/cmux-vm/inputs.lock.json) and the pure
 * helpers the bake, smoke and reproducibility scripts share
 * (plans/cmux-next/vm-image.md sections 4.1, 4.5 and 4.10).
 *
 * The bake reads only the lock. Every input is exact: the provider base by
 * fingerprint (kernel release + sha256 of the sorted dpkg list), every apt
 * package by exact version and by its .deb's sha256 and size from a dated
 * snapshot mirror (apt.ubuntu.debs), and every program by URL, sha256 and size. A range, a missing digest or an unknown program is a
 * validation error, so a lock that would let the bake float never parses.
 */
import { readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { createHash } from "node:crypto";

export const LOCK_SCHEMA = 1;

/** Every program the image carries in its store. A program outside this list is refused. */
export const KNOWN_PROGRAMS = [
  "cmux-tui",
  "cmux-tui-hook",
  "claude",
  "codex",
  "opencode",
  "pi",
  // pi's ACP adapter: acpmux lists pi only when `pi-acp` is on PATH (acpmux config/discover.rs), so an
  // image with pi and no adapter refused every pi start (hq#11225).
  "pi-acp",
  // Cursor's agent CLI (Leo 2026-11-10: "if somebody has a ChatGPT subscription or a Cursor
  // subscription"); acpmux runs it as `cursor-agent acp` (acpmux config/discover.rs).
  "cursor-agent",
  "gemini",
  "grok",
  // The Antigravity CLI (Leo 2026-11-25: "we'll want to set up antigravity/antigravity cli and opencode
  // capable"); acpmux runs it as `agy acp` (acpmux config/discover.rs). Its updater stays off on the image
  // (AGY_CLI_DISABLE_AUTO_UPDATE, bake.ts agyProfileScript): the lock pins the version.
  "agy",
  "workerd",
  "gh",
  "juicefs",
  // The compiler cache shared across one person's machines (RFD 0068 item 6). The image only installs it: a
  // machine's RUSTC_WRAPPER and cache settings come from the platform, and only when the cache is configured.
  "sccache",
  // Executor (executor.sh, MIT) for the Cloud Chief (RFD 0111 step 4): cmux-executor.service serves it to the
  // Chief's MCP store with a key it makes on each machine's first start; nothing secret is baked.
  "executor",
] as const;
/**
 * Programs the lock may carry but does not require yet: their release does not
 * exist, so they are pinned only once it does (cloud-automation.md section 2.2).
 */
export const OPTIONAL_PROGRAMS = ["cmux-cua", "chrome-for-testing", "cmux-browser-host", "agent-desktop", "cmux-rd", "optchat-chief"] as const;
export type ProgramName = (typeof KNOWN_PROGRAMS)[number] | (typeof OPTIONAL_PROGRAMS)[number];

/** Role names a program or a lock role may use (vm-image.md 4.3, cloud-automation.md 2.1). */
export const KNOWN_ROLES = [
  "interactive",
  "automation",
  "team",
  "desktop",
  "browser",
  "remote-browser",
  "cua",
  "display",
  "display-wm",
  "cua-video",
  "fonts",
  "ssh",
] as const;
export type RoleName = (typeof KNOWN_ROLES)[number];

/**
 * A role in the lock: `default` says whether `cmux host` starts it without a
 * request; `firstUse` packages are not baked and are installed from the dated
 * snapshot the first time the role starts.
 */
export type LockedRole = {
  readonly default: "on" | "off";
  readonly firstUse?: boolean;
  /** Top-level apt package names; each is in apt.ubuntu.packages, or in apt.ubuntu.firstUse.<role> for a first-use role. */
  readonly apt: readonly string[];
  /** Environment for the role's processes (roles.json); never a sandbox-off switch. */
  readonly env?: Readonly<Record<string, string>>;
};

export const PROGRAM_FORMATS = ["raw", "tar.gz", "npm", "zip"] as const;
export type ProgramFormat = (typeof PROGRAM_FORMATS)[number];

export type Artifact = {
  readonly version: string;
  readonly url: string;
  readonly sha256: string;
  readonly size: number;
};

export type LockedProgram = Artifact & {
  readonly name: ProgramName;
  readonly format: ProgramFormat;
  /** Raw downloads only: the file name inside the store entry. */
  readonly fileName?: string;
  /** Command name -> path inside the store entry. */
  readonly bin: Readonly<Record<string, string>>;
  /** Arguments that print the version; empty means "only check it is executable". */
  readonly versionArgs: readonly string[];
  /** Substring the version output must contain. */
  readonly expect?: string;
  readonly checksumsUrl?: string;
  readonly checksumsName?: string;
  readonly source?: string;
  readonly roles?: readonly RoleName[];
  /** cmux-rd only: the crate version whose release is not published yet (the pin may trail the crate by that one release); cleared by the PR that pins it. */
  readonly pendingRelease?: string;
  /** Installed into the store the first time one of its (first-use) roles starts; never baked. */
  readonly firstUse?: boolean;
  /** License and notice files (relative to the store entry) the install must find. */
  readonly notices?: readonly string[];
  /**
   * Helper executables (relative to the store entry) a command runs from beside itself; the install
   * fails without each one. A program in REQUIRED_COMPANIONS must list them.
   */
  readonly companions?: readonly string[];
  /** The same release for the other architectures (the image itself is x86_64). */
  readonly otherArches?: Readonly<Partial<Record<OtherArch, ArchArtifact>>>;
};

/**
 * Helpers a program's command spawns from its own folder, so the lock must carry them beside it. Codex runs
 * every tool call through `codex-code-mode-host` next to its binary; the GitHub release tarball has only
 * `codex`, so every Cloud Codex tool call failed with "failed to spawn code-mode host
 * /opt/cmux/store/<sha>/codex-code-mode-host: No such file or directory" (2026-11-25). npm's
 * `@openai/codex@<v>-linux-x64` package carries both.
 */
export const REQUIRED_COMPANIONS: Readonly<Partial<Record<ProgramName, readonly string[]>>> = {
  codex: ["codex-code-mode-host"],
};

export const OTHER_ARCHES = ["aarch64"] as const;
export type OtherArch = (typeof OTHER_ARCHES)[number];
export type ArchArtifact = { readonly url: string; readonly sha256: string; readonly size: number; readonly checksumsName?: string };

export type AptRepo = {
  readonly uri: string;
  readonly components: readonly string[];
  readonly packages: Readonly<Record<string, string>>;
};

/**
 * One locked Ubuntu .deb: its pool path (the same on the public archive and on every snapshot), sha256 and size,
 * from the dated snapshot's signed index (apt-debs.ts). The bake fetches the file by content, so an archive that
 * drops a superseded version moves the fetch to the snapshot instead of failing (bake run 43932356313).
 */
export type AptDeb = { readonly path: string; readonly sha256: string; readonly size: number };

export type InputsLock = {
  readonly schema: number;
  readonly image: string;
  readonly base: {
    readonly snapshot: string;
    readonly fingerprint: {
      readonly kernelRelease: string;
      readonly dpkgListSha256: string;
      readonly dpkgPackageCount: number;
      readonly recordedAt: string;
    };
    readonly runtimes: Readonly<Record<string, string>>;
    readonly basePackages: Readonly<Record<string, string>>;
    readonly npmGlobals: { readonly keep: Readonly<Record<string, string>>; readonly strip: readonly string[] };
  };
  readonly apt: {
    readonly ubuntu: AptRepo & {
      readonly snapshot: string;
      readonly suites: readonly string[];
      readonly signedBy: string;
      /** Role -> exact closure installed on first use (relative to the baked set); never baked. */
      readonly firstUse: Readonly<Record<string, Readonly<Record<string, string>>>>;
      /**
       * The exact closure of graduated.json's apt names (graduate.ts), relative to the set baked before them
       * (packages, the agent tools' first-use roles, the base): installed by content in the agents layer, so the
       * graduated step reads no apt index (image roll 46259851140: its live apt update and install hit 542 s).
       */
      readonly graduated?: Readonly<Record<string, string>>;
      /** `name=version` -> its .deb, for every pin in packages, firstUse, graduated and devTree.apt (apt-debs.ts writes it). */
      readonly debs: Readonly<Record<string, AptDeb>>;
    };
    readonly pgdg: AptRepo & { readonly suite: string; readonly keyUrl: string; readonly keySha256: string; readonly keyFingerprint: string };
  };
  readonly programs: readonly LockedProgram[];
  readonly roles: Readonly<Record<string, LockedRole>>;
  readonly tools: { readonly syft: Artifact };
  /** The source tree `bake.ts --dev-tree` bakes in (dev-tree.ts); absent, no bake can add one. */
  readonly devTree?: DevTreeLock;
};

/**
 * The public cmux checkout, its build toolchain and warm caches (dev-tree.ts). The checkout is
 * the bake's own commit; the Rust toolchain comes from the checkout's cmux-tui/rust-toolchain.toml
 * and Zig from its scripts/install-zig-ci.sh, so neither is pinned twice.
 */
export type DevTreeLock = {
  readonly repo: string;
  readonly branch: string;
  readonly dir: string;
  /**
   * The edge's blobless bundle lists, tried in order (RFD 0056 part 3; manaflow-ai/cmux
   * git-mirror-bundle.yml): the rolling creationToken list leo-workspace's tools/edge_bundle.py hands
   * lane mirrors, which also lets the guest's later fetches take newer bundles first, then the
   * one-entry list that serves a first clone. The clone takes the repository's objects from the first
   * list that answers and tops up from the code host; none answering, or absent, is the plain clone.
   */
  readonly bundleLists?: readonly string[];
  readonly submodules: readonly string[];
  /** The packages the build names (bindgen's libclang); `apt` is their exact closure on the baked set. */
  readonly aptRoots: readonly string[];
  readonly apt: Readonly<Record<string, string>>;
  readonly rustupInit: Artifact;
};

export const STORE_ROOT = "/opt/cmux";
export const STORE_DIR = `${STORE_ROOT}/store`;
export const PROFILES_DIR = `${STORE_ROOT}/profiles`;
export const CURRENT_LINK = `${STORE_ROOT}/current`;
export const CURRENT_BIN = `${CURRENT_LINK}/bin`;
/** The generation the bake creates; the updater (cmux host update) adds later ones. */
export const BAKED_GENERATION = 1;

export const DEFAULT_LOCK_PATH = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../../images/cmux-vm/inputs.lock.json");

export class LockError extends Error {
  constructor(readonly problems: readonly string[]) {
    super(`inputs.lock.json is invalid:\n- ${problems.join("\n- ")}`);
  }
}

const SHA256 = /^[0-9a-f]{64}$/;
const COMMIT = /^[0-9a-f]{40}$/;
const EXACT_SEMVER = /^\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?$/;
/** Chrome's four-part version (major.minor.build.patch), as Chrome for Testing names its releases. */
const CHROME_VERSION = /^\d+\.\d+\.\d+\.\d+$/;
/** Debian version: optional epoch, upstream starting with a digit, no operators or spaces. */
const DEBIAN_VERSION = /^(?:\d+:)?\d[A-Za-z0-9.+~-]*$/;
const PACKAGE_NAME = /^[a-z0-9][a-z0-9.+-]+$/;
const NPM_NAME = /^(?:@[a-z0-9][a-z0-9._-]*\/)?[a-z0-9][a-z0-9._-]*$/;
const APT_SNAPSHOT = /^\d{8}T\d{6}Z$/;
const POOL_PATH = /^pool\/(?:main|restricted|universe|multiverse)\/[a-z0-9]+\/[a-z0-9][a-z0-9.+-]*\/[A-Za-z0-9.+~_-]+_(?:amd64|all)\.deb$/;
const RELATIVE_PATH = /^(?!\/)(?!.*(?:^|\/)\.\.(?:\/|$))[A-Za-z0-9._+\/-]+$/;
const COMMAND_NAME = /^[a-z0-9][a-z0-9._-]*$/;

type Rec = Record<string, unknown>;
const isRec = (value: unknown): value is Rec => typeof value === "object" && value !== null && !Array.isArray(value);
const str = (value: unknown): string | null => (typeof value === "string" && value.trim() !== "" ? value : null);

/** True for an exact program version: semver x.y.z (optionally -pre/+build), a date-style x.y.z, or a 40-hex commit. */
export function isExactProgramVersion(version: string): boolean {
  return EXACT_SEMVER.test(version) || CHROME_VERSION.test(version) || COMMIT.test(version);
}

/** True for an exact Debian version string (no `>=`, `*`, spaces, or `latest`). */
export function isExactDebianVersion(version: string): boolean {
  return DEBIAN_VERSION.test(version);
}

function checkArtifact(where: string, raw: unknown, problems: string[]): void {
  if (!isRec(raw)) {
    problems.push(`${where}: not an object`);
    return;
  }
  const version = str(raw.version);
  if (!version) problems.push(`${where}.version: missing`);
  else if (!isExactProgramVersion(version)) problems.push(`${where}.version: ${JSON.stringify(version)} is not an exact version (ranges, tags and "latest" are refused)`);
  const url = str(raw.url);
  if (!url || !url.startsWith("https://")) problems.push(`${where}.url: must be an https:// URL`);
  else if (/\/latest\//.test(url)) problems.push(`${where}.url: a "latest" URL floats; pin a versioned URL`);
  const sha = raw.sha256;
  if (typeof sha !== "string" || !SHA256.test(sha)) problems.push(`${where}.sha256: missing or not 64 lowercase hex`);
  const size = raw.size;
  if (typeof size !== "number" || !Number.isInteger(size) || size <= 0) problems.push(`${where}.size: missing or not a positive integer`);
}

function checkProgram(index: number, raw: unknown, seen: Set<string>, problems: string[]): void {
  const where = `programs[${index}]`;
  checkArtifact(where, raw, problems);
  if (!isRec(raw)) return;
  const name = str(raw.name);
  if (!name) {
    problems.push(`${where}.name: missing`);
  } else if (![...KNOWN_PROGRAMS, ...OPTIONAL_PROGRAMS].includes(name as ProgramName)) {
    problems.push(`${where}.name: unknown program ${JSON.stringify(name)} (known: ${[...KNOWN_PROGRAMS, ...OPTIONAL_PROGRAMS].join(", ")})`);
  } else if (seen.has(name)) {
    problems.push(`${where}.name: duplicate ${name}`);
  } else {
    seen.add(name);
  }
  const format = raw.format;
  if (!(PROGRAM_FORMATS as readonly unknown[]).includes(format)) problems.push(`${where}.format: must be one of ${PROGRAM_FORMATS.join(", ")}`);
  if (format === "raw") {
    const fileName = str(raw.fileName);
    if (!fileName || !COMMAND_NAME.test(fileName)) problems.push(`${where}.fileName: a raw download needs a plain file name`);
  }
  if (!isRec(raw.bin) || Object.keys(raw.bin).length === 0) {
    problems.push(`${where}.bin: needs at least one command`);
  } else {
    for (const [command, target] of Object.entries(raw.bin)) {
      if (!COMMAND_NAME.test(command)) problems.push(`${where}.bin: bad command name ${JSON.stringify(command)}`);
      if (typeof target !== "string" || !RELATIVE_PATH.test(target)) problems.push(`${where}.bin.${command}: must be a relative path inside the store entry`);
    }
  }
  if (!Array.isArray(raw.versionArgs) || raw.versionArgs.some((arg) => typeof arg !== "string")) problems.push(`${where}.versionArgs: must be an array of strings`);
  if (raw.expect !== undefined && !str(raw.expect)) problems.push(`${where}.expect: must be a non-empty string when present`);
  if (raw.checksumsUrl !== undefined && (!str(raw.checksumsUrl)?.startsWith("https://") || !str(raw.checksumsName))) {
    problems.push(`${where}.checksumsUrl: needs an https URL and checksumsName`);
  }
  checkProgramRoles(where, raw.roles, problems);
  if (raw.firstUse !== undefined && typeof raw.firstUse !== "boolean") problems.push(`${where}.firstUse: must be a boolean`);
  checkNotices(where, raw.notices, problems);
  checkCompanions(where, name, raw.bin, raw.companions, problems);
  checkOtherArches(where, raw.otherArches, problems);
  if (name === "chrome-for-testing" && typeof raw.version === "string") {
    const expected = chromeForTestingShape(raw.version).url;
    if (raw.url !== expected) problems.push(`${where}.url: must be ${expected}`);
  }
  if (name === "cmux-rd" && typeof raw.version === "string") {
    const shape = cmuxRdReleaseShape(raw.version);
    if (raw.url !== shape.url) problems.push(`${where}.url: must be ${shape.url}`);
    if (raw.checksumsUrl !== shape.checksumsUrl || raw.checksumsName !== shape.checksumsName) problems.push(`${where}.checksumsUrl: must be ${shape.checksumsUrl} naming ${shape.checksumsName}`);
    if (!Array.isArray(raw.roles) || !raw.roles.includes("desktop")) problems.push(`${where}.roles: cmux-rd is in the desktop role`);
    if (raw.firstUse === true) problems.push(`${where}.firstUse: cmux-rd is baked (its socket unit starts it on the first desktop connection)`);
  }
  if (raw.pendingRelease !== undefined) {
    if (name !== "cmux-rd") problems.push(`${where}.pendingRelease: only cmux-rd has a pending release`);
    else if (typeof raw.pendingRelease !== "string" || !/^\d+\.\d+\.\d+$/.test(raw.pendingRelease)) problems.push(`${where}.pendingRelease: must be a version X.Y.Z`);
  }
}

function checkNotices(where: string, raw: unknown, problems: string[]): void {
  if (raw === undefined) return;
  if (!Array.isArray(raw) || raw.length === 0) {
    problems.push(`${where}.notices: must be a non-empty array of paths`);
    return;
  }
  for (const notice of raw) if (typeof notice !== "string" || !RELATIVE_PATH.test(notice)) problems.push(`${where}.notices: ${JSON.stringify(notice)} must be a relative path inside the store entry`);
}

function checkCompanions(where: string, name: string | null | undefined, bin: unknown, raw: unknown, problems: string[]): void {
  if (raw !== undefined && (!Array.isArray(raw) || raw.length === 0 || raw.some((c) => typeof c !== "string" || !RELATIVE_PATH.test(c)))) {
    problems.push(`${where}.companions: must be a non-empty array of relative paths inside the store entry`);
    return;
  }
  const required = name ? REQUIRED_COMPANIONS[name as ProgramName] : undefined;
  if (!required || !isRec(bin)) return;
  const listed = (raw as string[] | undefined) ?? [];
  for (const target of Object.values(bin)) {
    if (typeof target !== "string") continue;
    const dir = target.includes("/") ? target.slice(0, target.lastIndexOf("/") + 1) : "";
    for (const helper of required) {
      if (!listed.includes(`${dir}${helper}`)) problems.push(`${where}.companions: ${name} spawns ${helper} from beside ${target}; list ${dir}${helper} (an archive without it breaks every tool call)`);
    }
  }
}

function checkOtherArches(where: string, raw: unknown, problems: string[]): void {
  if (raw === undefined) return;
  if (!isRec(raw)) {
    problems.push(`${where}.otherArches: must be an object`);
    return;
  }
  for (const [arch, artifact] of Object.entries(raw)) {
    const at = `${where}.otherArches.${arch}`;
    if (!(OTHER_ARCHES as readonly string[]).includes(arch)) {
      problems.push(`${at}: unknown arch`);
      continue;
    }
    if (!isRec(artifact)) {
      problems.push(`${at}: must be an object`);
      continue;
    }
    if (typeof artifact.url !== "string" || !artifact.url.startsWith("https://")) problems.push(`${at}.url: must be an https:// URL`);
    if (typeof artifact.sha256 !== "string" || !SHA256.test(artifact.sha256)) problems.push(`${at}.sha256: missing or not 64 lowercase hex`);
    if (typeof artifact.size !== "number" || !Number.isInteger(artifact.size) || artifact.size <= 0) problems.push(`${at}.size: missing or not a positive integer`);
  }
}

/** A first-use program needs at least one role, and every role it names is a first-use role. */
function checkFirstUsePrograms(programs: unknown, roles: unknown, problems: string[]): void {
  if (!Array.isArray(programs)) return;
  programs.forEach((raw, index) => {
    if (!isRec(raw) || raw.firstUse !== true) return;
    const where = `programs[${index}].firstUse`;
    const named = Array.isArray(raw.roles) ? raw.roles : [];
    if (named.length === 0) problems.push(`${where}: needs at least one role`);
    for (const role of named) {
      const locked = isRec(roles) ? roles[role as string] : undefined;
      if (!isRec(locked) || locked.firstUse !== true) problems.push(`${where}: role ${String(role)} is not a first-use role`);
    }
  });
}

const ENV_NAME = /^[A-Z_][A-Z0-9_]*$/;
const SANDBOX_OFF = ["--no-sandbox", "--disable-setuid-sandbox"] as const;

/** Role env: plain variable names and string values; the sandbox stays on; the browser role throttles background tabs. */
function checkRoleEnv(name: string, raw: unknown, problems: string[]): void {
  const where = `roles.${name}.env`;
  if (raw !== undefined && !isRec(raw)) {
    problems.push(`${where}: must be an object of strings`);
    return;
  }
  const env = (raw ?? {}) as Rec;
  for (const [key, value] of Object.entries(env)) {
    if (!ENV_NAME.test(key)) problems.push(`${where}: bad variable name ${JSON.stringify(key)}`);
    if (typeof value !== "string") {
      problems.push(`${where}.${key}: must be a string`);
      continue;
    }
    for (const flag of SANDBOX_OFF) if (value.includes(flag)) problems.push(`${where}.${key}: ${flag} is refused (the sandbox stays on)`);
  }
  if (name === "browser" && env.CMUX_BROWSER_HOST_BACKGROUND_FULL_RATE !== "0") {
    problems.push(`${where}.CMUX_BROWSER_HOST_BACKGROUND_FULL_RATE: must be "0" (background tabs are throttled, RT8 idle budget)`);
  }
}

function checkProgramRoles(where: string, roles: unknown, problems: string[]): void {
  if (roles === undefined) return;
  if (!Array.isArray(roles)) {
    problems.push(`${where}.roles: must be an array of role names`);
    return;
  }
  for (const role of roles) {
    if (!(KNOWN_ROLES as readonly unknown[]).includes(role)) problems.push(`${where}.roles: unknown role ${JSON.stringify(role)}`);
  }
}

function checkDebianPackages(where: string, raw: unknown, problems: string[]): void {
  if (!isRec(raw) || Object.keys(raw).length === 0) {
    problems.push(`${where}: needs at least one package`);
    return;
  }
  for (const [name, version] of Object.entries(raw)) {
    if (!PACKAGE_NAME.test(name)) problems.push(`${where}: bad package name ${JSON.stringify(name)}`);
    if (typeof version !== "string" || !isExactDebianVersion(version)) {
      problems.push(`${where}.${name}: ${JSON.stringify(version)} is not an exact version`);
    }
  }
}

function checkBase(raw: unknown, problems: string[]): void {
  if (!isRec(raw)) {
    problems.push("base: missing");
    return;
  }
  if (!str(raw.snapshot)) problems.push("base.snapshot: missing");
  const fp = raw.fingerprint;
  if (!isRec(fp)) {
    problems.push("base.fingerprint: missing");
  } else {
    if (!str(fp.kernelRelease)) problems.push("base.fingerprint.kernelRelease: missing");
    if (typeof fp.dpkgListSha256 !== "string" || !SHA256.test(fp.dpkgListSha256)) problems.push("base.fingerprint.dpkgListSha256: missing or not 64 lowercase hex");
    if (typeof fp.dpkgPackageCount !== "number" || fp.dpkgPackageCount <= 0) problems.push("base.fingerprint.dpkgPackageCount: missing");
  }
  if (!isRec(raw.runtimes)) problems.push("base.runtimes: missing");
  checkDebianPackages("base.basePackages", raw.basePackages, problems);
  const npm = raw.npmGlobals;
  if (!isRec(npm) || !isRec(npm.keep) || !Array.isArray(npm.strip)) {
    problems.push("base.npmGlobals: needs keep (name -> exact version) and strip (names)");
    return;
  }
  for (const [name, version] of Object.entries(npm.keep)) {
    if (!NPM_NAME.test(name)) problems.push(`base.npmGlobals.keep: bad name ${JSON.stringify(name)}`);
    if (typeof version !== "string" || !EXACT_SEMVER.test(version)) problems.push(`base.npmGlobals.keep.${name}: not an exact version`);
  }
  for (const name of npm.strip) {
    if (typeof name !== "string" || !NPM_NAME.test(name)) problems.push(`base.npmGlobals.strip: bad name ${JSON.stringify(name)}`);
  }
}

function checkApt(raw: unknown, problems: string[]): void {
  if (!isRec(raw) || !isRec(raw.ubuntu) || !isRec(raw.pgdg)) {
    problems.push("apt: needs ubuntu and pgdg");
    return;
  }
  const ubuntu = raw.ubuntu;
  const snapshot = str(ubuntu.snapshot);
  if (!snapshot || !APT_SNAPSHOT.test(snapshot)) problems.push("apt.ubuntu.snapshot: must be a snapshot timestamp like 20261001T000000Z");
  const uri = str(ubuntu.uri);
  if (!uri || !snapshot || !uri.startsWith("https://snapshot.ubuntu.com/") || !uri.includes(`/${snapshot}/`)) {
    problems.push("apt.ubuntu.uri: must be the snapshot.ubuntu.com URL of apt.ubuntu.snapshot");
  }
  if (!Array.isArray(ubuntu.suites) || ubuntu.suites.length === 0) problems.push("apt.ubuntu.suites: missing");
  checkDebianPackages("apt.ubuntu.packages", ubuntu.packages, problems);
  checkFirstUse(ubuntu.firstUse, isRec(ubuntu.packages) ? ubuntu.packages : {}, problems);
  if (ubuntu.graduated !== undefined) {
    checkDebianPackages("apt.ubuntu.graduated", ubuntu.graduated, problems);
    const baked = isRec(ubuntu.packages) ? ubuntu.packages : {};
    if (isRec(ubuntu.graduated)) for (const name of Object.keys(ubuntu.graduated)) if (name in baked) problems.push(`apt.ubuntu.graduated: ${name} is also baked in apt.ubuntu.packages`);
  }
  const pgdg = raw.pgdg;
  if (!str(pgdg.uri)?.startsWith("https://")) problems.push("apt.pgdg.uri: must be https");
  if (typeof pgdg.keySha256 !== "string" || !SHA256.test(pgdg.keySha256)) problems.push("apt.pgdg.keySha256: missing or not 64 lowercase hex");
  if (typeof pgdg.keyFingerprint !== "string" || !/^[0-9A-F]{40}$/.test(pgdg.keyFingerprint)) problems.push("apt.pgdg.keyFingerprint: missing");
  checkDebianPackages("apt.pgdg.packages", pgdg.packages, problems);
}

function checkFirstUse(raw: unknown, baked: Rec, problems: string[]): void {
  if (!isRec(raw)) {
    problems.push("apt.ubuntu.firstUse: needs role -> package closure");
    return;
  }
  for (const [role, closure] of Object.entries(raw)) {
    const where = `apt.ubuntu.firstUse.${role}`;
    checkDebianPackages(where, closure, problems);
    if (!isRec(closure)) continue;
    for (const name of Object.keys(closure)) if (name in baked) problems.push(`${where}: ${name} is also baked in apt.ubuntu.packages`);
  }
}

function checkRole(name: string, raw: unknown, apt: Rec, problems: string[]): void {
  const where = `roles.${name}`;
  if (!(KNOWN_ROLES as readonly string[]).includes(name)) problems.push(`${where}: unknown role`);
  if (!isRec(raw)) {
    problems.push(`${where}: not an object`);
    return;
  }
  if (raw.default !== "on" && raw.default !== "off") problems.push(`${where}.default: must be "on" or "off"`);
  if (raw.firstUse !== undefined && typeof raw.firstUse !== "boolean") problems.push(`${where}.firstUse: must be a boolean`);
  checkRoleEnv(name, raw.env, problems);
  const firstUse = isRec(apt.firstUse) ? apt.firstUse[name] : undefined;
  if (raw.firstUse === true && !isRec(firstUse)) {
    problems.push(`${where}: firstUse needs apt.ubuntu.firstUse.${name}`);
    return;
  }
  const source = raw.firstUse === true ? (firstUse as Rec) : isRec(apt.packages) ? apt.packages : {};
  const sourceName = raw.firstUse === true ? `apt.ubuntu.firstUse.${name}` : "apt.ubuntu.packages";
  if (!Array.isArray(raw.apt) || raw.apt.length === 0) {
    problems.push(`${where}.apt: needs at least one package`);
    return;
  }
  for (const pkg of raw.apt) if (typeof pkg !== "string" || !(pkg in source)) problems.push(`${where}.apt: ${JSON.stringify(pkg)} is not in ${sourceName}`);
}

function checkRoles(raw: unknown, apt: unknown, problems: string[]): void {
  if (!isRec(raw)) {
    problems.push("roles: missing");
    return;
  }
  const ubuntu = isRec(apt) && isRec(apt.ubuntu) ? apt.ubuntu : {};
  for (const [name, role] of Object.entries(raw)) checkRole(name, role, ubuntu, problems);
}

function checkDevTree(raw: unknown, apt: unknown, problems: string[]): void {
  if (!isRec(raw)) {
    problems.push("devTree: not an object");
    return;
  }
  // Every name another part of the lock installs: the tree's closure must not overlap them.
  const ubuntu = isRec(apt) && isRec(apt.ubuntu) ? apt.ubuntu : {};
  const firstUse = isRec(ubuntu.firstUse) ? Object.values(ubuntu.firstUse).filter(isRec) : [];
  const taken = new Set([...Object.keys(isRec(ubuntu.packages) ? ubuntu.packages : {}), ...firstUse.flatMap((closure) => Object.keys(closure))]);
  const repo = str(raw.repo);
  // Public https only: the image holds no credential, and a clone fetches later without one.
  if (!repo || !/^https:\/\/github\.com\/[\w.-]+\/[\w.-]+\.git$/.test(repo)) problems.push("devTree.repo: must be a public https://github.com/<owner>/<repo>.git URL");
  if (!str(raw.branch) || !/^[\w./-]+$/.test(String(raw.branch))) problems.push("devTree.branch: missing or not a branch name");
  if (!str(raw.dir) || !/^\/home\/cmux\/[\w.-]+$/.test(String(raw.dir))) problems.push("devTree.dir: must be a directory directly under /home/cmux");
  if (raw.bundleLists !== undefined && !(Array.isArray(raw.bundleLists) && raw.bundleLists.every((url) => typeof url === "string" && /^https:\/\/[\w.-]+\/[\w./-]+\.list$/.test(url)))) problems.push("devTree.bundleLists: must be a list of https URLs of .list files");
  for (const key of ["submodules", "aptRoots"] as const) {
    const list = raw[key];
    if (!Array.isArray(list) || !list.every((item) => typeof item === "string" && RELATIVE_PATH.test(item))) problems.push(`devTree.${key}: needs a list of names`);
  }
  checkDebianPackages("devTree.apt", raw.apt, problems);
  if (isRec(raw.apt)) {
    for (const name of Object.keys(raw.apt)) if (taken.has(name)) problems.push(`devTree.apt: ${name} is also in apt.ubuntu.packages or a first-use closure`);
    if (Array.isArray(raw.aptRoots)) for (const root of raw.aptRoots) if (typeof root === "string" && !(root in raw.apt)) problems.push(`devTree.aptRoots: ${root} is not in devTree.apt`);
  }
  checkArtifact("devTree.rustupInit", raw.rustupInit, problems);
}

/** Every Ubuntu pin the bake or a first-use install fetches: `name=version` from packages, the first-use closures, the graduated closure and devTree.apt. */
export function ubuntuPins(apt: unknown, devTree: unknown): string[] {
  const ubuntu = isRec(apt) && isRec(apt.ubuntu) ? apt.ubuntu : {};
  const sets = [ubuntu.packages, ...(isRec(ubuntu.firstUse) ? Object.values(ubuntu.firstUse) : []), ubuntu.graduated, isRec(devTree) ? devTree.apt : undefined];
  const pins = new Set<string>();
  for (const set of sets) if (isRec(set)) for (const [name, version] of Object.entries(set)) pins.add(`${name}=${String(version)}`);
  return [...pins].sort();
}

/** The start of the .deb file name a pin's pool path must have: name, then the version without its epoch. */
function debFilePrefix(pin: string): string {
  const at = pin.indexOf("=");
  return `${pin.slice(0, at)}_${pin.slice(at + 1).replace(/^\d+:/, "")}_`;
}

/** apt.ubuntu.debs has exactly one well-formed .deb per pin: a pin with none would make the bake read a live index again. */
function checkAptDebs(apt: unknown, devTree: unknown, problems: string[]): void {
  const debs = isRec(apt) && isRec(apt.ubuntu) ? apt.ubuntu.debs : undefined;
  if (!isRec(debs)) {
    problems.push("apt.ubuntu.debs: missing (run images/cmux-vm/apt-debs.ts)");
    return;
  }
  const pins = ubuntuPins(apt, devTree);
  for (const pin of pins) {
    const deb = debs[pin];
    const where = `apt.ubuntu.debs[${pin}]`;
    if (!isRec(deb)) {
      problems.push(`${where}: missing (run images/cmux-vm/apt-debs.ts)`);
      continue;
    }
    const file = typeof deb.path === "string" ? deb.path.slice(deb.path.lastIndexOf("/") + 1) : "";
    if (typeof deb.path !== "string" || !POOL_PATH.test(deb.path) || !file.startsWith(debFilePrefix(pin))) problems.push(`${where}.path: must be the pool path of this exact version`);
    if (typeof deb.sha256 !== "string" || !SHA256.test(deb.sha256)) problems.push(`${where}.sha256: missing or not 64 lowercase hex`);
    if (typeof deb.size !== "number" || !Number.isInteger(deb.size) || deb.size <= 0) problems.push(`${where}.size: must be a positive integer`);
  }
  const wanted = new Set(pins);
  for (const pin of Object.keys(debs)) if (!wanted.has(pin)) problems.push(`apt.ubuntu.debs[${pin}]: no package pins this version`);
}

/** Validates a parsed lock. Throws LockError listing every problem; returns the typed lock. */
export function validateInputsLock(raw: unknown): InputsLock {
  const problems: string[] = [];
  if (!isRec(raw)) throw new LockError(["the lock is not a JSON object"]);
  if (raw.schema !== LOCK_SCHEMA) problems.push(`schema: expected ${LOCK_SCHEMA}`);
  if (!str(raw.image)) problems.push("image: missing");
  checkBase(raw.base, problems);
  checkApt(raw.apt, problems);
  const seen = new Set<string>();
  if (!Array.isArray(raw.programs)) problems.push("programs: missing");
  else raw.programs.forEach((program, index) => checkProgram(index, program, seen, problems));
  for (const name of KNOWN_PROGRAMS) {
    if (Array.isArray(raw.programs) && !seen.has(name)) problems.push(`programs: ${name} is missing`);
  }
  checkRoles(raw.roles, raw.apt, problems);
  checkFirstUsePrograms(raw.programs, raw.roles, problems);
  if (!isRec(raw.tools)) problems.push("tools: missing");
  else checkArtifact("tools.syft", raw.tools.syft, problems);
  if (raw.devTree !== undefined) checkDevTree(raw.devTree, raw.apt, problems);
  checkAptDebs(raw.apt, raw.devTree, problems);
  if (problems.length > 0) throw new LockError(problems);
  return raw as unknown as InputsLock;
}

export function parseInputsLock(text: string): InputsLock {
  let raw: unknown;
  try {
    raw = JSON.parse(text);
  } catch (error) {
    throw new LockError([`not valid JSON: ${String(error)}`]);
  }
  return validateInputsLock(raw);
}

export function readInputsLock(file = DEFAULT_LOCK_PATH): InputsLock {
  return parseInputsLock(readFileSync(file, "utf8"));
}

export const ROLES_MANIFEST_PATH = "/etc/cmux/roles.json";

/** A first-use program as roles.json lists it: what the installer downloads, checks and unpacks into the store. */
export type RoleProgram = Pick<LockedProgram, "name" | "version" | "url" | "sha256" | "size" | "format" | "bin" | "fileName" | "checksumsUrl" | "checksumsName" | "notices" | "companions" | "otherArches"> & { readonly storeEntry: string };

export type RoleManifestEntry = {
  readonly default: "on" | "off";
  readonly firstUse: boolean;
  readonly apt: readonly string[];
  /** Role env plus, for the browser role, CMUX_BROWSER_HOST_CHROMIUM at its store path. */
  readonly env: Readonly<Record<string, string>>;
  readonly programs: readonly RoleProgram[];
};

export type RolesManifest = {
  readonly schema: 1;
  /** The dated snapshot every first-use install reads (apt sources point at the live archive after the bake). */
  readonly aptSnapshot: string;
  /** The snapshot's deb822 source (suites, components, keyring) for first-use installs. */
  readonly aptSources: string;
  readonly roles: Readonly<Record<string, RoleManifestEntry>>;
  readonly firstUse: Readonly<Record<string, Readonly<Record<string, string>>>>;
  /** The .deb of every first-use pin (`name=version`), fetched by content (aptDebFetchCommand). */
  readonly debs: Readonly<Record<string, AptDeb>>;
};

/** Programs the bake installs into the store and links into the profile (first-use programs are not). */
export function bakedPrograms(lock: InputsLock): LockedProgram[] {
  return lock.programs.filter((p) => p.firstUse !== true);
}

/** The roles file the bake writes for `cmux host` (which starts roles and installs first-use closures and programs). */
export function rolesManifest(lock: InputsLock): RolesManifest {
  const roles: Record<string, RoleManifestEntry> = {};
  for (const [name, role] of Object.entries(lock.roles)) {
    const programs: RoleProgram[] = lock.programs
      .filter((p) => p.firstUse === true && (p.roles ?? []).includes(name as RoleName))
      .map((p) => ({
        name: p.name,
        version: p.version,
        url: p.url,
        sha256: p.sha256,
        size: p.size,
        format: p.format,
        bin: p.bin,
        ...(p.fileName ? { fileName: p.fileName } : {}),
        ...(p.checksumsUrl ? { checksumsUrl: p.checksumsUrl, checksumsName: p.checksumsName } : {}),
        ...(p.notices ? { notices: p.notices } : {}),
        ...(p.companions ? { companions: p.companions } : {}),
        ...(p.otherArches ? { otherArches: p.otherArches } : {}),
        storeEntry: storeEntry(p.sha256),
      }));
    const env: Record<string, string> = { ...(role.env ?? {}) };
    const chrome = programs.find((p) => p.name === "chrome-for-testing");
    if (name === "browser" && chrome) env.CMUX_BROWSER_HOST_CHROMIUM = `${chrome.storeEntry}/${chrome.bin.chrome}`;
    roles[name] = { default: role.default, firstUse: role.firstUse === true, apt: role.apt, env, programs };
  }
  const firstUsePins = new Set(Object.values(lock.apt.ubuntu.firstUse).flatMap((closure) => aptPins(closure)));
  const debs = Object.fromEntries([...firstUsePins].sort().map((pin) => [pin, lock.apt.ubuntu.debs[pin]]));
  return { schema: 1, aptSnapshot: lock.apt.ubuntu.uri, aptSources: ubuntuSourcesFile(lock.apt.ubuntu), roles, firstUse: lock.apt.ubuntu.firstUse, debs };
}

/**
 * The lock entry shape for a Chrome for Testing linux64 release (D-A1 interim browser engine,
 * x86_64 only). sha256 and size are ours, from the downloaded file; Google publishes MD5 and
 * CRC32C (x-goog-hash) for it, recorded in `source`.
 */
export function chromeForTestingShape(version: string) {
  return {
    name: "chrome-for-testing" as const,
    version,
    url: `https://storage.googleapis.com/chrome-for-testing-public/${version}/linux64/chrome-linux64.zip`,
    format: "zip" as const,
    bin: { chrome: "chrome-linux64/chrome" },
    versionArgs: ["--version"],
    expect: `Google Chrome for Testing ${version}`,
    roles: ["browser" as const],
  };
}

export type CuaArch = "x86_64" | "arm64";

/**
 * The lock entry shape for a cmux-cua Linux release (contract from the CI
 * lead: cmux-cua-<V>-linux-<arch>.tar.gz holds cmux-cua-<V>-linux-<arch>/ with
 * the binary and LICENSE). sha256 and size are added only from the published
 * release; this shape never invents them.
 */
export function cmuxCuaReleaseShape(version: string, arch: CuaArch) {
  const dir = `cmux-cua-${version}-linux-${arch}`;
  return {
    name: "cmux-cua" as const,
    version,
    url: `https://github.com/manaflow-ai/cmux-cua/releases/download/cmux-cua-v${version}/${dir}.tar.gz`,
    format: "tar.gz" as const,
    bin: { "cmux-cua": `${dir}/cmux-cua` },
    versionArgs: ["--version"],
    expect: version,
    roles: ["cua" as const],
  };
}

/** The release of the `cmux.rd/1` Linux host (cmux-tui/crates/cmux-rd-host) the image pins: tag `cmux-rd-v<V>` on manaflow-ai/cmux. */
export const CMUX_RD_TARGET = "x86_64-unknown-linux-gnu";

/**
 * The lock entry shape for a cmux-rd Linux release, as cmux-tui/crates/cmux-rd-host/scripts/release.py
 * packs it: cmux-rd-<V>-x86_64-unknown-linux-gnu.tar.gz holds bin/cmux-rd, LICENSE (GPL-3.0-or-later)
 * and THIRD_PARTY_LICENSES.md at the archive root, beside the release's checksums.txt. Role desktop,
 * baked (agent-tools.ts rdUnit starts it). `cmux-rd` has no --version, so the smoke only checks it is
 * executable. sha256 and size are added only from the published release.
 */
export function cmuxRdReleaseShape(version: string) {
  const archive = `cmux-rd-${version}-${CMUX_RD_TARGET}.tar.gz`;
  const base = `https://github.com/manaflow-ai/cmux/releases/download/cmux-rd-v${version}`;
  return {
    name: "cmux-rd" as const,
    version,
    url: `${base}/${archive}`,
    format: "tar.gz" as const,
    bin: { "cmux-rd": "bin/cmux-rd" },
    versionArgs: [] as string[],
    checksumsUrl: `${base}/checksums.txt`,
    checksumsName: archive,
    notices: ["LICENSE", "THIRD_PARTY_LICENSES.md"],
    roles: ["desktop" as const],
  };
}

/** POSIX single-quote a value for a shell command. */
export function sq(value: string): string {
  return `'${value.replace(/'/g, `'\\''`)}'`;
}

// RFD 0056 part 3: every pinned release file is copied to the edge bucket under its sha256
// (scripts/ci/pinned_files_mirror.py, .github/workflows/pinned-files-mirror.yml). GitHub release downloads ran at about
// 100 KB/s into the builder on 2026-11-23 (rolls 45109809346, 45113664312, 45126299464). A fetch tries the edge copy first
// and falls back to the origin URL; the caller's sha256 check is unchanged, so a wrong or missing edge copy never lands.
// CMUX_PINNED_MIRROR="" on the guest turns the edge off.
export const PINNED_MIRROR = "https://ci-cache-next.cmux.com/v1/any/pinned";

/** Download a pinned file to `dest`: whole file kept, partial one continued, edge copy by sha256 first, origin after. */
export function pinnedFetchCommand(dest: string, sha256: string, size: number, url: string): string {
  const edge = `{ test -n "\${CMUX_PINNED_MIRROR-x}" && curl -fsL --connect-timeout 5 --retry 2 -C - -o ${dest} "\${CMUX_PINNED_MIRROR:-${PINNED_MIRROR}}/${sha256}"; }`;
  return `{ test "$(stat -c %s ${dest} 2>/dev/null)" = ${size} || ${edge} || curl -fsSL --retry 3 -C - -o ${dest} ${sq(url)}; }`;
}

export function storeEntry(sha256: string): string {
  if (!SHA256.test(sha256)) throw new Error(`store key ${sha256} is not a sha256`);
  return `${STORE_DIR}/${sha256}`;
}

/** What an install needs from a lock program or a roles.json first-use program. */
export type InstallableProgram = Pick<LockedProgram, "name" | "version" | "url" | "sha256" | "size" | "format" | "bin" | "fileName" | "checksumsUrl" | "checksumsName" | "notices" | "companions">;

/**
 * Download, verify (sha256 and size) and unpack one program into its immutable store entry. The download resumes:
 * a run the guest's 5-minute exec cap stopped (status 124) leaves its partial file in /tmp/cmux-dl, and the next run
 * continues it (`curl -C -`) or skips it once it is whole; a whole file whose sha256 is wrong is removed, so the next
 * run starts over. installStoreProgram runs the command again.
 */
/**
 * Executables a program spawns from the folder of its own binary, by command. The install refuses
 * a store entry without them, so an asset that ships the binary alone fails the bake instead of
 * every chat. Codex 0.160 runs every tool through codex-code-mode-host next to codex (codex-rs
 * install-context code_mode_host_program); its plain release tarball carries only codex, so the
 * lock pins the codex-package tarball that has both.
 */
export const SPAWNED_SIBLINGS: Readonly<Partial<Record<ProgramName, Readonly<Record<string, readonly string[]>>>>> = {
  codex: { codex: ["codex-code-mode-host"] },
};

/** The spawned siblings of a program, as paths inside its store entry. */
export function siblingPaths(program: Pick<LockedProgram, "name" | "bin">): string[] {
  const byCommand = SPAWNED_SIBLINGS[program.name] ?? {};
  return Object.entries(byCommand).flatMap(([command, siblings]) => {
    const target = program.bin[command];
    if (target === undefined) throw new Error(`${program.name}: no bin.${command} to find ${siblings.join(", ")} next to`);
    const dir = path.posix.dirname(target);
    return siblings.map((sibling) => (dir === "." ? sibling : `${dir}/${sibling}`));
  });
}

export function programInstallCommand(program: InstallableProgram): string {
  const entry = storeEntry(program.sha256);
  const dl = `/tmp/cmux-dl/${program.sha256}`;
  const stage = `${entry}.partial`;
  const unpack = {
    raw: `install -m 0755 ${dl} ${stage}/${program.fileName}`,
    "tar.gz": `tar -xzf ${dl} -C ${stage} --no-same-owner`,
    zip: `unzip -q ${dl} -d ${stage}`,
    npm: `npm install -g --prefix ${stage} --no-audit --no-fund --no-update-notifier ${dl}.tgz >/tmp/cmux-dl/${program.name}-npm.log 2>&1 || { tail -30 /tmp/cmux-dl/${program.name}-npm.log; exit 1; }`,
  }[program.format];
  const checksums = program.checksumsUrl
    ? `curl -fsSL --retry 3 -o ${dl}.sums ${sq(program.checksumsUrl)} && grep -qx ${sq(`${program.sha256}  ${program.checksumsName}`)} ${dl}.sums && `
    : "";
  return [
    `mkdir -p /tmp/cmux-dl ${STORE_DIR}`,
    `rm -rf ${stage} && mkdir -p ${stage}`,
    pinnedFetchCommand(dl, program.sha256, program.size, program.url),
    `${checksums}{ printf '%s  %s\\n' ${program.sha256} ${dl} | sha256sum -c --quiet - || { rm -f ${dl}; false; }; }`,
    `test "$(stat -c %s ${dl})" = ${program.size}`,
    program.format === "npm" ? `mv ${dl} ${dl}.tgz` : "true",
    unpack,
    ...Object.values(program.bin).map((target) => `test -x ${stage}/${target}`),
    ...siblingPaths(program).map((sibling) => `test -x ${stage}/${sibling}`),
    ...(program.notices ?? []).map((notice) => `test -s ${stage}/${notice}`),
    ...(program.companions ?? []).map((helper) => `test -x ${stage}/${helper}`),
    `chmod -R a-w ${stage}`,
    `rm -rf ${entry} && mv ${stage} ${entry}`,
    `rm -f ${dl} ${dl}.tgz ${dl}.sums`,
    `echo store ${program.name} ${program.version} $(du -sb ${entry} | cut -f1)`,
  ].join(" && ");
}

/** Every command in the baked profile: name -> absolute target inside the store. */
export function profileLinks(lock: InputsLock): Array<{ command: string; target: string }> {
  const links: Array<{ command: string; target: string }> = [];
  const seen = new Set<string>();
  for (const program of bakedPrograms(lock)) {
    for (const [command, relative] of Object.entries(program.bin)) {
      if (seen.has(command)) throw new Error(`two programs provide ${command}`);
      seen.add(command);
      links.push({ command, target: `${storeEntry(program.sha256)}/${relative}` });
    }
  }
  return links.sort((a, b) => a.command.localeCompare(b.command));
}

/** Build profile generation 1 and point `current` at it with one rename. */
export function profileCommand(lock: InputsLock): string {
  const profile = `${PROFILES_DIR}/${BAKED_GENERATION}`;
  return [
    `rm -rf ${profile} && mkdir -p ${profile}/bin`,
    ...profileLinks(lock).map(({ command, target }) => `ln -s ${target} ${profile}/bin/${command}`),
    `ln -sfn profiles/${BAKED_GENERATION} ${STORE_ROOT}/.current-new && mv -T ${STORE_ROOT}/.current-new ${CURRENT_LINK}`,
    `ls ${CURRENT_BIN}`,
  ].join(" && ");
}

/** The public archive: fast, but it serves only the current version of each package. */
export const UBUNTU_ARCHIVE = "http://archive.ubuntu.com/ubuntu/";

/** `name=version` pins of a package set, sorted. */
export function aptPins(packages: Readonly<Record<string, string>>): string[] {
  return Object.entries(packages).map(([name, version]) => `${name}=${version}`).sort();
}

/** Where a pin's .deb lands in `dir`: its pool file name. */
export function aptDebFile(dir: string, deb: AptDeb): string {
  return `${dir}/${deb.path.slice(deb.path.lastIndexOf("/") + 1)}`;
}

function lockedDeb(debs: Readonly<Record<string, AptDeb>>, pin: string): AptDeb {
  const deb = debs[pin];
  if (!deb) throw new Error(`apt.ubuntu.debs has no .deb for ${pin}`);
  return deb;
}

/** How a .deb fetch bounds a mirror and its step (aptDebFetchCommand); tests shrink these. */
export interface AptDebFetchBounds {
  /** Seconds curl waits for a mirror's TCP connect. */
  connectSec: number;
  /** Seconds a transfer may run under 4 KB/s (no bytes counts) before curl gives up on that mirror (exit 28). */
  stallSec: number;
  /** Seconds the whole step may spend before it stops itself, under the guest's 300 s exec cap. */
  budgetSec: number;
}

export const APT_DEB_FETCH_BOUNDS: AptDebFetchBounds = { connectSec: 10, stallSec: 15, budgetSec: 240 };

/**
 * Fetch locked .debs into `dir` by content: each from the public archive or the dated snapshot (`snapshotUri`, which
 * serves every version of its date), kept only when its size and sha256 are the lock's. Which mirror answers changes
 * nothing in the image; a version the archive dropped only costs the slower mirror. Safe to re-run: a file already in
 * `dir` with the locked sha256 is kept. POSIX sh: the browser role's phases run under dash.
 *
 * A stalled mirror costs one bounded try, once per image build, not the step (image rolls 46240902473, 46242423982,
 * 2026-11-29: apt-ubuntu-download-1-of-5, 13 debs and 2.2 MB, ran into the 300 s exec cap three times with no output):
 * - curl gets `connectSec` to connect and gives up after `stallSec` under 4 KB/s, with no curl `--retry`
 *   (`--retry 2 --speed-time 60` cost about 180 s per URL on a mirror that connects and then stalls).
 * - A mirror that fails on the network (curl 6, 7, 18, 28, 35, 52, 55, 56; a 404 is 22 and stays per file) leaves
 *   a marker in `dir/partial/` (clean.py empties it before the snapshot). Every later .deb, batch and try then asks
 *   the other mirror first, and the stalled one only when that fails too.
 * - Two rounds over the mirrors, so a blip on both is retried in the step.
 * - The step stops itself at `budgetSec` and prints its per-URL log (status, remote IP, connect and total time, rate),
 *   so the bake's run again starts from the verified .debs and a red names the host instead of printing nothing.
 *
 * Every .deb is asked of our own edge bucket first, by its sha256 (`PINNED_MIRROR/<sha256>`, the copy
 * scripts/ci/pinned_files_mirror.py keeps for every lock entry, these .debs included), so a bake does not depend on
 * Ubuntu's mirrors answering at all. A missing edge copy (404) falls through per file to the archive and the snapshot;
 * an edge that fails on the network is marked like a mirror and asked last. CMUX_PINNED_MIRROR="" on the guest turns
 * the edge off, CMUX_PINNED_MIRROR=URL points it elsewhere (pinnedFetchCommand reads the same variable).
 */
export function aptDebFetchCommand(debs: Readonly<Record<string, AptDeb>>, pins: readonly string[], snapshotUri: string, dir: string, bounds: AptDebFetchBounds = APT_DEB_FETCH_BOUNDS): string {
  const log = "/tmp/apt-deb-fetch.log";
  const mark = `${dir}/partial/mirror-stalled-`;
  const { connectSec, stallSec, budgetSec } = bounds;
  const fetchDeb = [
    'fetch_deb() { f="$1"; sha="$2"; size="$3"; shift 3;',
    `if printf '%s  %s\\n' "$sha" "$f" | sha256sum -c --quiet - >/dev/null 2>&1; then kept=$((kept+1)); return 0; fi;`,
    // $1 is the archive URL, $2 the snapshot's: a stalled archive (and a snapshot that answers) puts the snapshot first.
    `if [ -e ${sq(`${mark}archive`)} ] && [ ! -e ${sq(`${mark}snapshot`)} ]; then set -- "$2" "$1"; fi;`,
    // Our edge copy by sha256 goes first, or last once it has failed on the network in this build.
    `e=; if [ -n "\${CMUX_PINNED_MIRROR-x}" ]; then e="\${CMUX_PINNED_MIRROR:-${PINNED_MIRROR}}/$sha"; if [ -e ${sq(`${mark}edge`)} ]; then set -- "$@" "$e"; else set -- "$e" "$@"; fi; fi;`,
    'for round in 1 2; do for u in "$@"; do',
    `case "$u" in "$e") m=edge;; ${UBUNTU_ARCHIVE}*) m=archive;; *) m=snapshot;; esac;`,
    `left=$((t0 + ${budgetSec} - $(date +%s))); if [ "$left" -le 2 ]; then return 2; fi;`,
    `mt=$((${connectSec + stallSec} + size / 32768)); if [ "$mt" -gt "$left" ]; then mt=$left; fi;`,
    'rm -f "$f.part"; rc=0;',
    `curl -fsSL --connect-timeout ${connectSec} --speed-limit 4096 --speed-time ${stallSec} --max-time "$mt" -o "$f.part" -w 'apt-deb: %{http_code} %{remote_ip} connect %{time_connect}s total %{time_total}s %{speed_download} B/s %{url_effective}\\n' "$u" >>${log} 2>&1 || rc=$?;`,
    `if [ "$rc" = 0 ] && [ "$(stat -c %s "$f.part")" = "$size" ] && printf '%s  %s\\n' "$sha" "$f.part" | sha256sum -c --quiet - >/dev/null 2>&1; then`,
    'mv -f "$f.part" "$f"; eval "$m=\\$((\\$$m+1))"; return 0; fi;',
    'case "$rc" in 6|7|18|28|35|52|55|56) if [ ! -e "$mark$m" ]; then : >"$mark$m"; echo "apt-deb: the $m stalled or did not answer (curl $rc); later .debs ask the other mirror first" >>' + log + '; fi;; esac;',
    `echo "apt-deb: $u did not serve the locked file (curl $rc)" >>${log}; done; done; rm -f "$f.part"; return 1; }`,
  ].join(" ");
  const snapshot = snapshotUri.endsWith("/") ? snapshotUri : `${snapshotUri}/`;
  const calls = pins.map((pin) => {
    const deb = lockedDeb(debs, pin);
    const urls = [`${UBUNTU_ARCHIVE}${deb.path}`, `${snapshot}${deb.path}`].map(sq).join(" ");
    const stopped = sq(`stopped at the ${budgetSec} s budget before ${pin}; a run again keeps the verified .debs`);
    return `fetch_deb ${sq(aptDebFile(dir, deb))} ${deb.sha256} ${deb.size} ${urls} || { rc=$?; tail -20 ${log}; if [ "$rc" = 2 ]; then echo ${stopped}; else echo ${sq(`no mirror served ${pin} with its locked sha256`)}; fi; exit 1; }`;
  });
  const stalled = `stalled=; for m in edge archive snapshot; do if [ -e "$mark$m" ]; then stalled="$stalled $m"; fi; done`;
  return [
    `mkdir -p ${sq(`${dir}/partial`)}`,
    `kept=0; edge=0; archive=0; snapshot=0; t0=$(date +%s); mark=${sq(mark)}`,
    fetchDeb,
    ...calls,
    stalled,
    `echo "debs ${pins.length}: kept $kept, edge $edge, archive $archive, snapshot $snapshot\${stalled:+, stalled mirror:$stalled}"`,
  ].join("; ");
}

/**
 * Install exactly these pins from their fetched .debs in `dir` with no apt index at all (an empty source list and
 * lists directory): apt resolves only against these files and the installed set, so it cannot download anything,
 * and a closure that needs anything else fails here instead of quietly taking it from a mirror.
 */
export function aptLocalInstallCommand(debs: Readonly<Record<string, AptDeb>>, pins: readonly string[], dir: string, log: string): string {
  const files = pins.map((pin) => sq(aptDebFile(dir, lockedDeb(debs, pin)))).join(" ");
  const empty = "/tmp/cmux-apt-no-index";
  const noIndex = `-o Dir::Etc::sourcelist=/dev/null -o Dir::Etc::sourceparts=${empty}/parts -o Dir::State::Lists=${empty}/lists -o Dir::Cache::pkgcache= -o Dir::Cache::srcpkgcache=`;
  return `rm -rf ${empty} && mkdir -p ${empty}/parts ${empty}/lists/partial && { DEBIAN_FRONTEND=noninteractive apt-get ${noIndex} install -y --no-install-recommends ${files} >${log} 2>&1 || { tail -40 ${log}; exit 1; }; } && rm -rf ${empty}`;
}

export function aptPinArgs(packages: Readonly<Record<string, string>>): string {
  return Object.entries(packages)
    .sort(([a], [b]) => a.localeCompare(b))
    .map(([name, version]) => sq(`${name}=${version}`))
    .join(" ");
}

export function ubuntuSourcesFile(repo: InputsLock["apt"]["ubuntu"]): string {
  return [
    "Types: deb",
    `URIs: ${repo.uri}`,
    `Suites: ${repo.suites.join(" ")}`,
    `Components: ${repo.components.join(" ")}`,
    `Signed-By: ${repo.signedBy}`,
    "",
  ].join("\n");
}

export function pgdgSourcesFile(repo: InputsLock["apt"]["pgdg"], keyPath: string): string {
  return ["Types: deb", `URIs: ${repo.uri}`, `Suites: ${repo.suite}`, `Components: ${repo.components.join(" ")}`, `Signed-By: ${keyPath}`, ""].join("\n");
}

/** `dpkg-query -W -f='${Package}\t${Version}\t${Architecture}\n' | LC_ALL=C sort` output -> name -> version. */
export function parseDpkgList(tsv: string): Map<string, string> {
  const out = new Map<string, string>();
  for (const line of tsv.split("\n")) {
    const [name, version] = line.split("\t");
    if (name && version) out.set(name.split(":")[0], version);
  }
  return out;
}

/** Packages added or changed between two dpkg lists. */
export function dpkgChanges(before: Map<string, string>, after: Map<string, string>): Map<string, string> {
  const changed = new Map<string, string>();
  for (const [name, version] of after) if (before.get(name) !== version) changed.set(name, version);
  return changed;
}

/**
 * Problems when the packages an install added differ from the lock's exact set (extra, missing, or other version).
 * A locked package that `base` (the dpkg list before the install) already has at the locked version is satisfied:
 * apt has nothing to add for it, and the lock keeps it so the bake still installs it if the base drops it.
 */
export function aptClosureProblems(expected: Readonly<Record<string, string>>, added: Map<string, string>, base?: Map<string, string>): string[] {
  const problems: string[] = [];
  for (const [name, version] of added) {
    if (!(name in expected)) problems.push(`apt installed ${name}=${version}, which is not in the lock`);
    else if (expected[name] !== version) problems.push(`apt installed ${name}=${version}, the lock says ${expected[name]}`);
  }
  for (const [name, version] of Object.entries(expected)) {
    if (added.has(name)) continue;
    const had = base?.get(name);
    if (had === version) continue;
    problems.push(had === undefined ? `lock package ${name} was not installed` : `lock package ${name}=${version} was not installed (the base has ${had})`);
  }
  return problems;
}

export type BaseObservation = {
  kernelRelease: string;
  dpkgListSha256: string;
  dpkgPackageCount: number;
  /** The lock's base package names and the versions found on the measured image. */
  readonly basePackages?: Readonly<Record<string, string>>;
  /** Runtime command output, keyed like `base.runtimes`. */
  readonly runtimes?: Readonly<Record<string, string>>;
  /** Global npm packages found before the bake strips anything. */
  readonly npmGlobals?: Readonly<Record<string, string>>;
};

export function fingerprintProblems(lock: InputsLock, observed: BaseObservation): string[] {
  const fp = lock.base.fingerprint;
  const problems: string[] = [];
  if (observed.kernelRelease !== fp.kernelRelease) problems.push(`kernel release ${observed.kernelRelease}, lock ${fp.kernelRelease}`);
  if (observed.dpkgListSha256 !== fp.dpkgListSha256) {
    problems.push(`dpkg list sha256 ${observed.dpkgListSha256} (${observed.dpkgPackageCount} packages), lock ${fp.dpkgListSha256} (${fp.dpkgPackageCount})`);
  }
  return problems;
}

/** Every base value that checkBase validates, including the fingerprint. */
export function baseObservationProblems(lock: InputsLock, observed: BaseObservation): string[] {
  const problems = fingerprintProblems(lock, observed);
  if (observed.basePackages !== undefined) problems.push(...basePackageProblems(lock, new Map(Object.entries(observed.basePackages))));
  if (observed.runtimes !== undefined) {
    for (const [key, expected] of Object.entries(lock.base.runtimes)) {
      const actual = observed.runtimes[key];
      if (!(actual ?? "").startsWith(expected)) problems.push(`base runtime ${key}: lock ${expected}, base ${actual ?? "absent"}`);
    }
  }
  if (observed.npmGlobals !== undefined) problems.push(...npmGlobalProblems(lock, new Map(Object.entries(observed.npmGlobals))));
  return problems;
}

/** Base packages the lock records that the base dpkg list does not carry at that version. */
export function basePackageProblems(lock: InputsLock, baseDpkg: Map<string, string>): string[] {
  return Object.entries(lock.base.basePackages)
    .filter(([name, version]) => baseDpkg.get(name) !== version)
    .map(([name, version]) => `base package ${name}: lock ${version}, base ${baseDpkg.get(name) ?? "absent"}`);
}

/** Base npm globals that are neither kept (at the locked version) nor on the strip list. */
export function npmGlobalProblems(lock: InputsLock, observed: Map<string, string>): string[] {
  const { keep, strip } = lock.base.npmGlobals;
  const problems: string[] = [];
  for (const [name, version] of observed) {
    if (strip.includes(name)) continue;
    if (!(name in keep)) problems.push(`base npm global ${name}@${version} is not in the lock (keep or strip it)`);
    else if (keep[name] !== version) problems.push(`base npm global ${name}@${version}, lock keeps ${keep[name]}`);
  }
  return problems;
}

/** Returns a new lock text with the base fingerprint replaced (the --update-lock path). */
export function withFingerprint(lockText: string, observed: BaseObservation, recordedAt: string): string {
  const raw = JSON.parse(lockText) as { base: { fingerprint: Record<string, unknown> } };
  raw.base.fingerprint = { kernelRelease: observed.kernelRelease, dpkgListSha256: observed.dpkgListSha256, dpkgPackageCount: observed.dpkgPackageCount, recordedAt };
  if (observed.basePackages !== undefined) raw.base.basePackages = { ...raw.base.basePackages, ...observed.basePackages };
  if (observed.runtimes !== undefined) raw.base.runtimes = { ...raw.base.runtimes, ...observed.runtimes };
  if (observed.npmGlobals !== undefined) {
    const keep = { ...raw.base.npmGlobals.keep };
    for (const name of Object.keys(keep)) if (observed.npmGlobals[name] !== undefined) keep[name] = observed.npmGlobals[name];
    raw.base.npmGlobals = { ...raw.base.npmGlobals, keep };
  }
  // Keep the lock's hand formatting and make a relock diff contain only the changed base blocks. Re-serializing the
  // whole file (#77702's compact arrays) made a 145 KB diff, past Linux's 128 KiB argument limit when relock-pr.sh
  // passed it to gh as --body. A block this cannot place exactly falls back.
  const want = JSON.stringify(raw);
  let text = lockText;
  for (const [field, value] of [
    ["fingerprint", raw.base.fingerprint],
    ["basePackages", raw.base.basePackages],
    ["runtimes", raw.base.runtimes],
    ["npmGlobals", raw.base.npmGlobals],
  ] as const) {
    if (field === "fingerprint" || observed[field === "basePackages" ? "basePackages" : field === "runtimes" ? "runtimes" : "npmGlobals"] !== undefined) {
      const start = text.indexOf(`"${field}"`);
      const open = start < 0 ? -1 : text.indexOf("{", start);
      if (open >= 0) {
        let depth = 0;
        let quoted = false;
        let escaped = false;
        let close = -1;
        for (let i = open; i < text.length; i++) {
          const ch = text[i];
          if (quoted) {
            if (escaped) escaped = false;
            else if (ch === "\\") escaped = true;
            else if (ch === '"') quoted = false;
          } else if (ch === '"') quoted = true;
          else if (ch === "{") depth++;
          else if (ch === "}" && --depth === 0) {
            close = i + 1;
            break;
          }
        }
        if (close >= 0) {
          const lineStart = text.lastIndexOf("\n", open) + 1;
          const indent = text.slice(lineStart, open).match(/^[ \t]*/)?.[0] ?? "";
          const block = JSON.stringify(value, null, 2).replace(/\n/g, `\n${indent}`);
          text = `${text.slice(0, open)}${block}${text.slice(close)}`;
        }
      }
    }
  }
  if (JSON.stringify(JSON.parse(text)) === want) return text.endsWith("\n") ? text : `${text}\n`;
  return `${JSON.stringify(raw, null, 2)}\n`;
}

/** sha256 of the lock text: the image stamp names the exact inputs. */
export function lockDigest(text: string): string {
  return createHash("sha256").update(text).digest("hex");
}

export function percentile(values: readonly number[], p: number): number {
  if (values.length === 0) return Number.NaN;
  const sorted = [...values].sort((a, b) => a - b);
  const index = Math.min(sorted.length - 1, Math.max(0, Math.ceil((p / 100) * sorted.length) - 1));
  return sorted[index];
}

/** Snapshot and VM names: branch bakes carry cmuxnp-dev-; only an explicit promotion may not. */
/** The image prefix the production Worker boots (backend/apps/api/src/cloud-driver.ts ENV_IMAGE_PREFIX.production). */
export const PROD_IMAGE_PREFIX = "cmuxnp-prod-vmimg-";

export function imageResourceName(options: { promotion: boolean; prodCopy?: boolean; tag: string; date: string; sha: string }): string {
  if (!/^[a-z0-9][a-z0-9-]{0,40}$/.test(options.tag)) throw new Error(`tag ${options.tag} must be [a-z0-9-], at most 41 chars`);
  if (options.prodCopy && options.promotion) throw new Error("--prod-copy and --promotion name the snapshot differently; pass one");
  if (options.prodCopy) return `${PROD_IMAGE_PREFIX}${options.tag}`;
  if (options.promotion) return `cmux-vm-${options.date}-${options.sha.slice(0, 10)}`;
  return `cmuxnp-dev-vmimg-${options.tag}`;
}

export type SbomComponent = { name: string; version: string; type: string };

/** CycloneDX components -> multiset keyed by type|name|version. */
export function sbomComponentCounts(sbom: unknown): Map<string, number> {
  const counts = new Map<string, number>();
  const components = isRec(sbom) && Array.isArray(sbom.components) ? sbom.components : [];
  for (const component of components) {
    if (!isRec(component)) continue;
    const key = `${String(component.type ?? "")}|${String(component.name ?? "")}|${String(component.version ?? "")}`;
    counts.set(key, (counts.get(key) ?? 0) + 1);
  }
  return counts;
}

export function diffCounts(a: Map<string, number>, b: Map<string, number>): string[] {
  const diffs: string[] = [];
  for (const key of new Set([...a.keys(), ...b.keys()])) {
    const ca = a.get(key) ?? 0;
    const cb = b.get(key) ?? 0;
    if (ca !== cb) diffs.push(`${key}: ${ca} vs ${cb}`);
  }
  return diffs.sort();
}

/** File manifest lines `path\tkind\tdigest-or-target\t...` -> path -> "kind digest". */
export function parseFileManifest(tsv: string): Map<string, string> {
  const out = new Map<string, string>();
  for (const line of tsv.split("\n")) {
    const fields = line.split("\t");
    if (fields.length >= 3) out.set(fields[0], `${fields[1]} ${fields[2]}`);
  }
  return out;
}

/**
 * Files that differ between two bakes by design: the stamp (bake time and name)
 * and the builder's instance id, which cmux-devbox-boot reads to keep the daemon
 * parked in the snapshot. The bind agent drops the second one.
 *
 * An entry ending in "/" allows every file under that directory: the work user's npm cache (dep-cache.ts) is
 * a download cache whose index records the time of each fetch and whose content is what the registry served
 * at bake time. Nothing in the image runs from it; an install reads it and checks every tarball's integrity.
 */
export const REPRO_ALLOWED_DIFFS: readonly string[] = ["/etc/cmux/image-stamp", "/etc/cmux/bake-instance-id", "/home/cmux/.npm/_cacache/"];

export function diffFileManifests(a: Map<string, string>, b: Map<string, string>, allowed: readonly string[] = REPRO_ALLOWED_DIFFS): { diffs: string[]; allowed: string[] } {
  const diffs: string[] = [];
  const hitAllowed: string[] = [];
  for (const file of new Set([...a.keys(), ...b.keys()])) {
    if (a.get(file) === b.get(file)) continue;
    const line = `${file}: ${a.get(file) ?? "absent"} vs ${b.get(file) ?? "absent"}`;
    if (allowed.some((entry) => (entry.endsWith("/") ? file.startsWith(entry) : file === entry))) hitAllowed.push(line);
    else diffs.push(line);
  }
  return { diffs: diffs.sort(), allowed: hitAllowed.sort() };
}
