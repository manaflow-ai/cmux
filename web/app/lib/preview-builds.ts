/**
 * cmux preview builds (cmux.com/fp): the manifest contract and the pure
 * helpers the page and its tests share. The release pipeline publishes
 * `<base>/latest.json`; the page only shows what a strictly valid manifest
 * lists, so a malformed or hijacked manifest never sends a visitor elsewhere.
 * Fetching lives in `preview-builds-source.ts` (server only).
 */

export const PREVIEW_MANIFEST_SCHEMA = 1;
export const PREVIEW_MANIFEST_MAX_FILES = 100;
export const PREVIEW_MANIFEST_MAX_NOTES = 4_000;

/** Systems with their own section and install notes, in page order. */
export const PREVIEW_SYSTEMS = ["macos", "windows", "linux"] as const;
export type PreviewSystem = (typeof PREVIEW_SYSTEMS)[number];

/** File kinds the page knows, by system, in table order. Others go to "other files". */
export const PREVIEW_KINDS: Readonly<Record<PreviewSystem, readonly string[]>> = {
  macos: ["dmg"],
  windows: ["setup", "portable-zip"],
  linux: ["deb", "rpm", "tar.gz"],
};

/** Kinds the visitor's own download button may offer, by system. */
const PRIMARY_KINDS: Readonly<Record<PreviewSystem, readonly string[]>> = {
  macos: ["dmg"],
  windows: ["setup"],
  linux: ["deb", "rpm"],
};

export type PreviewFile = {
  name: string;
  system: string;
  arch: string;
  kind: string;
  size: number;
  sha256: string;
  signed: boolean;
  url: string;
};

export type PreviewManifest = {
  version: string;
  build: number;
  commit: string;
  date: string;
  files: PreviewFile[];
  notes: string;
};

/** Why a manifest was refused; the page then shows no build and no link. */
export class PreviewManifestError extends Error {
  constructor(readonly reason: string) {
    super(`invalid preview manifest: ${reason}`);
    this.name = "PreviewManifestError";
  }
}

const TOKEN = /^[a-z0-9][a-z0-9._-]{0,31}$/;
const FILE_NAME = /^[A-Za-z0-9][A-Za-z0-9._+-]{0,199}$/;
const PATH_SEGMENT = /^[A-Za-z0-9._+-]{1,200}$/;
const SHA256 = /^[0-9a-f]{64}$/;
const COMMIT = /^[0-9a-f]{7,64}$/;
const VERSION = /^[0-9A-Za-z][0-9A-Za-z.+-]{0,63}$/;
const ISO_DATE = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(:\d{2}(\.\d{1,9})?)?(Z|[+-]\d{2}:\d{2})$/;

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function matching(value: unknown, pattern: RegExp, field: string): string {
  if (typeof value !== "string" || !pattern.test(value)) {
    throw new PreviewManifestError(`${field} is missing or malformed`);
  }
  return value;
}

function counting(value: unknown, field: string, minimum: number): number {
  if (typeof value !== "number" || !Number.isSafeInteger(value) || value < minimum) {
    throw new PreviewManifestError(`${field} is missing or not a whole number`);
  }
  return value;
}

function isoDate(value: unknown): string {
  const date = matching(value, ISO_DATE, "date");
  if (!Number.isFinite(Date.parse(date))) throw new PreviewManifestError("date is not a date");
  return date;
}

/**
 * A file URL must sit under `<base>/builds/`, with plain path segments only,
 * and end in the file's own name.
 */
function fileUrl(value: unknown, name: string, base: string): string {
  const url = matching(value, /^https:\/\/\S+$/, `url of ${name}`);
  const prefix = `${base}/builds/`;
  if (!url.startsWith(prefix)) throw new PreviewManifestError(`url of ${name} is not under ${prefix}`);
  const segments = url.slice(prefix.length).split("/");
  const safe = segments.every(
    (segment) => PATH_SEGMENT.test(segment) && segment !== "." && segment !== "..",
  );
  if (!safe || segments.at(-1) !== name) {
    throw new PreviewManifestError(`url of ${name} does not end in its file name`);
  }
  return url;
}

function parseFile(value: unknown, base: string): PreviewFile {
  if (!isRecord(value)) throw new PreviewManifestError("a file entry is not an object");
  const name = matching(value.name, FILE_NAME, "file name");
  if (typeof value.signed !== "boolean") throw new PreviewManifestError(`signed of ${name} is missing`);
  return {
    name,
    system: matching(value.system, TOKEN, `system of ${name}`),
    arch: matching(value.arch, TOKEN, `arch of ${name}`),
    kind: matching(value.kind, TOKEN, `kind of ${name}`),
    size: counting(value.size, `size of ${name}`, 1),
    sha256: matching(value.sha256, SHA256, `sha256 of ${name}`),
    signed: value.signed,
    url: fileUrl(value.url, name, base),
  };
}

function parseFiles(value: unknown, base: string): PreviewFile[] {
  if (!Array.isArray(value) || value.length === 0 || value.length > PREVIEW_MANIFEST_MAX_FILES) {
    throw new PreviewManifestError("files is missing, empty or too long");
  }
  const files = value.map((entry) => parseFile(entry, base));
  if (new Set(files.map((file) => file.name)).size !== files.length) {
    throw new PreviewManifestError("two files have the same name");
  }
  return files;
}

function parseNotes(value: unknown): string {
  if (value === undefined) return "";
  if (typeof value !== "string" || value.length > PREVIEW_MANIFEST_MAX_NOTES) {
    throw new PreviewManifestError("notes is not a short text");
  }
  return value.trim();
}

/**
 * Validates a parsed `latest.json` against the schema-1 contract. Unknown
 * extra fields are ignored; any missing or malformed field refuses the whole
 * manifest. `base` is the origin the manifest was read from, with no trailing
 * slash.
 */
export function parsePreviewManifest(json: unknown, base: string): PreviewManifest {
  if (!isRecord(json)) throw new PreviewManifestError("the manifest is not an object");
  if (json.schema !== PREVIEW_MANIFEST_SCHEMA) throw new PreviewManifestError("schema is not 1");
  return {
    version: matching(json.version, VERSION, "version"),
    build: counting(json.build, "build", 0),
    commit: matching(json.commit, COMMIT, "commit"),
    date: isoDate(json.date),
    files: parseFiles(json.files, base),
    notes: parseNotes(json.notes),
  };
}

export function isPreviewSystem(value: string): value is PreviewSystem {
  return (PREVIEW_SYSTEMS as readonly string[]).includes(value);
}

/** Whether the page has a section and an install note for this file. */
export function isKnownPreviewFile(file: Pick<PreviewFile, "system" | "kind">): boolean {
  return isPreviewSystem(file.system) && PREVIEW_KINDS[file.system].includes(file.kind);
}

export type PreviewFileGroups = {
  systems: { system: PreviewSystem; files: PreviewFile[] }[];
  other: PreviewFile[];
};

/**
 * Groups files by system in page order, each group in table order (kind,
 * then manifest order). A file with an unknown system or kind goes to
 * `other`, so a new kind shows up without a code change.
 */
export function groupPreviewFiles(files: readonly PreviewFile[]): PreviewFileGroups {
  const systems = PREVIEW_SYSTEMS.map((system) => {
    const kinds = PREVIEW_KINDS[system];
    const own = files.filter((file) => file.system === system && kinds.includes(file.kind));
    own.sort((a, b) => kinds.indexOf(a.kind) - kinds.indexOf(b.kind));
    return { system, files: own };
  }).filter((group) => group.files.length > 0);
  return { systems, other: files.filter((file) => !isKnownPreviewFile(file)) };
}

/** What the browser says about the visitor's computer; null where it cannot be known. */
export type PreviewVisitor = {
  system: PreviewSystem | null;
  arch: "arm64" | "x64" | null;
  /** The package kind the distribution in the user agent uses, if it names one. */
  linuxPackage: "deb" | "rpm" | null;
};

export type PreviewVisitorHints = {
  userAgent: string;
  /** `navigator.userAgentData.platform`, where the browser has it. */
  platform?: string;
  /** High-entropy `architecture` and `bitness` client hints, where granted. */
  architecture?: string;
  bitness?: string;
  maxTouchPoints?: number;
};

function systemFromHints(hints: PreviewVisitorHints): PreviewSystem | null {
  const platform = hints.platform?.toLowerCase() ?? "";
  if (platform === "macos") return "macos";
  if (platform === "windows") return "windows";
  if (platform === "linux") return "linux";
  if (platform !== "") return null;
  const ua = hints.userAgent;
  if (/Android|iPhone|iPad|iPod|CrOS/i.test(ua)) return null;
  if (/Windows/i.test(ua)) return "windows";
  // iPadOS asks for desktop pages as a Mac; only a Mac has no touch points.
  if (/Macintosh|Mac OS X/i.test(ua)) return (hints.maxTouchPoints ?? 0) > 1 ? null : "macos";
  if (/Linux|X11/i.test(ua)) return "linux";
  return null;
}

function archFromHints(hints: PreviewVisitorHints): PreviewVisitor["arch"] {
  if (hints.architecture && hints.bitness === "64") {
    if (hints.architecture === "arm") return "arm64";
    if (hints.architecture === "x86") return "x64";
  }
  if (/aarch64|arm64/i.test(hints.userAgent)) return "arm64";
  if (/x86_64|x86-64|Win64|WOW64|amd64|x64/i.test(hints.userAgent)) return "x64";
  return null;
}

function linuxPackageFromHints(ua: string): PreviewVisitor["linuxPackage"] {
  if (/Ubuntu|Debian|Mint/i.test(ua)) return "deb";
  if (/Fedora|Red Hat|CentOS|SUSE/i.test(ua)) return "rpm";
  return null;
}

/** Reads the visitor's system and CPU from the user agent and client hints. */
export function detectPreviewVisitor(hints: PreviewVisitorHints): PreviewVisitor {
  const system = systemFromHints(hints);
  return {
    system,
    // A Mac's user agent says "Intel" on Apple silicon too, so the page never
    // picks between the two Mac builds.
    arch: system === "macos" ? null : archFromHints(hints),
    linuxPackage: system === "linux" ? linuxPackageFromHints(hints.userAgent) : null,
  };
}

/**
 * The files the visitor's own download button offers: the main kind of
 * their system, for their CPU when it is known. Empty when nothing fits.
 */
export function pickPreviewDownloads<T extends Pick<PreviewFile, "system" | "arch" | "kind">>(
  files: readonly T[],
  visitor: PreviewVisitor,
): T[] {
  const { system, arch, linuxPackage } = visitor;
  if (!system) return [];
  const kinds = PRIMARY_KINDS[system];
  const fits = files.filter(
    (file) => file.system === system && kinds.includes(file.kind) && (!arch || file.arch === arch),
  );
  const ofPackage = fits.filter((file) => file.kind === linuxPackage);
  const chosen = ofPackage.length > 0 ? ofPackage : fits;
  return [...chosen].sort((a, b) => kinds.indexOf(a.kind) - kinds.indexOf(b.kind));
}
