/** GitHub issue and pull request references written in prose. */
export type GithubReference = {
  start: number;
  end: number;
  text: string;
  href: string;
  /** A bare `#N`, which named no repository: its number (`href` is `repository`'s). */
  bare?: number;
  /** `name #N` with a name no known repository has (`dev-notes #12`): the name, for the
   *  transcript to resolve; `href` is empty, and with no repository of that name it is text. */
  named?: string;
};

// Not after a word, a path or URL (`x.com/#12`) or an HTML entity (`&#123;`). GitHub numbers
// start at 1 and have at most ten digits (the pull request card's rule), so `#0`, `#012` and
// `#12345678901` are not references.
// A short name glued to the `#` (`cmux#12`) is a reference only when the
// caller takes aliases and it is a known one (REPOSITORY_ALIASES); any other word glued to a `#`
// (`foo#12`, `F#7`) stays text.
// A name one space before the `#` (`dev-notes #12`, `hq #12`, `owner/repo #12`) names the
// repository too (Leo 2026-12-05, of "dev-notes #19225" drawn as cmux#19225: "wrong repo
// attribution"); a name never ends in a dot, so "e.g. #12" is a bare number.
const REFERENCE =
  /(?<![\w./&-])(?:(?<repository>[A-Za-z0-9][A-Za-z0-9_.-]*\/[A-Za-z0-9][A-Za-z0-9_.-]*)(?<qualifiedNumber>#[1-9][0-9]{0,9})|(?<alias>[A-Za-z][A-Za-z0-9-]*)(?<aliasNumber>#[1-9][0-9]{0,9})|(?<spaced>[A-Za-z0-9](?:[A-Za-z0-9_.-]*[A-Za-z0-9_])?(?:\/[A-Za-z0-9](?:[A-Za-z0-9_.-]*[A-Za-z0-9_])?)?) (?<spacedNumber>#[1-9][0-9]{0,9})|(?<bareNumber>#[1-9][0-9]{0,9}))(?![\w])/g;

/// Whether a word before ` #N` is shaped like a repository's name and not like prose: it has a
/// letter and a dash, an underscore, a dot or a digit (`dev-notes`, `next.js`, `v2_tools`),
/// where "PR #12", "issue #12", "fixes #12" and "step 3 #12" do not. An unknown one makes its `#N`
/// text, not the folder's link.
const REPOSITORY_SHAPED = /[-_.0-9]/;

/// The repositories an agent reply may name by their short name (`cmux#123`): cmux's own, which
/// every user of the app has reason to name. No team's own repositories are here: a person's `hq#12`
/// or `lw#3` is theirs, not a link to ours (Leo 2026-11-26: "identify all the weird opinoinated
/// fleet things we shipped into the app and remove them"). A name two of them share would name
/// neither, and is left out (shortNames).
export const KNOWN_REPOSITORIES: readonly string[] = ["manaflow-ai/cmux"];

/// Each repository's name, when no other repository in `repositories` has it.
export function shortNames(repositories: readonly string[]): Map<string, string> {
  const out = new Map<string, string>();
  const shared = new Set<string>();
  for (const repository of repositories) {
    const name = repository.slice(repository.indexOf("/") + 1).toLowerCase();
    if (out.has(name)) shared.add(name);
    else out.set(name, repository);
  }
  for (const name of shared) out.delete(name);
  return out;
}

/// Short repository names agents write in place of `owner/repo` (`cmux#12`), in agent replies only.
export const REPOSITORY_ALIASES: ReadonlyMap<string, string> = shortNames(KNOWN_REPOSITORIES);

/// Words an abbreviation never is: prose glued to a number ("PR#12", "CI#3") stays prose.
const NOT_ABBREVIATIONS = new Set(["pr", "ci", "id", "no", "nr", "gh", "is", "it", "issue", "pull", "run", "build"]);

/// The short forms a dashed repository name is written as (Leo 2026-12-07, of "hq#50346" and
/// "cmux-infra#1470" drawn as text: "i feel like the chat should be able to predict them tho"):
/// its last word (`cmuxterm-hq` is `hq`, `cmux-infra` is `infra`) and its initials
/// (`leo-workspace` is `lw`). Derived from the person's own repositories, never a list in the app.
export function abbreviations(name: string): string[] {
  const words = name.toLowerCase().split(/[-_.]/).filter(Boolean);
  if (words.length < 2) return [];
  const out = [words.at(-1)!, words.map((word) => word[0]).join("")];
  return [...new Set(out)].filter((short) => short.length >= 2 && !NOT_ABBREVIATIONS.has(short));
}

/// Each abbreviation (abbreviations) of `repositories` that exactly one of them has and that is no
/// repository's own name: two repositories that shorten alike are named by neither.
export function abbreviationNames(repositories: readonly string[]): Map<string, string> {
  const full = new Set(repositories.map((repository) => repository.slice(repository.indexOf("/") + 1).toLowerCase()));
  const out = new Map<string, string>();
  const shared = new Set<string>();
  for (const repository of repositories)
    for (const short of abbreviations(repository.slice(repository.indexOf("/") + 1))) {
      if (full.has(short)) continue;
      const kept = out.get(short);
      if (kept && kept.toLowerCase() !== repository.toLowerCase()) shared.add(short);
      else out.set(short, repository);
    }
  for (const short of shared) out.delete(short);
  return out;
}

/// The GitHub repositories of this machine's folders (`project.list`'s and each chat folder's
/// `origin`), which name their own short names (`hq#12`, `dev-notes #12`): the person's own
/// checkouts, never a list shipped in the app. Only added to while the page lives.
const machineRepositories = new Set<string>();
let machineAliases: ReadonlyMap<string, string> = REPOSITORY_ALIASES;
/// This machine's repositories by abbreviation (`hq#12` for `cmuxterm-hq`), after their full names.
let machineAbbreviations: ReadonlyMap<string, string> = new Map();
/// Bumped each time the names change, for drawn messages to read their references again
/// (repositoryNamesVersion): history drawn before the names arrived links once they do.
let namesVersion = 0;
const namesListeners = new Set<() => void>();
/// Names two of them share (`a/tools`, `b/tools`): `tools #3` names neither, so it is text.
let sharedNames: ReadonlySet<string> = new Set();

/// Adds this machine's repositories (`owner/repo`) to the short names agent replies may use. A name
/// two of them (or one and a KNOWN_REPOSITORIES one) share names neither: its `#N` stays text.
export function rememberRepositories(repositories: Iterable<string | undefined>): void {
  let added = false;
  for (const repository of repositories) {
    if (!repository || !/^[A-Za-z0-9][\w.-]*\/[A-Za-z0-9][\w.-]*$/.test(repository)) continue;
    const key = repository.toLowerCase();
    if ([...machineRepositories].some((known) => known.toLowerCase() === key)) continue;
    machineRepositories.add(repository);
    added = true;
  }
  if (!added) return;
  const all = [...KNOWN_REPOSITORIES];
  for (const repository of machineRepositories)
    if (!all.some((known) => known.toLowerCase() === repository.toLowerCase())) all.push(repository);
  machineAliases = shortNames(all);
  machineAbbreviations = abbreviationNames(all);
  const names = all.map((repository) => repository.slice(repository.indexOf("/") + 1).toLowerCase());
  sharedNames = new Set(names.filter((name, index) => names.indexOf(name) !== index));
  namesVersion += 1;
  for (const listener of namesListeners) listener();
}

/// Subscribes to the names' changes (useSyncExternalStore), with the version to compare.
export function subscribeRepositoryNames(listener: () => void): () => void {
  namesListeners.add(listener);
  return () => void namesListeners.delete(listener);
}
export const repositoryNamesVersion = (): number => namesVersion;

/// The short names agent replies may use: cmux's and this machine's (rememberRepositories).
export const repositoryAliases = (): ReadonlyMap<string, string> => machineAliases;

/// This machine's repositories (rememberRepositories), with cmux's: whose owners a bare
/// `name#N` is looked up under (bareReferences.ts ownerCandidates).
export const machineRepositoryList = (): readonly string[] => [...KNOWN_REPOSITORIES, ...machineRepositories];

/// The repository a short name (`cmux`, `hq`, `cmux-infra`) names on this machine: one whose own
/// name it is, else the one it abbreviates; undefined when none, or two, have it.
function machineRepositoryNamed(name: string): string | undefined {
  const key = name.toLowerCase();
  if (sharedNames.has(key)) return undefined;
  return machineAliases.get(key) ?? machineAbbreviations.get(key);
}

/** Forgets the machine's repositories (tests). */
export function forgetRepositories(): void {
  machineRepositories.clear();
  machineAliases = REPOSITORY_ALIASES;
  machineAbbreviations = new Map();
  sharedNames = new Set();
}

/**
 * Finds explicit `owner/repo#123` and, when known, bare `#123` references. `kind` picks the
 * address: `issues` (the markdown editor) or `pull` (agent replies, whose chips open the pull
 * request card); GitHub redirects either to the other when the number is the other kind.
 * `aliases`: also `cmux#123`, this machine's repositories' short names (repositoryAliases) and
 * `name #123` (agent replies). A `name #123` whose name is no known repository's: a word like a
 * repository's name (REPOSITORY_SHAPED) is kept with its name in `named` and no `href`, for the
 * transcript's evidence to resolve (BareReferenceChip), else text; a prose word ("PR #12") leaves
 * a bare `#12`. Without `aliases`, a repository-shaped unknown name's `#N` is text.
 */
export function githubReferences(
  text: string,
  repository?: string,
  kind: "issues" | "pull" = "issues",
  aliases = false,
): GithubReference[] {
  const out: GithubReference[] = [];
  for (const match of text.matchAll(REFERENCE)) {
    const groups = match.groups!;
    const start = match.index!;
    const end = start + match[0].length;
    const spaced = groups.spaced;
    if (spaced !== undefined) {
      const number = groups.spacedNumber!.slice(1);
      const shaped = /[A-Za-z]/.test(spaced) && REPOSITORY_SHAPED.test(spaced);
      // `owner/repo #N`; "and/or #12" and "PR/issue #12" are prose.
      const known = spaced.includes("/")
        ? shaped || machineRepositories.has(spaced)
          ? spaced
          : undefined
        : aliases
          ? machineRepositoryNamed(spaced)
          : undefined;
      if (known) {
        out.push({ start, end, text: match[0], href: `https://github.com/${known}/${kind}/${number}` });
      } else if (aliases && sharedNames.has(spaced.toLowerCase())) {
        // Two of this machine's repositories have the name: neither is meant more.
        continue;
      } else if (shaped && !spaced.includes("/")) {
        if (aliases) out.push({ start, end, text: match[0], href: "", bare: Number(number), named: spaced });
      } else if (repository) {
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
    const alias = groups.alias;
    const repo = alias ? (aliases ? machineRepositoryNamed(alias) : undefined) : (groups.repository ?? repository);
    if (!repo) {
      // `cmux-infra#1470` with no repository of that name on this machine: kept with its name, for
      // the transcript and the person's organizations to resolve (BareReferenceChip); it links only
      // to a repository that has that pull request. A plain word glued to a number (`foo#12`) is text.
      if (alias && aliases && /[A-Za-z]/.test(alias) && REPOSITORY_SHAPED.test(alias))
        out.push({
          start,
          end,
          text: match[0],
          href: "",
          bare: Number(groups.aliasNumber!.slice(1)),
          named: alias,
        });
      continue;
    }
    const number = groups.qualifiedNumber ?? groups.aliasNumber ?? groups.bareNumber;
    if (!number) continue;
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

/** A commit written in prose: `owner/repo@<sha>`, or a bare SHA when the repository is known. */
export type CommitReference = GithubReference & { sha: string };

// 7 to 40 lowercase hex characters with at least one digit and one letter (git's short and full
// forms; `deadbeef`, `1234567` and `facade` stay words), not glued to a word, a path, a `#` color,
// a `0x` number or a `sha256:` digest (64 characters, past the 40 cap anyway).
const COMMIT =
  /(?<![\w./#&:@-])(?:(?<repository>[A-Za-z0-9][A-Za-z0-9_.-]*\/[A-Za-z0-9][A-Za-z0-9_.-]*)@)?(?<sha>(?=[0-9a-f]*[a-f])(?=[0-9a-f]*[0-9])[0-9a-f]{7,40})(?![\w-])/g;

/** Commits in `text`, linked to their GitHub page; a bare SHA needs `repository`, unless `bare`
 * keeps it with an empty `href` (an agent's message draws every SHA the same quiet way). */
export function commitReferences(text: string, repository?: string, bare = false): CommitReference[] {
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

/** Nightly builds and Actions runs in `text`, linked to their run's page (`/attempts/N` past the
 * first). A build is cmux's nightly's (NIGHTLY_REPOSITORY); a run needs `repository`, or the one
 * it gives for the run's offset in `text`. Only the number is the link; the word before it stays
 * prose. */
export function runReferences(
  text: string,
  repository?: string | ((at: number) => string | undefined),
): RunReference[] {
  if (!/build|nightly|run/i.test(text)) return [];
  const out: RunReference[] = [];
  for (const match of text.matchAll(RUN)) {
    const number = match.groups!.number!;
    const build = !/run/i.test(match.groups!.word!);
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
