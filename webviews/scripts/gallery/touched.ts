#!/usr/bin/env bun
// Which gallery entries a change touches for an explicitly requested local matrix run:
// an entry is touched when a changed file is its own `*.gallery.ts`, or is reachable through
// relative imports from that file or from one of its `covers`. Following imports catches what
// `covers` leaves out (a hook, a shared helper). A stylesheet is global to the page that loads it,
// so a changed stylesheet of an entry's host (the agent pane's shipped CSS, a page's imports)
// touches every entry of that host. A change to the gallery itself, the build config or the
// lockfile touches every entry.
//
// `ranked` orders the touched entries by how close each is to the change, for a capped sample
// (gallery-advisory.yml renders the first few): its own source first (its gallery file, a file it
// covers, a stylesheet one of those imports), then a gallery file that names a changed component,
// then entries that import a changed file (fewest hops first), then entries beside a changed file
// in the same folder, then entries reached only through a host stylesheet, then everything else a
// broad change re-renders. A shared stylesheet touches every entry; the ranking still puts the
// component that owns it first.
//
//   bun scripts/gallery/touched.ts --changed changed.txt            # one repo path per line
//   -> {"all": false, "entries": ["agent-pane.composer"], "reasons": {...}, "ranked": [{"id": ..., "tier": 0, ...}]}
//   ... --inputs 8 [--base SHA]   # plus "inputs": the files each of the first 8 ranked entries' picture is made of
//   bun scripts/gallery/touched.ts --entries ids.txt --inputs 8      # the inputs of the listed entries only
//
// The inputs key the UI preview worker's shot cache (scripts/cmux-next/ui-preview-worker.py): an entry's picture at
// a commit is its picture at any commit with the same blobs at its inputs, the same EVERYTHING files and the same
// gallery config. With --base, "base_inputs" are the same files walked at SHA (the checkout is the head): the files
// the two commits differ in are read from git at SHA, the rest from disk.
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { parseArgs } from "node:util";
import { agentPaneStylesheets } from "../../dev-server/galleryHost";
import { GENERATED as FEATURE_TIPS, HIGHLIGHTS } from "../pages/gen-feature-tips.mjs";
import { PAGES } from "../pages/gen-strings.mjs";
import { galleryFiles, SRC } from "./entries";

/** Repo paths that re-render every entry when they change. */
const EVERYTHING = [
  /^webviews\/src\/gallery\//,
  /^webviews\/scripts\/gallery\//,
  /^webviews\/dev-server\/galleryHost\.ts$/,
  /^scripts\/cmux-next\/build-agent-pane-web\.sh$/,
  // The pane's sheets and their order (build-agent-pane-web.sh derives the page's <style> from it).
  /^webviews\/src\/agent-session\/acpmux\/dev\.tsx$/,
  // What derives that list (galleryHost.ts runs bundle.mjs --css-inputs-only with these plugins).
  /^webviews\/scripts\/agent-pane\/(bundle|tailwindCompile|jsonParsePlugin|katexStylePlugin)\.mjs$/,
  /^webviews\/vite\.config(\.gallery)?\.ts$/,
  // Every webviews build loads postcss.config.mjs and its plugins (scripts/postcss/): they rewrite every sheet.
  /^webviews\/postcss\.config\.mjs$/,
  /^webviews\/scripts\/postcss\//,
  /^webviews\/package\.json$/,
  /^bun\.lock$/,
  /^scripts\/gallery-matrix\//,
  // A string catalog under webviews/src that gen-strings.mjs does not list (derivedTables() routes the
  // ones it does): no import reaches it, and no table names it.
  /^webviews\/src\/.*\.xcstrings$/,
];

/** Where vite.config.ts points a package import at a file of src/ (monaco-vim's shiftCommand): no import reaches it. */
const ALIAS_SOURCE = /new URL\(\s*["']\.\/(src\/[^"']+)["']/g;

/**
 * The build-output tables (repo paths) each source file is compiled into, which entries import instead of
 * the source: a string catalog becomes the `generated/strings.json` of every page gen-strings.mjs lists it
 * for, a What's New highlight becomes the feature tips table (gen-feature-tips.mjs). A change to the
 * source touches the entries that import one of its tables (or whose host's stage loads it), not every
 * entry: a Settings catalog edit rendered all ~13,000 gallery cases before (cmux#49853).
 */
export function derivedTables(
  changed: string[],
  pages: Record<string, { out: string; catalogs: { file: string }[] }> = PAGES,
): Map<string, string[]> {
  const repo = path.resolve(SRC, "../..");
  const highlights = `${path.relative(repo, HIGHLIGHTS)}/`;
  const tips = path.relative(repo, FEATURE_TIPS);
  const tables = new Map<string, string[]>();
  for (const file of changed) {
    const outs = Object.values(pages)
      // A catalog split into one file per key (`Localizable.xcstrings.d/`) is listed by its folder.
      .filter((page) =>
        page.catalogs.some(
          (catalog) =>
            catalog.file === file || (catalog.file.endsWith(".xcstrings.d") && file.startsWith(`${catalog.file}/`)),
        ),
      )
      .map((page) => page.out);
    if (file.startsWith(highlights) && file.endsWith(".md")) outs.push(tips);
    if (outs.length) tables.set(file, [...new Set(outs)].sort());
  }
  return tables;
}

const SOURCE_EXTENSIONS = [".ts", ".tsx", ".js", ".mjs", ".css"];
// `new URL("./x.png", import.meta.url)` loads an asset as surely as an import does (ChiefDock's mascots).
const IMPORT = /(?:\bfrom\s*|\bimport\s*\(?\s*|\bnew\s+URL\s*\(\s*)["']([^"']+)["']/g;

/** Why an entry is in the sample, closest first (the tier is the index here). */
export const RANK_REASONS = [
  "own",
  "names",
  "imports",
  "same-folder",
  "host-stylesheet",
  "host-table",
  "everything",
] as const;
export type RankReason = (typeof RANK_REASONS)[number];
/** One touched entry in ranked order: the changed file that put it there and, for imports, the hops. */
export type RankedEntry = { id: string; tier: number; why: RankReason; file: string; distance: number };
export type TouchedEntries = {
  all: boolean;
  entries: string[];
  reasons: Record<string, string[]>;
  ranked: RankedEntry[];
  /** Changed sources routed through the tables built from them: placed exactly, even on no entry
   * (a catalog only an ungalleried page reads renders nothing), so unplaced.py does not fall back. */
  derived: string[];
};
export type EntryRoots = { id: string; host: string; file: string; covers: string[] };

/** The stage module that mounts each kind of entry (src/gallery/frame/). */
const HOST_FRAMES: Record<string, string> = {
  "agent-pane": "gallery/frame/agentPane.ts",
  "markdown-page": "gallery/frame/pages.ts",
  "diff-page": "gallery/frame/pages.ts",
  component: "gallery/frame/component.tsx",
};

/** The stylesheets a host's page loads: the CSS its stage module reaches, and the pane's shipped CSS. */
export function hostStylesheets(
  host: string,
  src: string,
  read: (file: string) => string | undefined,
  paneStylesheets: () => string[],
): string[] {
  const frame = HOST_FRAMES[host];
  const reached = frame ? [...closure([path.join(src, frame)], read)].filter((file) => file.endsWith(".css")) : [];
  return host === "agent-pane" ? [...reached, ...paneStylesheets()] : reached;
}

/** The relative imports of one source file, resolved to files that exist. */
export function importsOf(file: string, read: (file: string) => string | undefined = readSource): string[] {
  const memo = importMemos.get(read);
  const hit = memo?.get(file);
  if (hit) return hit;
  const text = read(file);
  if (text === undefined) return [];
  const out: string[] = [];
  for (const match of text.matchAll(IMPORT)) {
    const spec = match[1]!.replace(/\?.*$/, "");
    if (!spec.startsWith(".")) continue;
    const resolved = resolveImport(path.resolve(path.dirname(file), spec), read);
    if (resolved) out.push(resolved);
  }
  memo?.set(file, out);
  return out;
}

// One run reads, parses and resolves each file once: every entry's import walk crosses the same
// shared modules, and re-reading them per entry made one run take 67 s over 898 entries.
const importMemos = new WeakMap<(file: string) => string | undefined, Map<string, string[]>>();

/** READ with each file read once, and importsOf through it parsing each file once. */
export function onceReader(read: (file: string) => string | undefined): (file: string) => string | undefined {
  const texts = new Map<string, string | undefined>();
  const once = (file: string) => {
    if (!texts.has(file)) texts.set(file, read(file));
    return texts.get(file);
  };
  importMemos.set(once, new Map());
  return once;
}

function resolveImport(base: string, read: (file: string) => string | undefined): string | undefined {
  const candidates = [
    base,
    ...SOURCE_EXTENSIONS.map((ext) => base + ext),
    ...SOURCE_EXTENSIONS.map((ext) => path.join(base, `index${ext}`)),
  ];
  // A `.js` specifier may name a `.ts` source.
  if (base.endsWith(".js")) candidates.push(base.replace(/\.js$/, ".ts"), base.replace(/\.js$/, ".tsx"));
  return candidates.find((candidate) => path.extname(candidate) !== "" && read(candidate) !== undefined);
}

function readSource(file: string): string | undefined {
  try {
    return fs.statSync(file).isFile() ? fs.readFileSync(file, "utf8") : undefined;
  } catch {
    return undefined;
  }
}

/** Every file reachable from `roots` through relative imports, roots included. */
export function closure(roots: string[], read: (file: string) => string | undefined = readSource): Set<string> {
  const seen = new Set<string>();
  const queue = [...roots];
  while (queue.length) {
    const file = queue.pop()!;
    if (seen.has(file)) continue;
    seen.add(file);
    queue.push(...importsOf(file, read));
  }
  return seen;
}

/** Import hops from `roots` to every reachable file (roots are 0), breadth first. */
export function distances(
  roots: string[],
  read: (file: string) => string | undefined = readSource,
): Map<string, number> {
  const seen = new Map<string, number>();
  let frontier = [...new Set(roots)];
  for (let hops = 0; frontier.length; hops++) {
    const next: string[] = [];
    for (const file of frontier) {
      if (seen.has(file)) continue;
      seen.set(file, hops);
      next.push(...importsOf(file, read).filter((imported) => !seen.has(imported)));
    }
    frontier = next;
  }
  return seen;
}

const COMPONENT_NAME = /^[A-Z][A-Za-z0-9]{3,}$/;

/** Whether a gallery file names a changed file: its src-relative path, or a component's name as a word. */
function names(text: string, changedSrcPath: string): boolean {
  if (text.includes(changedSrcPath)) return true;
  const stem = path.basename(changedSrcPath).replace(/\.[^.]+$/, "");
  return COMPONENT_NAME.test(stem) && new RegExp(`\\b${stem}\\b`).test(text);
}

/** A cover is `dir/File.tsx#Component` or `dir/`, relative to webviews/src. */
function coverFiles(cover: string, src: string): string[] {
  const rel = cover.replace(/#.*$/, "");
  const full = path.join(src, rel);
  if (!rel.endsWith("/")) return [full];
  try {
    return fs
      .readdirSync(full, { recursive: true, encoding: "utf8" })
      .filter((name) => SOURCE_EXTENSIONS.includes(path.extname(name)))
      .map((name) => path.join(full, name));
  } catch {
    return [];
  }
}

export function touchedEntries(
  entries: EntryRoots[],
  changed: string[],
  options: {
    src?: string;
    repoRoot?: string;
    read?: (file: string) => string | undefined;
    paneStylesheets?: () => string[];
    /** derivedTables() of `changed`, for a test's own pages. */
    tables?: Map<string, string[]>;
  } = {},
): TouchedEntries {
  const src = options.src ?? SRC;
  const repoRoot = options.repoRoot ?? path.resolve(src, "../..");
  const tables = options.tables ?? derivedTables(changed);
  // The tables are build output, absent until gen-strings.mjs runs: an import of one resolves to its path
  // whether or not it was written, so the routing never depends on the checkout's install.
  const tableFiles = new Set([...tables.values()].flat().map((table) => path.join(repoRoot, table)));
  const readFile = onceReader(options.read ?? readSource);
  const read = (file: string) => readFile(file) ?? (tableFiles.has(file) ? "" : undefined);
  const paneStylesheets = options.paneStylesheets ?? (() => agentPaneStylesheets());
  const ids = entries.map((entry) => entry.id).sort();
  const broad = changed.filter((file) => !tables.has(file) && EVERYTHING.some((pattern) => pattern.test(file)));
  const specific = changed.filter((file) => !broad.includes(file));
  // Each changed file as the file an entry reaches: itself, or for a derived source the tables built from it.
  const changedFull: [string, string][] = specific.flatMap((file) =>
    (tables.get(file) ?? [file]).map((reached): [string, string] => [path.join(repoRoot, reached), file]),
  );
  // What each host's stage module loads for every entry it mounts (the pane's strings, a page's table).
  const hostReach = new Map<string, Set<string>>();
  const hostLoads = (host: string) => {
    if (!hostReach.has(host)) {
      const frame = HOST_FRAMES[host];
      hostReach.set(host, frame ? closure([path.join(src, frame)], read) : new Set());
    }
    return hostReach.get(host)!;
  };
  const reasons: Record<string, string[]> = {};
  const ranks = new Map<string, RankedEntry>();
  const sheets = new Map<string, string[]>();
  const rank = (candidate: RankedEntry) => {
    const best = ranks.get(candidate.id);
    if (!best || candidate.tier < best.tier || (candidate.tier === best.tier && candidate.distance < best.distance))
      ranks.set(candidate.id, candidate);
  };
  for (const entry of entries) {
    if (!sheets.has(entry.host)) sheets.set(entry.host, hostStylesheets(entry.host, src, read, paneStylesheets));
    const covered = entry.covers.flatMap((cover) => coverFiles(cover, src));
    const roots = [entry.file, ...covered];
    const hops = distances(roots, read);
    const own = new Set([
      ...roots,
      ...roots.flatMap((root) => importsOf(root, read)).filter((f) => f.endsWith(".css")),
    ]);
    const folders = new Set(roots.map((root) => path.dirname(root)));
    const entryText = read(entry.file) ?? "";
    const hits = new Set<string>();
    for (const [full, repoPath] of changedFull) {
      const why = (tier: number, reason: RankReason, distance = 0) => {
        hits.add(repoPath);
        rank({ id: entry.id, tier, why: reason, file: repoPath, distance });
      };
      // An asset (an image, a JSON file) counts only where an import or new URL() traces it; a guess by
      // name or folder would place it and skip the full render unplaced.py falls back to.
      const source = SOURCE_EXTENSIONS.includes(path.extname(full));
      if (own.has(full)) why(0, "own");
      else if (source && full.startsWith(`${src}/`) && names(entryText, path.relative(src, full))) why(1, "names");
      else if (hops.has(full)) why(2, "imports", hops.get(full)!);
      else if (source && folders.has(path.dirname(full))) why(3, "same-folder");
      else if (sheets.get(entry.host)!.includes(full)) why(4, "host-stylesheet");
      else if (tableFiles.has(full) && hostLoads(entry.host).has(full)) why(5, "host-table");
    }
    if (hits.size) reasons[entry.id] = [...hits].sort();
  }
  if (broad.length)
    for (const id of ids) {
      reasons[id] = [...new Set([...(reasons[id] ?? []), ...broad.slice(0, 5)])].sort();
      rank({ id, tier: 6, why: "everything", file: broad[0]!, distance: 0 });
    }
  const ranked = [...ranks.values()].sort(
    (a, b) => a.tier - b.tier || a.distance - b.distance || a.id.localeCompare(b.id),
  );
  const derived = specific.filter((file) => tables.has(file)).sort();
  return { all: broad.length > 0, entries: Object.keys(reasons).sort(), reasons, ranked, derived };
}

/** The repo files one entry's picture is made of: what its gallery file and its covers reach through relative imports
 * (covers widen it: a superset only costs a cache hit), its host's stage module and stylesheets, and the src files
 * vite.config.ts aliases a package import to. Sorted repo paths. Package code and the gallery config are the
 * gallery config key's; the EVERYTHING files are the caller's (one set for every entry). */
export function entryInputs(
  entry: EntryRoots,
  options: {
    src?: string;
    repoRoot?: string;
    read?: (file: string) => string | undefined;
    paneStylesheets?: () => string[];
  } = {},
): string[] {
  const src = options.src ?? SRC;
  const repoRoot = options.repoRoot ?? path.resolve(src, "../..");
  const read = options.read ?? readSource;
  const paneStylesheets = options.paneStylesheets ?? (() => agentPaneStylesheets());
  const webviews = path.dirname(src);
  const aliased = [...(read(path.join(webviews, "vite.config.ts")) ?? "").matchAll(ALIAS_SOURCE)].map((m) =>
    path.join(webviews, m[1]!),
  );
  const frame = HOST_FRAMES[entry.host];
  const roots = [
    entry.file,
    ...entry.covers.flatMap((cover) => coverFiles(cover, src)),
    ...(frame ? [path.join(src, frame)] : []),
    ...hostStylesheets(entry.host, src, read, paneStylesheets),
    ...aliased,
  ].filter((file) => read(file) !== undefined);
  return [...closure(roots, read)].map((file) => path.relative(repoRoot, file)).sort();
}

/** Repo paths the EVERYTHING patterns name, as regex sources (the worker matches its tree listing with them). */
export const everythingPatterns = () => EVERYTHING.map((pattern) => pattern.source);

/** git in the checkout; undefined when it fails. */
function gitOut(args: string[], cwd: string, input?: string): Buffer | undefined {
  // No lazy fetch: a blob the clone lacks is no base inputs, not a fetch on the look's path.
  const run = spawnSync("git", args, {
    cwd,
    input,
    maxBuffer: 1 << 30,
    env: { ...process.env, GIT_NO_LAZY_FETCH: "1" },
  });
  return run.status === 0 ? run.stdout : undefined;
}

/** A reader of the files at BASE for a checkout of another commit: the files the two differ in from git (one
 * cat-file), the rest from disk. undefined when git cannot say (a blob not in the clone, an unknown commit), or when
 * an EVERYTHING file differs (the pane's stylesheet list is the checkout's). */
export function baseReader(base: string, repoRoot: string): ((file: string) => string | undefined) | undefined {
  const listed = gitOut(["diff", "--no-renames", "--name-only", "-z", base, "HEAD", "--"], repoRoot);
  if (listed === undefined) return undefined;
  const differ = listed.toString("utf8").split("\0").filter(Boolean);
  if (differ.some((file) => EVERYTHING.some((pattern) => pattern.test(file)))) return undefined;
  const texts = new Map<string, string | undefined>();
  if (differ.length) {
    const out = gitOut(["cat-file", "--batch"], repoRoot, differ.map((file) => `${base}:${file}\n`).join(""));
    if (out === undefined) return undefined;
    let at = 0;
    for (const file of differ) {
      const end = out.indexOf(10, at);
      const header = out.subarray(at, end).toString("utf8");
      if (header.endsWith(" missing")) {
        // Not at BASE (the head adds it), or a blob the clone lacks: tell the two apart.
        if (gitOut(["cat-file", "-e", `${base}:${file}`], repoRoot) !== undefined) return undefined;
        texts.set(path.join(repoRoot, file), undefined);
        at = end + 1;
        continue;
      }
      const size = Number(header.split(" ")[2]);
      if (!Number.isFinite(size)) return undefined;
      texts.set(path.join(repoRoot, file), out.subarray(end + 1, end + 1 + size).toString("utf8"));
      at = end + 1 + size + 1;
    }
  }
  return (file) => (texts.has(file) ? texts.get(file) : readSource(file));
}

/** A gallery file the ranker could not import (a parse error, a missing import), and why. */
export type UnloadedEntry = { file: string; error: string };

/** The entries under src/ with the file each one comes from, and the gallery files that do not load. One broken
 * gallery file used to reject the whole run ("has already been declared" in ClaudeConnectRow.gallery.tsx, a missing
 * SignInButton import in SetupCard), so no push on that tree got a preview of any other entry; it is skipped and
 * named instead. */
export async function loadEntryRoots(
  files: string[] = galleryFiles(),
  load: (file: string) => Promise<unknown> = (file) => import(file),
): Promise<{ entries: EntryRoots[]; unloaded: UnloadedEntry[] }> {
  const settled = await Promise.allSettled(
    files.map(async (file) => {
      const { default: entry } = (await load(file)) as { default: { id: string; host: string; covers: string[] } };
      return { id: entry.id, host: entry.host, file, covers: entry.covers ?? [] };
    }),
  );
  const entries: EntryRoots[] = [];
  const unloaded: UnloadedEntry[] = [];
  settled.forEach((result, index) => {
    if (result.status === "fulfilled") entries.push(result.value);
    else unloaded.push({ file: files[index]!, error: String(result.reason?.message ?? result.reason).slice(0, 300) });
  });
  if (!entries.length && unloaded.length)
    throw new Error(`no gallery file loads: ${unloaded[0]!.file}: ${unloaded[0]!.error}`);
  return { entries, unloaded };
}

if (import.meta.main) {
  const { values } = parseArgs({
    options: {
      changed: { type: "string" },
      entries: { type: "string" },
      inputs: { type: "string" },
      base: { type: "string" },
      out: { type: "string" },
    },
  });
  if (!values.changed && !values.entries)
    throw new Error("--changed <file with one repo path per line> (or --entries <one entry id per line>) is required");
  const lines = (file: string) =>
    fs
      .readFileSync(file, "utf8")
      .split("\n")
      .map((line) => line.trim())
      .filter(Boolean);
  const { entries, unloaded } = await loadEntryRoots();
  for (const { file, error } of unloaded) console.error(`gallery: ${path.relative(SRC, file)} does not load: ${error}`);
  const result: Record<string, unknown> = values.changed
    ? { ...touchedEntries(entries, lines(values.changed)), ...(unloaded.length ? { unloaded } : {}) }
    : {};
  if (values.inputs) {
    const wanted = values.entries
      ? lines(values.entries)
      : (result.ranked as RankedEntry[]).map((r) => r.id).slice(0, Number(values.inputs));
    const byId = new Map(entries.map((entry) => [entry.id, entry]));
    const picked = wanted.flatMap((id) => (byId.has(id) ? [byId.get(id)!] : []));
    const repoRoot = path.resolve(SRC, "../..");
    const sheets = (() => {
      let memo: string[] | undefined;
      return () => (memo ??= agentPaneStylesheets());
    })();
    const read = onceReader(readSource);
    result.everything = everythingPatterns();
    result.inputs = Object.fromEntries(picked.map((e) => [e.id, entryInputs(e, { read, paneStylesheets: sheets })]));
    if (values.base) {
      const atBase = baseReader(values.base, repoRoot);
      const readBase = atBase && onceReader(atBase);
      result.base_inputs = Object.fromEntries(
        picked.map((e) => [
          e.id,
          readBase && readBase(e.file) !== undefined
            ? entryInputs(e, { read: readBase, paneStylesheets: sheets })
            : null,
        ]),
      );
    }
  }
  const json = `${JSON.stringify(result, null, 2)}\n`;
  if (values.out) fs.writeFileSync(values.out, json);
  else process.stdout.write(json);
  if (values.changed)
    console.error(`gallery: ${result.all ? "every entry" : `${(result.entries as string[]).length} entries`} touched`);
}
