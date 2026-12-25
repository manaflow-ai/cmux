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
import { textLinks } from "../chips/paths";
import { helperReferences, type HelperLinkIndex, type HelperReference } from "./helperLinks";
import { PROSE_HASH, PROSE_HEX_SHA, PROSE_IDS_MASK, PROSE_RUN_DIGITS } from "./proseScan";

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

type IdKind = {
  /** Bitmask from `scanProseFlags` required before calling `find` (0 = always run when enabled). */
  flag: number;
  /** The ids of this kind in `text`; `before` holds the kinds listed above it, found first. */
  find: (text: string, options: ProseIdOptions, before: readonly ProseId[]) => ProseId[];
  /** Whether an id may stand inside a URL or a path, which then keeps it (`?v=3a7bd3e2`). */
  inLinks: (id: ProseId) => boolean;
};

// Bare `#N` with no repository still goes to BareReferenceChip, which links it only when the
// transcript names its repository.
const NO_REPOSITORY = "-/-";

const EMPTY_PROSE_IDS: ProseId[] = [];

const ID_KINDS: readonly IdKind[] = [
  {
    flag: PROSE_HASH,
    // `owner/repo#N`, `hq#N`, `#N`: a pull request address, so the chip opens the pull request card
    // (an issue redirects there). Only `owner/repo#N` is whole in a URL's text; `?repo=cmux#3` is not.
    find: (text, { repository, github }) => {
      if (github === false) return EMPTY_PROSE_IDS;
      const refs = githubReferences(text, repository ?? NO_REPOSITORY, "pull", true);
      return refs.length ? refs.map((ref) => ({ ...ref, kind: "reference" })) : EMPTY_PROSE_IDS;
    },
    inLinks: (id) => id.kind === "reference" && !id.bare && id.text.includes("/"),
  },
  {
    flag: 0,
    // A child helper/subagent id (full UUID or unique >=7-char hex prefix) takes priority over
    // bare GitHub commit SHA auto-linking so running helpers open inside cmux instead of GitHub.
    find: (text, { helpers }) => {
      if (!helpers?.targets.length) return EMPTY_PROSE_IDS;
      const refs = helperReferences(text, helpers);
      return refs.length ? refs.map((ref) => ({ ...ref, kind: "helper", href: "" })) : EMPTY_PROSE_IDS;
    },
    inLinks: () => false,
  },
  {
    flag: PROSE_HEX_SHA,
    // `abc1234`, `owner/repo@abc1234`: the commit's GitHub page.
    find: (text, { repository, quietCommits, github }, before) => {
      if (github === false) return EMPTY_PROSE_IDS;
      const commits = quietCommits
        ? quietCommitReferences(
            text,
            before.filter((id) => id.kind === "reference"),
            repository,
          )
        : commitReferences(text, repository);
      return commits.length
        ? commits.map((commit) => ({ ...commit, kind: "commit", quiet: Boolean(quietCommits) }))
        : EMPTY_PROSE_IDS;
    },
    inLinks: () => false,
  },
  {
    flag: PROSE_RUN_DIGITS,
    // `build 4270949510401`, `nightly 4270949510401`, `run 42709495104`: the run's page. A run is
    // the repository's the nearest reference before it names (`cmux#1 failed in run N`), else the
    // chat's.
    find: (text, { repository, github }, before) => {
      if (github === false) return EMPTY_PROSE_IDS;
      const repoArg = before.length ? (at: number) => repositoryBefore(at, before) ?? repository : repository;
      const runs = runReferences(text, repoArg);
      return runs.length ? runs.map((run) => ({ ...run, kind: "run" })) : EMPTY_PROSE_IDS;
    },
    inLinks: () => false,
  },
];

/** The ids in `text` to link, in reading order, none overlapping another and none inside a URL or
 * a path (unless its kind is whole there). */
export function proseIds(text: string, options: ProseIdOptions = {}, preScannedFlags?: number): ProseId[] {
  if (
    preScannedFlags !== undefined &&
    !options.helpers?.targets.length &&
    (options.github === false || (preScannedFlags & PROSE_IDS_MASK) === 0)
  ) {
    return EMPTY_PROSE_IDS;
  }
  let found: ProseId[] | undefined;
  for (const kind of ID_KINDS) {
    if (preScannedFlags !== undefined && kind.flag !== 0 && (preScannedFlags & kind.flag) === 0) continue;
    const items = kind.find(text, options, found ?? EMPTY_PROSE_IDS);
    if (!items.length) continue;
    if (!found) found = [...items];
    else found.push(...items);
  }
  if (!found) return EMPTY_PROSE_IDS;
  const loose = found.filter((id) => !ID_KINDS.some((kind) => kind.inLinks(id)));
  const spans = loose.length ? textLinks(text) : [];
  const outside = (id: ProseId) => !spans.some((span) => id.start < span.end && span.start < id.end);
  return found
    .filter((id) => {
      if (ID_KINDS.some((kind) => kind.inLinks(id))) return true;
      if (id.kind === "reference" && id.bare && options.bare === false) return false;
      return outside(id);
    })
    .sort((a, b) => a.start - b.start)
    .filter((id, index, all) => index === 0 || id.start >= all[index - 1]!.end);
}

/** The repository the last reference ending before `at` names. */
function repositoryBefore(at: number, before: readonly ProseId[]): string | undefined {
  const reference = before.filter((id) => id.kind === "reference" && id.end <= at).at(-1);
  const repo = reference ? /^https:\/\/github\.com\/([^/]+\/[^/]+)\//.exec(reference.href)?.[1] : undefined;
  return repo === NO_REPOSITORY ? undefined : repo;
}

/// Every commit SHA in `text` (an agent's message): each links to its commit in the repository it
/// names (`owner/repo@sha`), else that of the nearest reference before it in the same text
/// (`hq#2563 (db0677c6)` is a cmuxterm-hq commit), else `repository`; with none it is text.
function quietCommitReferences(text: string, issues: readonly ProseId[], repository?: string): CommitReference[] {
  return commitReferences(text, undefined, true).map((commit) => {
    if (commit.href) return commit;
    const before = issues.filter((issue) => issue.end <= commit.start).at(-1);
    const repo = before ? /^https:\/\/github\.com\/([^/]+\/[^/]+)\//.exec(before.href)?.[1] : repository;
    const text = commit.sha.length > 10 ? commit.sha.slice(0, 8) : commit.text;
    return repo ? { ...commit, text, href: `https://github.com/${repo}/commit/${commit.sha}` } : { ...commit, text };
  });
}
