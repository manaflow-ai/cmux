// Every id a reply's prose links, one registry entry per kind (Leo 2026-11-10, of "build
// 4270949510401," as plain text: "should these be linked too?"). Each kind used to be its own
// matcher spliced into proseText.tsx by hand, so a kind nobody spliced in (a nightly build, an
// Actions run) stayed text; a new kind is now one entry in ID_KINDS, and the rules every kind
// shares (inside a URL or a path it is part of that, the first of two overlapping ids wins) are
// here once.
import {
  commitReferences,
  githubReferences,
  runReferences,
  type CommitReference,
  type GithubReference,
  type RunReference,
} from "../../../githubReferences";
import { textLinks, type TextLink } from "../chips/paths";
import { helperReferences, type HelperLinkIndex, type HelperReference } from "./helperLinks";
import { PROSE_HASH, PROSE_HEX_SHA, PROSE_IDS_MASK, PROSE_RUN_DIGITS, PROSE_SLASH } from "./proseScan";

/** One id in prose: a child helper, a pull request or issue, a commit, or a nightly build or Actions run. */
export type ProseId =
  | ({ kind: "helper"; href: string } & HelperReference)
  | ({ kind: "reference" } & GithubReference)
  | ({ kind: "commit"; quiet: boolean } & CommitReference)
  | ({ kind: "run" } & RunReference);

export type ProseIdOptions = {
  /** The repository a bare id means (the chat's), if any. */
  repository?: string;
  /** An agent's message draws every SHA the same quiet way (proseText.tsx `cv-sha`). */
  quietCommits?: boolean;
  /** Whether a bare `#N` is kept (BareReferenceChip links it from the transcript's evidence). */
  bare?: boolean;
  /** Whether GitHub references, commits, and runs are linked (default true). */
  github?: boolean;
  /** Known child helpers/subagents of this chat; matched ahead of bare GitHub commit SHAs. */
  helpers?: HelperLinkIndex;
};

// Bare `#N` with no repository still goes to BareReferenceChip, which links it only when the
// transcript names its repository.
const NO_REPOSITORY = "-/-";
const GITHUB_PREFIX = "https://github.com/";
const GITHUB_PREFIX_LEN = GITHUB_PREFIX.length;

const EMPTY_PROSE_IDS: ProseId[] = [];

function isReferenceInLinks(id: ProseId): boolean {
  return id.kind === "reference" && !id.bare && id.text.includes("/");
}

/** Extracts `owner/repo` from `https://github.com/<owner>/<repo>/...` without regex allocation. */
function repoFromGithubHref(href: string): string | undefined {
  if (!href.startsWith(GITHUB_PREFIX)) return undefined;
  const slash1 = href.indexOf("/", GITHUB_PREFIX_LEN);
  if (slash1 <= GITHUB_PREFIX_LEN) return undefined;
  const slash2 = href.indexOf("/", slash1 + 1);
  if (slash2 <= slash1 + 1) return undefined;
  const repo = href.slice(GITHUB_PREFIX_LEN, slash2);
  return repo === NO_REPOSITORY ? undefined : repo;
}

/** The repository the last reference ending before `at` names (reverse scan, zero array alloc). */
function repositoryBefore(at: number, before: readonly ProseId[]): string | undefined {
  for (let i = before.length - 1; i >= 0; i -= 1) {
    const item = before[i]!;
    if (item.kind === "reference" && item.end <= at) {
      return repoFromGithubHref(item.href);
    }
  }
  return undefined;
}

/// Every commit SHA in `text` (an agent's message): each links to its commit in the repository it
/// names (`owner/repo@sha`), else that of the nearest reference before it in the same text
/// (`hq#2563 (db0677c6)` is a cmuxterm-hq commit), else `repository`; with none it is text.
function quietCommitReferences(text: string, before: readonly ProseId[], repository?: string): CommitReference[] {
  const raw = commitReferences(text, undefined, true);
  if (raw.length === 0) return raw;
  const hasBefore = before.length > 0;
  for (let i = 0; i < raw.length; i += 1) {
    const commit = raw[i]!;
    if (commit.href) continue;
    let repo: string | undefined;
    if (hasBefore) {
      let matchedRef: ProseId | undefined;
      for (let j = before.length - 1; j >= 0; j -= 1) {
        const item = before[j]!;
        if (item.kind === "reference" && item.end <= commit.start) {
          matchedRef = item;
          break;
        }
      }
      repo = matchedRef ? repoFromGithubHref(matchedRef.href) : repository;
    } else {
      repo = repository;
    }
    const displayText = commit.sha.length > 10 ? commit.sha.slice(0, 8) : commit.text;
    raw[i] = repo
      ? { ...commit, text: displayText, href: `https://github.com/${repo}/commit/${commit.sha}` }
      : { ...commit, text: displayText };
  }
  return raw;
}

function overlapsAnySpan(id: ProseId, spans: readonly TextLink[]): boolean {
  const start = id.start;
  const end = id.end;
  for (let i = 0; i < spans.length; i += 1) {
    const span = spans[i]!;
    if (span.start >= end) break; // textLinks are emitted in ascending start order
    if (start < span.end) return true;
  }
  return false;
}

/** The ids in `text` to link, in reading order, none overlapping another and none inside a URL or
 * a path (unless its kind is whole there). */
export function proseIds(text: string, options: ProseIdOptions = {}, preScannedFlags?: number): ProseId[] {
  const hasHelpers = Boolean(options.helpers?.targets.length);
  const githubEnabled = options.github !== false;
  if (preScannedFlags !== undefined && !hasHelpers && (!githubEnabled || (preScannedFlags & PROSE_IDS_MASK) === 0)) {
    return EMPTY_PROSE_IDS;
  }

  let found: ProseId[] | undefined;
  let hasLoose = false;

  // 1. GitHub PR/issue references (`PROSE_HASH`).
  if (githubEnabled && (preScannedFlags === undefined || (preScannedFlags & PROSE_HASH) !== 0)) {
    const refs = githubReferences(text, options.repository ?? NO_REPOSITORY, "pull", true);
    if (refs.length > 0) {
      found = [];
      for (let i = 0; i < refs.length; i += 1) {
        const ref = refs[i]!;
        const entry: ProseId = { ...ref, kind: "reference" };
        found.push(entry);
        if (!hasLoose && (ref.bare || !ref.text.includes("/"))) hasLoose = true;
      }
    }
  }

  // 2. Child helpers/subagents (priority over bare commit SHAs).
  if (hasHelpers) {
    const refs = helperReferences(text, options.helpers!);
    if (refs.length > 0) {
      hasLoose = true;
      if (!found) {
        found = [];
        for (let i = 0; i < refs.length; i += 1) {
          found.push({ ...refs[i]!, kind: "helper", href: "" });
        }
      } else {
        for (let i = 0; i < refs.length; i += 1) {
          found.push({ ...refs[i]!, kind: "helper", href: "" });
        }
      }
    }
  }

  // 3. Commit SHAs (`PROSE_HEX_SHA`).
  if (githubEnabled && (preScannedFlags === undefined || (preScannedFlags & PROSE_HEX_SHA) !== 0)) {
    const commits = options.quietCommits
      ? quietCommitReferences(text, found ?? EMPTY_PROSE_IDS, options.repository)
      : commitReferences(text, options.repository);
    if (commits.length > 0) {
      hasLoose = true;
      const quiet = Boolean(options.quietCommits);
      if (!found) {
        found = [];
        for (let i = 0; i < commits.length; i += 1) {
          found.push({ ...commits[i]!, kind: "commit", quiet });
        }
      } else {
        for (let i = 0; i < commits.length; i += 1) {
          found.push({ ...commits[i]!, kind: "commit", quiet });
        }
      }
    }
  }

  // 4. Nightly builds and Actions runs (`PROSE_RUN_DIGITS`).
  if (githubEnabled && (preScannedFlags === undefined || (preScannedFlags & PROSE_RUN_DIGITS) !== 0)) {
    const before = found;
    const repoArg =
      before && before.length > 0
        ? (at: number) => repositoryBefore(at, before) ?? options.repository
        : options.repository;
    const runs = runReferences(text, repoArg);
    if (runs.length > 0) {
      hasLoose = true;
      if (!found) {
        found = [];
        for (let i = 0; i < runs.length; i += 1) {
          found.push({ ...runs[i]!, kind: "run" });
        }
      } else {
        for (let i = 0; i < runs.length; i += 1) {
          found.push({ ...runs[i]!, kind: "run" });
        }
      }
    }
  }

  if (!found) return EMPTY_PROSE_IDS;

  const spans =
    hasLoose && (preScannedFlags === undefined || (preScannedFlags & PROSE_SLASH) !== 0) ? textLinks(text) : [];
  const hasSpans = spans.length > 0;
  const allowBare = options.bare !== false;

  // Filter out disallowed bare refs and ids inside URLs/paths.
  let write = 0;
  for (let i = 0; i < found.length; i += 1) {
    const id = found[i]!;
    if (!isReferenceInLinks(id)) {
      if (!allowBare && id.kind === "reference" && id.bare) continue;
      if (hasSpans && overlapsAnySpan(id, spans)) continue;
    }
    found[write] = id;
    write += 1;
  }
  if (write === 0) return EMPTY_PROSE_IDS;
  found.length = write;

  if (write === 1) return found;

  // Sort by ascending start (preserving priority order for equal starts via JS stable sort).
  found.sort((a, b) => a.start - b.start);

  // Drop overlapping matches (exact parity with `index === 0 || id.start >= all[index - 1]!.end`).
  let keep = 1;
  for (let i = 1; i < found.length; i += 1) {
    if (found[i]!.start >= found[i - 1]!.end) {
      found[keep] = found[i]!;
      keep += 1;
    }
  }
  found.length = keep;
  return found;
}
