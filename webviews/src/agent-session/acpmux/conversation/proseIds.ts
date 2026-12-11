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

/** One id in prose: a pull request or issue, a commit, a nightly build or Actions run, or an agent
 *  name. A `pending` commit (a bare SHA) or agent is drawn as what the chat's known ids say
 *  (TextIdChip.tsx), never guessed: a hex word is no commit until something says so. `fallback` is
 *  the repository a pending commit takes when the store names none. */
export type ProseId =
  | ({ kind: "reference" } & GithubReference)
  | ({ kind: "commit"; quiet: boolean; pending?: boolean; written: string; fallback?: string } & CommitReference)
  | ({ kind: "run" } & RunReference)
  | { kind: "agent"; start: number; end: number; text: string };

export type ProseIdOptions = {
  /** The repository a bare id means (the chat's), if any. */
  repository?: string;
  /** An agent's message draws every SHA the same quiet way (proseText.tsx `cv-sha`). */
  quietCommits?: boolean;
  /** Whether a bare `#N` is kept (BareReferenceChip links it from the transcript's evidence). */
  bare?: boolean;
};

type IdKind = {
  /** The ids of this kind in `text`; `before` holds the kinds listed above it, found first. */
  find: (text: string, options: ProseIdOptions, before: readonly ProseId[]) => ProseId[];
  /** Whether an id may stand inside a URL or a path, which then keeps it (`?v=3a7bd3e2`). */
  inLinks: (id: ProseId) => boolean;
};

// Bare `#N` with no repository still goes to BareReferenceChip, which links it only when the
// transcript names its repository.
const NO_REPOSITORY = "-/-";

const ID_KINDS: readonly IdKind[] = [
  {
    // `owner/repo#N`, `hq#N`, `#N`: a pull request address, so the chip opens the pull request card
    // (an issue redirects there). Only `owner/repo#N` is whole in a URL's text; `?repo=cmux#3` is not.
    find: (text, { repository }) =>
      githubReferences(text, repository ?? NO_REPOSITORY, "pull", true).map((ref) => ({ ...ref, kind: "reference" })),
    inLinks: (id) => id.kind === "reference" && !id.bare && id.text.includes("/"),
  },
  {
    // `owner/repo@abc1234`: the commit's GitHub page. A bare `abc1234` is pending: the chat's known
    // ids say whether it is a commit, an agent or text (Leo 2026-12-10: "this shouldn't be linked to
    // the github then").
    find: (text, { repository, quietCommits }, before) =>
      commitReferences(text, undefined, true).map((commit) => {
        const quiet = Boolean(quietCommits);
        if (commit.href) return { ...commit, kind: "commit", quiet, written: commit.text };
        const fallback = quiet
          ? (repositoryBefore(commit.start, before) ?? repository)
          : repository && repository !== NO_REPOSITORY
            ? repository
            : undefined;
        const label = quiet && commit.sha.length > 10 ? commit.sha.slice(0, 8) : commit.text;
        return { ...commit, text: label, kind: "commit", quiet, pending: true, written: commit.text, fallback };
      }),
    inLinks: () => false,
  },
  {
    // `build 4270949510401`, `nightly 4270949510401`, `run 42709495104`: the run's page. A run is
    // the repository's the nearest reference before it names (`cmux#1 failed in run N`), else the
    // chat's.
    find: (text, { repository }, before) =>
      runReferences(text, (at) => repositoryBefore(at, before) ?? repository).map((run) => ({ ...run, kind: "run" })),
    inLinks: () => false,
  },
  {
    // `HOST/NAME` (`cmux34/opus-lane`) and a session's UUID, pending: an agent only when this chat's
    // tool results named it (TextIdChip.tsx); a path or a fraction stays what it is.
    find: (text) => {
      if (!text.includes("/") && !text.includes("-")) return [];
      const out: ProseId[] = [];
      for (const match of text.matchAll(AGENT_NAME)) {
        const value = match[0];
        if (value.includes("/") && (/^\d+\/\d+$/.test(value) || FILE_EXT.test(value))) continue;
        out.push({ kind: "agent", start: match.index!, end: match.index! + value.length, text: value });
      }
      return out;
    },
    inLinks: () => false,
  },
];

/// `HOST/NAME` (acpmux session_name.rs's charset) or a UUID, not glued to a word, path, URL or a
/// file's extension (`src/app.ts` stops before `.ts`, so the extension rule below misses it).
const AGENT_NAME =
  /(?<![\w./:@#&-])(?:[A-Za-z0-9][A-Za-z0-9._-]{0,63}\/[A-Za-z0-9][A-Za-z0-9_:-]*[A-Za-z0-9]|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})(?![\w/-]|\.\w)/g;
/// A file's extension (`src/app.ts`): a path, not a session.
const FILE_EXT = /\.[A-Za-z][A-Za-z0-9]{0,11}$/;

/** The ids in `text` to link, in reading order, none overlapping another and none inside a URL or
 * a path (unless its kind is whole there). */
export function proseIds(text: string, options: ProseIdOptions = {}): ProseId[] {
  const found: ProseId[] = [];
  for (const kind of ID_KINDS) found.push(...kind.find(text, options, found));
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
  const reference = before
    .filter((id): id is Extract<ProseId, { kind: "reference" }> => id.kind === "reference" && id.end <= at)
    .at(-1);
  const repo = reference ? /^https:\/\/github\.com\/([^/]+\/[^/]+)\//.exec(reference.href)?.[1] : undefined;
  return repo === NO_REPOSITORY ? undefined : repo;
}
