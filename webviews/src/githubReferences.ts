import { rememberRepository, resetGithubRefs, scanReferences } from "./githubRefsStore";

/** GitHub issue and pull request references written in prose. */
export type GithubReference = {
  start: number;
  end: number;
  text: string;
  href: string;
  /** A bare `#N`, which named no repository: its number (`href` is `repository`'s). */
  bare?: number;
};

// Not after a word, a path or URL (`x.com/#12`) or an HTML entity (`&#123;`). GitHub numbers
// start at 1 and have at most ten digits (the pull request card's rule), so `#0`, `#012` and
// `#12345678901` are not references; a word glued to the `#` (`foo#12`, `F#7`) stays text.
// A name one space before the `#` (`dev-notes #12`, `owner/repo #12`) names the repository too
// (Leo 2026-12-05, of "dev-notes #19225" drawn as cmux#19225: "wrong repo attribution"); a name
// never ends in a dot, so "e.g. #12" is a bare number.
const REFERENCE =
  /(?<![\w./&-])(?:(?<repository>[A-Za-z0-9][A-Za-z0-9_.-]*\/[A-Za-z0-9][A-Za-z0-9_.-]*)(?<qualifiedNumber>#[1-9][0-9]{0,9})|(?<spaced>[A-Za-z0-9](?:[A-Za-z0-9_.-]*[A-Za-z0-9_])?(?:\/[A-Za-z0-9](?:[A-Za-z0-9_.-]*[A-Za-z0-9_])?)?) (?<spacedNumber>#[1-9][0-9]{0,9})|(?<bareNumber>#[1-9][0-9]{0,9}))(?![\w])/g;

/// Whether a word before ` #N` is shaped like a repository's name and not like prose: it has a
/// letter and a dash, an underscore, a dot or a digit (`dev-notes`, `next.js`, `v2_tools`),
/// where "PR #12", "issue #12", "fixes #12" and "step 3 #12" do not. An unknown one makes its `#N`
/// text, not the folder's link.
const REPOSITORY_SHAPED = /[-_.0-9]/;
const HAS_ASCII_LETTER = /[A-Za-z]/;
const REPOSITORY_FORMAT = /^[A-Za-z0-9][\w.-]*\/[A-Za-z0-9][\w.-]*$/;

/// The GitHub repositories of this machine's folders (`project.list`'s and each chat folder's
/// `origin`): the person's own checkouts, never a list shipped in the app. Agent replies read their
/// short names from the store (githubRefsStore.ts).
const machineRepositories = new Set<string>();

/// Adds this machine's repositories (`owner/repo`) to the store's known ones.
export function rememberRepositories(repositories: Iterable<string | undefined>): void {
  for (const repository of repositories) {
    if (!repository || !REPOSITORY_FORMAT.test(repository)) continue;
    if (machineRepositories.has(repository)) continue;
    machineRepositories.add(repository);
    rememberRepository(repository);
  }
}

/** Forgets the machine's repositories (tests). */
export function forgetRepositories(): void {
  machineRepositories.clear();
  resetGithubRefs();
}

/**
 * Finds explicit `owner/repo#123` and, when known, bare `#123` references. `kind` picks the
 * address: `issues` (the markdown editor) or `pull` (agent replies, whose chips open the pull
 * request card); GitHub redirects either to the other when the number is the other kind.
 * `aliases`: agent replies, read by the store (knownReferences). Without it, a `name #123` whose
 * name is repository-shaped is text, and a prose word ("PR #12") leaves a bare `#12`.
 */
export function githubReferences(
  text: string,
  repository?: string,
  kind: "issues" | "pull" = "issues",
  aliases = false,
): GithubReference[] {
  if (!text.includes("#")) return [];
  if (aliases) return knownReferences(text, repository, kind);
  const out: GithubReference[] = [];
  for (const match of text.matchAll(REFERENCE)) {
    const groups = match.groups!;
    const start = match.index!;
    const end = start + match[0].length;
    const spaced = groups.spaced;
    if (spaced !== undefined) {
      const number = groups.spacedNumber!.slice(1);
      const shaped = HAS_ASCII_LETTER.test(spaced) && REPOSITORY_SHAPED.test(spaced);
      // `owner/repo #N`; "and/or #12" and "PR/issue #12" are prose.
      if (spaced.includes("/") && (shaped || machineRepositories.has(spaced))) {
        out.push({ start, end, text: match[0], href: `https://github.com/${spaced}/${kind}/${number}` });
      } else if (repository && !shaped) {
        // A prose word: the `#N` alone is a bare reference.
        const at = end - number.length - 1;
        out.push({
          start: at,
          end,
          text: match[0].slice(at - start),
          href: `https://github.com/${repository}/${kind}/${number}`,
          bare: Number(number),
        });
      }
      continue;
    }
    const repo = groups.repository ?? repository;
    const number = groups.qualifiedNumber ?? groups.bareNumber;
    if (!repo || !number) continue;
    out.push({
      start,
      end,
      text: match[0],
      href: `https://github.com/${repo}/${kind}/${number.slice(1)}`,
      ...(groups.bareNumber ? { bare: Number(number.slice(1)) } : {}),
    });
  }
  return out;
}

/// An agent reply's references, read by the chat's known references (githubRefsStore.ts, Rust
/// cmux-github-refs): `owner/repo#N`, a seen repository's short name (`hq#12`, `cmux-infra #12`) and
/// a bare `#N` after one in the same sentence or list are that repository's (Leo 2026-12-09, of
/// "cmux-infra #3580 and #3095" drawn as cmuxterm-hq#3095: "this was erroneously marked hq instead
/// of infra"). Any other bare `#N` is `bare`, for BareReferenceChip to resolve from the chat's
/// evidence, and needs `repository` (the caller's own) to be kept; an unknown name's `#N` is text.
function knownReferences(text: string, repository: string | undefined, kind: "issues" | "pull"): GithubReference[] {
  const out: GithubReference[] = [];
  for (const ref of scanReferences(text)) {
    const written = text.slice(ref.start, ref.end);
    if (ref.repository)
      out.push({
        start: ref.start,
        end: ref.end,
        text: written,
        href: `https://github.com/${ref.repository}/${kind}/${ref.number}`,
      });
    else if (repository)
      out.push({
        start: ref.start,
        end: ref.end,
        text: written,
        href: `https://github.com/${repository}/${kind}/${ref.number}`,
        bare: ref.number,
      });
  }
  return out;
}

/** A commit written in prose: `owner/repo@<sha>`, or a bare SHA when the repository is known. */
export type CommitReference = GithubReference & { sha: string };

// 7 to 40 lowercase hex characters with at least one digit and one letter (git's short and full
// forms; `deadbeef`, `1234567` and `facade` stay words), not glued to a word, a path, a `#` color,
// a `0x` number or a `sha256:` digest (64 characters, past the 40 cap anyway).
const COMMIT =
  /(?<![\w./#&:@-])(?:(?<repository>[A-Za-z0-9][A-Za-z0-9_.-]*\/[A-Za-z0-9][A-Za-z0-9_.-]*)@)?(?<sha>(?=[0-9a-f]*[a-f])(?=[0-9a-f]*[0-9])[0-9a-f]{7,40})(?![\w-])/g;

/** Commits in `text`, linked to their GitHub page; a bare SHA needs `repository`, unless `bare`
 * keeps it with an empty `href` (an agent's message draws every SHA the same quiet way). */
function hasHexShaCandidate(text: string): boolean {
  const len = text.length;
  let hexRun = 0;
  let hasDigit = false;
  let hasAlpha = false;
  for (let i = 0; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c >= 48 && c <= 57) {
      hexRun += 1;
      hasDigit = true;
      if (hexRun >= 7 && hasAlpha) return true;
    } else if (c >= 97 && c <= 102) {
      hexRun += 1;
      hasAlpha = true;
      if (hexRun >= 7 && hasDigit) return true;
    } else {
      hexRun = 0;
      hasDigit = false;
      hasAlpha = false;
    }
  }
  return false;
}

export function commitReferences(text: string, repository?: string, bare = false): CommitReference[] {
  if (text.length < 7 || (!repository && !bare && !text.includes("@")) || !hasHexShaCandidate(text)) return [];
  const out: CommitReference[] = [];
  for (const match of text.matchAll(COMMIT)) {
    const repo = match.groups?.repository ?? repository;
    const sha = match.groups!.sha!;
    if (!repo && !bare) continue;
    out.push({
      start: match.index!,
      end: match.index! + match[0].length,
      text: match[0],
      sha,
      href: repo ? `https://github.com/${repo}/commit/${sha}` : "",
    });
  }
  return out;
}

/** A GitHub Actions run written in prose: `build N` (a nightly build number) or `run N`. */
export type RunReference = GithubReference & { source: "build" | "run"; run: number; attempt: number };

/// The repository whose nightly workflow mints build numbers (`.github/workflows/nightly.yml`,
/// "Fix this run's build number"): a build is that run's id followed by its attempt as two digits,
/// so build 4270949510401 is attempt 1 of run 42709495104. Only cmux's nightly writes them, so a
/// build links there whatever repository the chat is in.
export const NIGHTLY_REPOSITORY = "manaflow-ai/cmux";

// The word that says what the number is, then the number, whole: `build 4270949510401`, `nightly
// 4270949510401`, `nightly-next build #4270949510401`, `run 42709495104`, `rerun 42709495104`,
// `run id: 42709495104`. A run id is 9 to 12 digits (GitHub's have passed a billion since 2021), a
// build one more run id and its attempt (01 to 99), so `build 2026`, `run 3 tests` and `build
// 1.2.3` stay text. Not after a word (`prebuild`), a path or a URL, not before a word, a dash or
// a decimal (`run 123456789-1`, `build 12345678901.5`).
const RUN =
  /(?<![\w./#&:@-])(?<word>nightly(?:-next)?(?:\s+build)?|build|(?:re)?run(?:\s+id)?)(?<gap>:?\s+#?)(?<number>[1-9][0-9]{8,13})(?![\w-]|[.,]\d)/gi;
const RUN_WORD_HINT = /build|nightly|run/i;
const RUN_DIGITS_HINT = /[1-9][0-9]{8}/;
const HAS_RUN_WORD = /run/i;

/** Nightly builds and Actions runs in `text`, linked to their run's page (`/attempts/N` past the
 * first). A build is cmux's nightly's (NIGHTLY_REPOSITORY); a run needs `repository`, or the one
 * it gives for the run's offset in `text`. Only the number is the link; the word before it stays
 * prose. */
export function runReferences(
  text: string,
  repository?: string | ((at: number) => string | undefined),
): RunReference[] {
  if (text.length < 13 || !RUN_DIGITS_HINT.test(text) || !RUN_WORD_HINT.test(text)) return [];
  const out: RunReference[] = [];
  for (const match of text.matchAll(RUN)) {
    const number = match.groups!.number!;
    const build = !HAS_RUN_WORD.test(match.groups!.word!);
    let run = number;
    let attempt = 1;
    if (build) {
      // A run id and its attempt: 11 to 14 digits, the attempt never 00.
      if (number.length < 11 || number.endsWith("00")) continue;
      run = number.slice(0, -2);
      attempt = Number(number.slice(-2));
    } else if (number.length > 12) continue;
    const start = match.index! + match.groups!.word!.length + match.groups!.gap!.length;
    const repo = build ? NIGHTLY_REPOSITORY : typeof repository === "function" ? repository(start) : repository;
    if (!repo) continue;
    out.push({
      start,
      end: start + number.length,
      text: number,
      source: build ? "build" : "run",
      run: Number(run),
      attempt,
      href: `https://github.com/${repo}/actions/runs/${run}${attempt > 1 ? `/attempts/${attempt}` : ""}`,
    });
  }
  return out;
}

// A fenced block (to its closing fence, or the end of an unfinished one) and a code span.
const CODE = /^[ \t]*(`{3,}|~{3,})[\s\S]*?(?:^[ \t]*\1|(?![\s\S]))|(`+)[^`]*?\2/gm;
// github.com's own pages, whose first segment is not an owner (`gh auth login` prints
// github.com/login/device).
const NOT_OWNERS = new Set([
  "about",
  "apps",
  "codespaces",
  "collections",
  "contact",
  "customer-stories",
  "enterprise",
  "enterprises",
  "explore",
  "features",
  "issues",
  "join",
  "login",
  "logout",
  "marketplace",
  "new",
  "notifications",
  "orgs",
  "organizations",
  "pricing",
  "pulls",
  "search",
  "security",
  "settings",
  "site",
  "sponsors",
  "topics",
  "trending",
  "users",
]);
const GITHUB_URL = /(?<![\w.-])(?:https?:\/\/)?(?:www\.)?github\.com\/([A-Za-z0-9][\w.-]*\/[A-Za-z0-9][\w.-]*)/g;
/** Whether `owner` (an address's first segment) can be an owner, not one of github.com's own pages. */
export const isGithubOwner = (owner: string) => !NOT_OWNERS.has(owner.toLowerCase());

/** The repository `text` mentions last in prose (`owner/repo#N` or a github.com address). */
export function mentionedRepository(text: string): string | undefined {
  if (!text.includes("#") && !text.includes("github.com")) return undefined;
  const prose = text.replace(CODE, " ");
  let at = -1;
  let repository: string | undefined;
  for (const ref of githubReferences(prose)) {
    at = ref.start;
    repository = ref.text.slice(0, ref.text.indexOf("#")).trim();
  }
  for (const match of prose.matchAll(GITHUB_URL)) {
    if (match.index! < at || NOT_OWNERS.has(match[1]!.split("/")[0]!.toLowerCase())) continue;
    at = match.index!;
    repository = match[1]!.replace(/\.+$/, "").replace(/\.git$/, "");
  }
  return repository;
}

/** The repository the latest of `texts` that mentions one mentions (mentionedRepository). */
export function latestMentionedRepository(texts: readonly (string | undefined)[]): string | undefined {
  for (let index = texts.length - 1; index >= 0; index--) {
    const repository = texts[index] ? mentionedRepository(texts[index]!) : undefined;
    if (repository) return repository;
  }
  return undefined;
}
