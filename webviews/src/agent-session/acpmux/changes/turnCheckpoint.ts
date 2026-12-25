// A turn's changes as its before/after checkpoint pair records them, when the host has one, or
// else as the turn's tool calls report them. The checkpoint diff is the truth on disk: it holds
// a file once with its net change, and it holds changes no tool call made (a shell command, a
// formatter). Those are shown read-only; hunks that still match a tool edit carry its review key
// so Keep and Undo stay connected to the tool call that produced them.
import { hunkKey, type DiffHunk, type PathRef, type TurnFile } from "../diff";
import { currentLanguage, translatorFor, type Translate } from "../i18n";
import { pathKey } from "../model";
import { changeSetFiles, readChangeSet, type ChangeSet } from "./model";

/// The host's answer for one turn: a checkpoint pair's diff in `git.diff`'s shape, or null when
/// the turn has no pair. `complete: false` means files were left out of a checkpoint.
/// `unsupported` means the agent records no checkpoints, so the tool-call view is the only one.
export type TurnCheckpointWire =
  | {
      checkpoint_id: string;
      complete: boolean;
      diff: unknown;
    }
  | { unsupported: true }
  | null;

export type TurnCheckpointLoad =
  /// The host keeps no per-turn checkpoints, so the tool-call view is the only one.
  | { state: "unsupported" }
  | { state: "loading" }
  /// The host keeps them, but not for this turn.
  | { state: "missing" }
  | { state: "error"; message?: string }
  | { state: "incomplete"; checkpointId: string }
  | { state: "loaded"; checkpointId: string; changeSet: ChangeSet };

export function readTurnCheckpoint(value: unknown): TurnCheckpointLoad {
  if (value === null) return { state: "missing" };
  const raw = (value && typeof value === "object" ? value : {}) as Record<string, unknown>;
  if (raw.unsupported === true) return { state: "unsupported" };
  const checkpointId = typeof raw.checkpoint_id === "string" ? raw.checkpoint_id : undefined;
  const changeSet = readChangeSet(raw.diff, "lastTurn");
  if (!checkpointId || !changeSet) return { state: "error" };
  if (raw.complete !== true) return { state: "incomplete", checkpointId };
  return { state: "loaded", checkpointId, changeSet };
}

export type TurnDisplay = {
  files: TurnFile[];
  source: "checkpoint" | "tools";
  /// Why the tool-call view shows when a checkpoint was expected.
  note?: string;
  /// The loaded checkpoint left files out (`filesOmitted`, `untrackedSkipped`), so the view lists
  /// only part of the change.
  partial?: true;
};

type ReviewCandidate = { key: string; changed: Map<string, number>; lines: Set<number> };
type ReviewIndex = { byToken: Map<string, ReviewCandidate[]> };

function isAscii(text: string): boolean {
  for (let i = 0; i < text.length; i += 1) {
    if (text.charCodeAt(i) >= 128) return false;
  }
  return true;
}

function toNfc(text: string): string {
  return isAscii(text) ? text : text.normalize("NFC");
}

function trimTrailingSlashes(text: string): string {
  let end = text.length;
  while (end > 0 && text.charCodeAt(end - 1) === 47) end -= 1;
  return end === text.length ? text : text.slice(0, end);
}

function changedTokens(hunk: DiffHunk): Map<string, number> {
  const tokens = new Map<string, number>();
  const lines = hunk.lines;
  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i]!;
    if (line.type === "context") continue;
    const token = line.type + "\u0000" + line.text;
    tokens.set(token, (tokens.get(token) ?? 0) + 1);
  }
  return tokens;
}

function sameTokens(left: ReadonlyMap<string, number>, right: ReadonlyMap<string, number>): boolean {
  if (left.size !== right.size) return false;
  for (const [token, count] of left) {
    if (right.get(token) !== count) return false;
  }
  return true;
}

function changedLines(hunk: DiffHunk): Set<number> {
  const result = new Set<number>();
  const lines = hunk.lines;
  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i]!;
    if (line.type === "context") continue;
    const number = line.type === "add" ? line.newLine : line.oldLine;
    if (number !== undefined) result.add(number);
  }
  return result;
}

function setsOverlap(a: ReadonlySet<number>, b: ReadonlySet<number>): boolean {
  const [small, large] = a.size <= b.size ? [a, b] : [b, a];
  for (const line of small) {
    if (large.has(line)) return true;
  }
  return false;
}

function buildReviewIndex(toolFile: TurnFile): ReviewIndex {
  const byToken = new Map<string, ReviewCandidate[]>();
  for (let editIndex = 0; editIndex < toolFile.edits.length; editIndex += 1) {
    const hunks = toolFile.edits[editIndex]!.hunks;
    for (let hunkIndex = 0; hunkIndex < hunks.length; hunkIndex += 1) {
      const toolHunk = hunks[hunkIndex]!;
      const changed = changedTokens(toolHunk);
      if (changed.size === 0) continue;
      const candidate: ReviewCandidate = {
        key: hunkKey(toolFile, editIndex, hunkIndex),
        changed,
        lines: changedLines(toolHunk),
      };
      for (const token of changed.keys()) {
        const bucket = byToken.get(token);
        if (bucket) bucket.push(candidate);
        else byToken.set(token, [candidate]);
      }
    }
  }
  return { byToken };
}

function checkpointReviewKeys(file: TurnFile, hunk: DiffHunk, reviewIndex: ReviewIndex | undefined): string[] {
  if (!reviewIndex || file.patchTruncated) return [];
  const wanted = changedTokens(hunk);
  if (wanted.size === 0) return [];
  const wantedLines = changedLines(hunk);
  const chosen = new Set<string>();
  const chosenCandidates: ReviewCandidate[] = [];
  for (const [token, count] of wanted) {
    const bucket = reviewIndex.byToken.get(token);
    if (!bucket) return [];
    let matched: ReviewCandidate | undefined;
    for (let i = 0; i < bucket.length; i += 1) {
      const candidate = bucket[i]!;
      if ((candidate.changed.get(token) ?? 0) < count) continue;
      if (wantedLines.size > 0 && candidate.lines.size > 0 && !setsOverlap(wantedLines, candidate.lines)) continue;
      if (matched !== undefined) return [];
      matched = candidate;
    }
    // Every changed token must identify one tool hunk. If a repeated token is shared by hunks,
    // or its numbered location differs, leave the checkpoint hunk read-only.
    if (matched === undefined) return [];
    if (!chosen.has(matched.key)) {
      chosen.add(matched.key);
      chosenCandidates.push(matched);
    }
  }
  const covered = new Map<string, number>();
  for (let i = 0; i < chosenCandidates.length; i += 1) {
    for (const [token, count] of chosenCandidates[i]!.changed) {
      covered.set(token, (covered.get(token) ?? 0) + count);
    }
  }
  return sameTokens(wanted, covered) ? [...chosen] : [];
}

type PathRefIndex<T extends PathRef> = {
  refs: readonly T[];
  byCanonical: Map<string, T[]>;
  noCanonicalByPath: Map<string, T[]>;
  noCanonicalBySuffix: Map<string, T[]>;
  allByPath: Map<string, T[]> | undefined;
  allBySuffix: Map<string, T[]> | undefined;
  hasNoCanonical: boolean;
};

function addBucket<T>(map: Map<string, T[]>, key: string, item: T): void {
  const bucket = map.get(key);
  if (bucket) bucket.push(item);
  else map.set(key, [item]);
}

function addPathSuffixes<T>(map: Map<string, T[]>, path: string, item: T): void {
  for (let slash = path.indexOf("/"); slash >= 0; slash = path.indexOf("/", slash + 1)) {
    addBucket(map, path.slice(slash + 1), item);
  }
}

function buildPathRefIndex<T extends PathRef>(refs: readonly T[]): PathRefIndex<T> {
  const byCanonical = new Map<string, T[]>();
  const noCanonicalByPath = new Map<string, T[]>();
  const noCanonicalBySuffix = new Map<string, T[]>();
  let hasNoCanonical = false;
  for (let i = 0; i < refs.length; i += 1) {
    const ref = refs[i]!;
    if (ref.canonical) {
      addBucket(byCanonical, ref.canonical, ref);
    } else {
      hasNoCanonical = true;
      addBucket(noCanonicalByPath, ref.path, ref);
      addPathSuffixes(noCanonicalBySuffix, ref.path, ref);
    }
  }
  return {
    refs,
    byCanonical,
    noCanonicalByPath,
    noCanonicalBySuffix,
    allByPath: undefined,
    allBySuffix: undefined,
    hasNoCanonical,
  };
}

function ensureAllMaps<T extends PathRef>(index: PathRefIndex<T>): void {
  if (index.allByPath !== undefined) return;
  const allByPath = new Map<string, T[]>();
  const allBySuffix = new Map<string, T[]>();
  const refs = index.refs;
  for (let i = 0; i < refs.length; i += 1) {
    const ref = refs[i]!;
    addBucket(allByPath, ref.path, ref);
    addPathSuffixes(allBySuffix, ref.path, ref);
  }
  index.allByPath = allByPath;
  index.allBySuffix = allBySuffix;
}

function hasPathRefMatch<T extends PathRef>(
  file: Pick<TurnFile, "path" | "displayPath" | "canonical">,
  index: PathRefIndex<T>,
): boolean {
  if (file.canonical) {
    if (index.byCanonical.has(file.canonical)) return true;
    if (!index.hasNoCanonical) return false;
    return index.noCanonicalByPath.has(file.path) || index.noCanonicalBySuffix.has(file.displayPath);
  }
  ensureAllMaps(index);
  return index.allByPath!.has(file.path) || index.allBySuffix!.has(file.displayPath);
}

function findUniquePathRef<T extends PathRef>(
  file: Pick<TurnFile, "path" | "displayPath" | "canonical">,
  index: PathRefIndex<T>,
): T | undefined {
  let found: T | undefined;
  const visit = (bucket: readonly T[] | undefined): boolean => {
    if (!bucket) return true;
    for (let i = 0; i < bucket.length; i += 1) {
      const item = bucket[i]!;
      if (found === undefined) found = item;
      else if (found !== item) return false;
    }
    return true;
  };
  if (file.canonical) {
    if (!visit(index.byCanonical.get(file.canonical))) return undefined;
    if (index.hasNoCanonical) {
      if (!visit(index.noCanonicalByPath.get(file.path))) return undefined;
      if (!visit(index.noCanonicalBySuffix.get(file.displayPath))) return undefined;
    }
    return found;
  }
  ensureAllMaps(index);
  if (!visit(index.allByPath!.get(file.path))) return undefined;
  if (!visit(index.allBySuffix!.get(file.displayPath))) return undefined;
  return found;
}

function checkpointReviewFileWithIndex(
  file: TurnFile,
  toolIndex: PathRefIndex<TurnFile>,
  reviewCache: Map<TurnFile, ReviewIndex>,
): TurnFile {
  // A suffix match (no canonical path) can represent two path aliases for one physical file;
  // mapping to the first one could leave the other tool edit unreviewed.
  const toolFile = findUniquePathRef(file, toolIndex);
  let reviewIndex: ReviewIndex | undefined;
  if (toolFile && !file.patchTruncated) {
    reviewIndex = reviewCache.get(toolFile);
    if (!reviewIndex) {
      reviewIndex = buildReviewIndex(toolFile);
      reviewCache.set(toolFile, reviewIndex);
    }
  }
  return {
    ...file,
    edits: file.edits.map((edit) => ({
      ...edit,
      hunks: edit.hunks.map((hunk) => ({
        ...hunk,
        reviewKeys: checkpointReviewKeys(file, hunk, reviewIndex),
      })),
    })),
  };
}

/// A checkpoint file is one a tool call changed when their canonical paths are the same (model.ts
/// `pathKey`; a loaded checkpoint's is `${root}/${path}`, `checkpointFiles`). Without both, by the
/// path as the agent wrote it: when a tool call's path is it, or ends with its path under the
/// repository (`~/code/x/a.ts`).
export function changedByTools(
  file: Pick<TurnFile, "path" | "displayPath" | "canonical">,
  toolFiles: readonly PathRef[],
) {
  const fileCanonical = file.canonical;
  let slashDisplay: string | undefined;
  for (let i = 0; i < toolFiles.length; i += 1) {
    const tool = toolFiles[i]!;
    if (tool.canonical && fileCanonical) {
      if (tool.canonical === fileCanonical) return true;
    } else {
      if (tool.path === file.path) return true;
      slashDisplay ??= `/${file.displayPath}`;
      if (tool.path.endsWith(slashDisplay)) return true;
    }
  }
  return false;
}

/// Whether a tool call's path is checkpoint `file` of the repository at `root`, more strictly than
/// `changedByTools`. With both canonical paths, when they are the same. Without, under the root, the
/// same path from it (docs/notes.txt is not notes.txt); outside it, the same path from the root's own
/// folder, so /tmp/repo/notes.txt is a repository at /private/tmp/repo's notes.txt and ~/code/x/a.ts
/// is x's a.ts, but /elsewhere/notes.txt is not. A listed file outside the repository (a /tmp file,
/// named from another folder) is only its own path.
export function namesCheckpointFile(
  { path, canonical }: PathRef,
  file: Pick<TurnFile, "path" | "displayPath" | "canonical">,
  root: string | undefined,
) {
  if (canonical && file.canonical) return canonical === file.canonical;
  if (path === file.path) return true;
  if (root === undefined) return changedByTools(file, [{ path }]);
  const top = trimTrailingSlashes(root);
  const topSlash = `${top}/`;
  if (file.path.startsWith("/") && !file.path.startsWith(topSlash)) return false;
  if (path.startsWith(topSlash)) return path.slice(topSlash.length) === file.displayPath;
  return path.endsWith(`/${top.slice(top.lastIndexOf("/") + 1)}/${file.displayPath}`);
}

function hasSlashSuffixIn(path: string, displayPaths: ReadonlySet<string>): boolean {
  for (let slash = path.indexOf("/"); slash >= 0; slash = path.indexOf("/", slash + 1)) {
    if (displayPaths.has(path.slice(slash + 1))) return true;
  }
  return false;
}

/// The tool calls' files at an absolute path outside the repository at `root`, which no checkpoint
/// of it holds, by their canonical paths when acpmux recorded them. A relative path has no folder
/// of its own and is treated as inside the repository; a file the checkpoint already holds (same
/// canonical path, or same path under the repository) is not duplicated.
export function outsideRepository<File extends PathRef & { path: string }>(
  toolFiles: readonly File[],
  root: string | undefined,
  checkpointFiles: readonly Pick<TurnFile, "path" | "displayPath" | "canonical">[],
): File[] {
  if (root === undefined || toolFiles.length === 0) return [];
  const top = trimTrailingSlashes(root);
  // A canonical path is composed (NFC); git prints the root as stored, which may be decomposed.
  const topSlash = `${top}/`;
  const topNfcSlash = `${toNfc(top)}/`;
  const cpCanonical = new Set<string>();
  const cpNoCanPath = new Set<string>();
  const cpNoCanDisplay = new Set<string>();
  const cpAllPath = new Set<string>();
  const cpAllDisplay = new Set<string>();
  for (let i = 0; i < checkpointFiles.length; i += 1) {
    const cp = checkpointFiles[i]!;
    cpAllPath.add(cp.path);
    cpAllDisplay.add(cp.displayPath);
    if (cp.canonical) {
      cpCanonical.add(cp.canonical);
    } else {
      cpNoCanPath.add(cp.path);
      cpNoCanDisplay.add(cp.displayPath);
    }
  }
  const hasNoCan = cpNoCanPath.size > 0;
  const out: File[] = [];
  for (let i = 0; i < toolFiles.length; i += 1) {
    const file = toolFiles[i]!;
    const key = pathKey(file);
    if (!key.startsWith("/")) continue;
    const isUnder = file.canonical ? file.canonical.startsWith(topNfcSlash) : file.path.startsWith(topSlash);
    if (isUnder) continue;
    let inCheckpoint: boolean;
    if (file.canonical) {
      inCheckpoint =
        cpCanonical.has(file.canonical) ||
        (hasNoCan && (cpNoCanPath.has(file.path) || hasSlashSuffixIn(file.path, cpNoCanDisplay)));
    } else {
      inCheckpoint = cpAllPath.has(file.path) || hasSlashSuffixIn(file.path, cpAllDisplay);
    }
    if (!inCheckpoint) out.push(file);
  }
  return out;
}

/// A loaded checkpoint's files, each with its canonical path: `${root}/${path}` as git names the
/// repository (`rev-parse --show-toplevel`, its real path), composed (NFC) as acpmux's canonical
/// paths are: git prints names as stored, and a folder created decomposed stays so.
function checkpointFiles(changeSet: ChangeSet): TurnFile[] {
  const files = changeSetFiles(changeSet);
  return changeSet.root ? files.map((file) => ({ ...file, canonical: toNfc(file.path) })) : files;
}

/// What the Last turn view shows. A checkpoint that loads replaces the tool calls' edits, unless
/// Keep or Undo choices on those edits are still unsent: the view switches once they are sent
/// or cleared, so no choice moves under the reader's hand. `pathsOnly`: paths the tool calls changed
/// without a diff (diff.ts `turnPathsOnly`), so a checkpoint file there is not marked `outside`.
export function turnDisplay(
  t: Translate,
  toolFiles: TurnFile[],
  load: TurnCheckpointLoad,
  pending: boolean,
  pathsOnly: readonly PathRef[] = [],
): TurnDisplay {
  const tools = (note?: string): TurnDisplay => ({ files: toolFiles, source: "tools", note });
  switch (load.state) {
    case "unsupported":
    case "loading":
      return tools();
    case "missing":
      return tools(t("turn.checkpoint.missing"));
    case "error":
      return tools(t("turn.checkpoint.failed"));
    case "incomplete":
      // The checkpoint left files out, so the turn's changes are only partly known.
      return { ...tools(t("turn.checkpoint.incomplete")), partial: true };
    case "loaded": {
      // The checkpoint left files out (`filesOmitted`, `untrackedSkipped`): the view lists only part
      // of the change, whichever view shows.
      const partial = (load.changeSet.filesOmitted ?? 0) > 0 || (load.changeSet.untrackedSkipped ?? 0) > 0;
      if (pending) {
        const display = tools(t("turn.checkpoint.pending"));
        return partial ? { ...display, partial: true } : display;
      }
      const toolIndex = buildPathRefIndex(toolFiles);
      const changedIndex =
        pathsOnly.length === 0 ? toolIndex : buildPathRefIndex<PathRef>([...toolFiles, ...pathsOnly]);
      const reviewCache = new Map<TurnFile, ReviewIndex>();
      const checkpointToolId = `checkpoint:${load.checkpointId}`;
      const loadedFiles = checkpointFiles(load.changeSet);
      const files: TurnFile[] = [];
      for (let i = 0; i < loadedFiles.length; i += 1) {
        const file = loadedFiles[i]!;
        const reviewFile = checkpointReviewFileWithIndex(file, toolIndex, reviewCache);
        const edits = reviewFile.edits.map((edit) => ({ ...edit, toolId: checkpointToolId }));
        files.push(
          hasPathRefMatch(file, changedIndex) ? { ...reviewFile, edits } : { ...reviewFile, edits, outside: true },
        );
      }
      // The checkpoint holds only its repository: a file a tool call wrote elsewhere (a new file in
      // /tmp) keeps its tool-call diff, or it would vanish from the card and the view.
      const outside = outsideRepository(toolFiles, load.changeSet.root, files);
      return {
        files: outside.length > 0 ? [...files, ...outside] : files,
        source: "checkpoint",
        ...(partial ? { partial: true as const } : {}),
      };
    }
  }
}

/// The edited-files card's totals: the checkpoint's once it has loaded, else the tool calls'.
/// `root`: the loaded checkpoint's repository. `pathsOnly` as for `turnDisplay`.
export function turnCounts(
  toolFiles: readonly TurnFile[],
  load: TurnCheckpointLoad | undefined,
  pathsOnly: readonly PathRef[] = [],
) {
  const display =
    load?.state === "loaded"
      ? turnDisplay(translatorFor(currentLanguage()), [...toolFiles], load, false, pathsOnly)
      : undefined;
  const files = display?.files ?? toolFiles;
  let additions = 0;
  let deletions = 0;
  let outside = false;
  for (let i = 0; i < files.length; i += 1) {
    const file = files[i]!;
    additions += file.additions;
    deletions += file.deletions;
    if (file.outside) outside = true;
  }
  return {
    files,
    root: load?.state === "loaded" ? load.changeSet.root : undefined,
    additions,
    deletions,
    outside,
  };
}
