// The person's GitHub repositories in the new chat's folder menu, for a Cloud chat (FolderPopover's
// GitHub part). Three host calls, snake_case on the wire like their neighbours:
//   github.status        {}                -> { state: ready | not_connected | unavailable, repos_scope,
//                                              reason?: signed_out | not_configured | unreachable }
//   github.connect       {}                -> { opened: true } (the host opens GitHub, or its sign-in, in the
//                                              browser) | { opened: false } (already connected); refused with
//                                              github.signed_out | github.not_configured | github.unavailable |
//                                              github.connect_failed and a short message
//   github.connect       { add_account }   -> as github.connect: GitHub's account chooser, one more organization
//   (github.status also says `progress`: on_github | finishing | connected | requested, and `account`: where the app's
//   own connect stands, its GitHub page open in the app's panel, so no page of ours needs a click)
//   github.repos.list    { query }         -> { repos: [{ full_name, private, default_branch }], truncated }
// A repository picked as the chat's folder is the folder string `github:owner/name`: the composer
// carries it where a folder path goes (App.tsx `projectDraft`), and the Cloud start sends it as
// `cloud.startChat {cwd}`; the machine clones it.
//
// One small store per page (useSyncExternalStore, as cloudMachines.ts), driven by the menu's own
// events: Add project opening reads the status, and the repositories once it is ready (nothing is read
// before the person asks for them, cmux#53226; the repositories stay as read), Connect to GitHub opens
// GitHub and then reads the status again each time the page becomes the key one (pageKey.ts), until
// it says ready. No timers, no polls.
import { useSyncExternalStore } from "react";
import {
  gitHubCloudSetupPatch,
  persistGitHubCloudSetupChoice,
  readCloudGitHubAuthMode,
  readLocalGitHubAccount,
  type CloudGitHubAuthMode,
  type GitHubCloudSetupChoice,
  type LocalGitHubAccount,
} from "./githubCloudSetup";
import { githubRepository } from "./githubRepository";
import { postNative } from "./native";
import { pageIsKey, watchPageKey } from "./pageKey";
import { translate } from "./i18n";
import { errorMessage } from "./transportErrors";

export type GitHubConnection = "ready" | "not_connected" | "unavailable";
/// Why GitHub is `unavailable`: signed out of the Cloud service, no GitHub App on this Cloud service, or the
/// check did not answer (an older host sends no reason: read as `unreachable`).
export type GitHubUnavailableReason = "signed_out" | "not_configured" | "not_allowed" | "unreachable";
export type GitHubStatus = {
  state: GitHubConnection;
  reposScope: "all" | "selected" | null;
  /// Only while `unavailable`.
  reason?: GitHubUnavailableReason;
  /// Only while `not_connected`, when Connect needs more than its title: the host's words for why (a suspended or
  /// uninstalled App, a link in progress, a connection in error, a link the API refused), the Connect row's second line.
  message?: string;
  pendingApproval?: boolean;
  connecting?: boolean;
  /// Where the app's own connect stands (its GitHub panel, cmux#55885's follow-up): GitHub's page is open in the app,
  /// the app is finishing GitHub's return, it connected `account`, or an organization owner has the request for `account`.
  progress?: GitHubProgress;
  account?: string;
  /// The connection is this Mac's own GitHub login (Cloud v2, cloudV2GitHub.ts): no app of cmux's on GitHub holds
  /// it, so nothing of GitHub's opens to choose repositories or add an organization.
  ownLogin?: boolean;
  /// Persisted `cloud.githubAuthMode` setting (`"unset"` triggers first-time Cloud GitHub setup onboarding).
  githubAuthMode?: CloudGitHubAuthMode;
  /// Persisted `cloud.useMyGitHubLogin` opt-in setting.
  useMyGitHubLogin?: boolean;
  /// Detected local `gh` account on this Mac, if any (shown in the first-time Cloud GitHub setup card).
  localAccount?: LocalGitHubAccount;
};
export type GitHubProgress = "on_github" | "finishing" | "connected" | "requested";
export type GitHubRepo = { fullName: string; private: boolean; defaultBranch: string | null };

/// What the folder menu draws. `status` undefined: not read yet (nothing shows); `not_connected`, or
/// `unavailable` because signed out: one Connect to GitHub row whose click connects (the host opens the
/// install page, or sign-in), its failure on that row, else the status's own `message` (why Connect is needed again). Any other `unavailable` shows no row.
export type GitHubPickerState = {
  status?: GitHubStatus;
  /// The repositories read for `query` (undefined: none read yet).
  repos?: readonly GitHubRepo[];
  query: string | null;
  truncated: boolean;
  loading: boolean;
  /// `github.repos.list` failed with anything but `github.not_connected`: one line with Retry.
  error?: string;
  /// Connect to GitHub opened GitHub: the status is read again each time the page is back, until it
  /// says ready. Not drawn: GitHub's own page is the one wait (#46018).
  waiting: boolean;
  /// `github.connect` was refused: the host's words, the Connect to GitHub row's second line.
  connectError?: string;
  connecting?: boolean;
  rateLimited?: boolean;
  retryAfter?: number;
  /// The repository the person wanted when Connect (or Choose more repositories…) started: what they typed, else the
  /// chosen folder's (`owner/name`). Kept here only, never sent to the host. The next repository list after GitHub
  /// changed answers it: `returned` when listed, `missing` when not (Leo 2026-11-25, github-setup-handoffs).
  wanted?: string;
  /// The wanted repository came back listed: the folder menu picks it once (``GitHubPicker/onTakeReturned``).
  returned?: string;
  /// The wanted repository is still not shared with the app: the GitHub step says how to add it.
  missing?: string;
};

/// The folder menu's handle on the store (a gallery or test passes its own).
export type GitHubPicker = {
  state: GitHubPickerState;
  /// The menu opened: read the status (and the repositories, once it is ready).
  onOpen(): void;
  /// Connect to GitHub, or Choose more repositories…: the host opens GitHub. `want`: the repository the person is
  /// after (typed or chosen; `owner/name`, `github:owner/name` or a github.com URL), picked once it comes back.
  onConnect(want?: string): void;
  /// Add organization: GitHub's account chooser for one more organization, even with one connected already.
  onAddAccount?(): void;
  /// First-time Cloud GitHub setup choice (`"app"` installs the App, `"local"` opts into Mac `gh` proxy, `"none"` skips).
  onSetAuthMode?(choice: GitHubCloudSetupChoice, want?: string): void;
  /// The folder menu picked `returned`: forget it.
  onTakeReturned?(): void;
  /// Read the repositories again for `query` (Enter on a search the loaded page has no match for).
  onSearch(query: string | null): void;
  onRetry(): void;
};

/// A chosen repository as the composer's folder.
export const GITHUB_FOLDER_PREFIX = "github:";

export function githubFolder(fullName: string): string {
  return GITHUB_FOLDER_PREFIX + fullName;
}

/// `owner/name` of a `github:owner/name` folder; undefined for any other folder.
export function githubFolderRepo(folder: string | undefined): string | undefined {
  if (!folder?.startsWith(GITHUB_FOLDER_PREFIX)) return undefined;
  const name = folder.slice(GITHUB_FOLDER_PREFIX.length);
  // Only the short identity: never a URL or a path a host would read as something else.
  return githubRepository(name) === name ? name : undefined;
}

/// An https Git URL picked for a new Cloud chat's folder (`git:URL`, Add project's Git URL with Cloud picked): the
/// Cloud machine clones it, on any host (GitLab too), and nothing of this Mac is copied. The host reads the URL
/// (AgentPaneGitHubFolder, Rust's `cloud_machine_repo_parse`); the page only carries it.
export const GIT_URL_FOLDER_PREFIX = "git:";

export function gitURLFolder(url: string): string {
  return GIT_URL_FOLDER_PREFIX + url.trim();
}

export function isGitURLFolder(folder: string | undefined): boolean {
  return (
    folder !== undefined && folder.startsWith(GIT_URL_FOLDER_PREFIX) && folder.length > GIT_URL_FOLDER_PREFIX.length
  );
}

/// A repository a Cloud machine clones (`github:owner/name` or `git:URL`): no folder of this Mac, nothing to grant or copy.
export function isCloneFolder(folder: string | undefined): boolean {
  return githubFolderRepo(folder) !== undefined || isGitURLFolder(folder);
}

export function githubStatusFromReply(reply: unknown): GitHubStatus {
  const raw = (reply ?? {}) as {
    state?: unknown;
    repos_scope?: unknown;
    reason?: unknown;
    message?: unknown;
    pending_approval?: unknown;
    connecting?: unknown;
    progress?: unknown;
    account?: unknown;
    own_login?: unknown;
    github_auth_mode?: unknown;
    use_my_github_login?: unknown;
    local_account?: unknown;
  };
  const state: GitHubConnection = raw.state === "ready" || raw.state === "not_connected" ? raw.state : "unavailable";
  const reposScope = raw.repos_scope === "all" || raw.repos_scope === "selected" ? raw.repos_scope : null;
  const progress: GitHubProgress | undefined =
    raw.progress === "on_github" ||
    raw.progress === "finishing" ||
    raw.progress === "connected" ||
    raw.progress === "requested"
      ? raw.progress
      : undefined;
  const rawAccount = typeof raw.account === "string" ? raw.account.trim() : "";
  const account = rawAccount || undefined;
  const githubAuthMode = readCloudGitHubAuthMode(raw.github_auth_mode);
  const useMyGitHubLogin = typeof raw.use_my_github_login === "boolean" ? raw.use_my_github_login : undefined;
  const localAccount = readLocalGitHubAccount(raw.local_account);
  const where = {
    ...(progress ? { progress } : {}),
    ...(account ? { account } : {}),
    ...(raw.own_login === true ? { ownLogin: true } : {}),
    ...(githubAuthMode ? { githubAuthMode } : {}),
    ...(useMyGitHubLogin !== undefined ? { useMyGitHubLogin } : {}),
    ...(localAccount ? { localAccount } : {}),
  };
  if (state === "not_connected") {
    const message = typeof raw.message === "string" ? raw.message.trim() : undefined;
    return {
      state,
      reposScope,
      ...(message ? { message } : {}),
      ...(raw.connecting === true ? { connecting: true } : {}),
      ...(raw.pending_approval === true ? { pendingApproval: true } : {}),
      ...where,
    };
  }
  if (state !== "unavailable") return { state, reposScope, ...where };
  const reason: GitHubUnavailableReason =
    raw.reason === "signed_out" || raw.reason === "not_configured" || raw.reason === "not_allowed"
      ? raw.reason
      : "unreachable";
  return { state, reposScope, reason };
}

/// A `github.connect` refusal that says why GitHub is unavailable.
const CONNECT_REFUSAL_REASON: Record<string, GitHubUnavailableReason> = {
  "github.signed_out": "signed_out",
  "github.not_configured": "not_configured",
  "github.not_allowed": "not_allowed",
  "github.unavailable": "unreachable",
};

export function githubReposFromReply(reply: unknown): { repos: GitHubRepo[]; truncated: boolean } {
  if (!reply || typeof reply !== "object") return { repos: [], truncated: false };
  const raw = reply as { repos?: unknown; truncated?: unknown };
  const list = raw.repos;
  const repos: GitHubRepo[] = [];
  if (Array.isArray(list) && list.length > 0) {
    const seen = new Set<string>();
    for (let i = 0; i < list.length; i += 1) {
      const item = list[i];
      if (!item || typeof item !== "object") continue;
      const row = item as { full_name?: unknown; private?: unknown; default_branch?: unknown };
      const fullName = githubRepository(row.full_name);
      if (!fullName || fullName !== row.full_name || seen.has(fullName)) continue;
      seen.add(fullName);
      repos.push({
        fullName,
        private: row.private === true,
        defaultBranch: typeof row.default_branch === "string" && row.default_branch ? row.default_branch : null,
      });
    }
  }
  return { repos, truncated: raw.truncated === true };
}

const REPO_WS_RE = /\s/;
const repoLowerCache = new WeakMap<readonly GitHubRepo[], { orig: string[]; lower: string[] }>();

function isRepoWsAt(text: string, index: number): boolean {
  const c = text.charCodeAt(index);
  if (c <= 32) return c === 32 || (c >= 9 && c <= 13);
  if (c < 128) return false;
  return c === 0x00a0 || c === 0xfeff || (c >= 0x2000 && c <= 0x200a) || REPO_WS_RE.test(text[index]!);
}

function loweredRepoNames(repos: readonly GitHubRepo[]): { orig: string[]; lower: string[] } {
  let cached = repoLowerCache.get(repos);
  const len = repos.length;
  if (!cached) {
    const orig: string[] = [];
    const lower: string[] = [];
    for (let i = 0; i < len; i += 1) {
      const name = repos[i]!.fullName;
      orig.push(name);
      lower.push(name.toLowerCase());
    }
    cached = { orig, lower };
    repoLowerCache.set(repos, cached);
    return cached;
  }
  if (cached.orig.length !== len) {
    cached.orig.length = len;
    cached.lower.length = len;
  }
  return cached;
}

/// The loaded repositories that match the menu's search: every word in `owner/name`.
export function matchingRepos(repos: readonly GitHubRepo[], query: string): GitHubRepo[] {
  const qLen = query.length;
  let i = 0;
  let firstWord: string | undefined;
  let extraWords: string[] | undefined;
  while (i < qLen) {
    while (i < qLen && isRepoWsAt(query, i)) i += 1;
    if (i >= qLen) break;
    const start = i;
    i += 1;
    while (i < qLen && !isRepoWsAt(query, i)) i += 1;
    const word = query.slice(start, i).toLowerCase();
    if (firstWord === undefined) firstWord = word;
    else (extraWords ??= []).push(word);
  }
  if (firstWord === undefined) return repos.slice();
  const len = repos.length;
  if (len === 0) return [];
  const cache = loweredRepoNames(repos);
  const { orig, lower } = cache;
  const matched: GitHubRepo[] = [];
  if (extraWords === undefined) {
    for (let r = 0; r < len; r += 1) {
      const repo = repos[r]!;
      let lowerName = lower[r];
      if (orig[r] !== repo.fullName || lowerName === undefined) {
        orig[r] = repo.fullName;
        lowerName = repo.fullName.toLowerCase();
        lower[r] = lowerName;
      }
      if (lowerName.includes(firstWord)) matched.push(repo);
    }
    return matched;
  }
  const extraCount = extraWords.length;
  for (let r = 0; r < len; r += 1) {
    const repo = repos[r]!;
    let lowerName = lower[r];
    if (orig[r] !== repo.fullName || lowerName === undefined) {
      orig[r] = repo.fullName;
      lowerName = repo.fullName.toLowerCase();
      lower[r] = lowerName;
    }
    if (!lowerName.includes(firstWord)) continue;
    let ok = true;
    for (let w = 0; w < extraCount; w += 1) {
      if (!lowerName.includes(extraWords[w]!)) {
        ok = false;
        break;
      }
    }
    if (ok) matched.push(repo);
  }
  return matched;
}

/// What the folder menu does with the Add project palette a Connect to GitHub closed (FolderPopover's reopen), at a
/// render: `from` is the status GitHub had as it closed. `reopen`: GitHub is ready, the palette opens again on its
/// GitHub page with the repositories. `wait`: no answer yet, or the app's own connect is still on GitHub's page or
/// finishing its return (those steps re-read the status too, and say not connected: cmux#55104, the menu was gone after
/// Connect). `drop`: any other answer (the person cancelled), so a later connect elsewhere never opens it unasked.
export function reopenAfterConnect(
  from: GitHubStatus | undefined,
  state: Pick<GitHubPickerState, "status" | "connecting">,
): "reopen" | "wait" | "drop" {
  const status = state.status;
  if (state.connecting === true || status === from) return "wait";
  // Still on GitHub's page even with GitHub ready (Choose more repositories…, Add organization): not over yet.
  if (status?.progress === "on_github" || status?.progress === "finishing") return "wait";
  if (status?.state === "ready") return "reopen";
  return "drop";
}

const statusKey = (status?: GitHubStatus) => `${status?.state}:${status?.reason ?? ""}`;

const INITIAL: GitHubPickerState = { query: null, truncated: false, loading: false, waiting: false };

type Call = (method: string, params: Record<string, unknown>) => Promise<unknown>;

/// How a Cloud start card's Connect GitHub ended (``createGitHubPicker`` `connectRepo`).
export type ConnectOutcome = "opened" | "connected" | "failed" | "busy";

function startsWithAsciiCI(text: string, pos: number, end: number, lowerPrefix: string): boolean {
  const pLen = lowerPrefix.length;
  if (pos + pLen > end) return false;
  for (let i = 0; i < pLen; i += 1) {
    const c = text.charCodeAt(pos + i);
    const lc = c >= 65 && c <= 90 ? c + 32 : c;
    if (lc !== lowerPrefix.charCodeAt(i)) return false;
  }
  return true;
}

function isAsciiAlnum(c: number): boolean {
  return (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122);
}

/// `owner/name` from a Cloud start's repository (`owner/name`, `github:owner/name` or a github.com URL); undefined for
/// anything else, so only a repository name reaches the host's `github.connect`.
export function githubFullName(value: string | undefined): string | undefined {
  if (!value) return undefined;
  let start = 0;
  let end = value.length;
  while (start < end && isRepoWsAt(value, start)) start += 1;
  while (end > start && isRepoWsAt(value, end - 1)) end -= 1;
  if (start >= end) return undefined;
  let c0 = value.charCodeAt(start) | 32;
  if (c0 === 103 /* g */ && startsWithAsciiCI(value, start, end, "github:")) {
    start += 7;
    if (start >= end) return undefined;
    c0 = value.charCodeAt(start) | 32;
  }
  if (c0 === 104 /* h */) {
    if (startsWithAsciiCI(value, start, end, "https://github.com")) {
      const sep = start + 18 < end ? value.charCodeAt(start + 18) : -1;
      if (sep === 47 || sep === 58) start += 19;
    } else if (startsWithAsciiCI(value, start, end, "http://github.com")) {
      const sep = start + 17 < end ? value.charCodeAt(start + 17) : -1;
      if (sep === 47 || sep === 58) start += 18;
    }
  } else if (c0 === 103 /* g */ && startsWithAsciiCI(value, start, end, "git@github.com")) {
    const sep = start + 14 < end ? value.charCodeAt(start + 14) : -1;
    if (sep === 47 || sep === 58) start += 15;
  }
  if (
    end - start >= 4 &&
    value.charCodeAt(end - 4) === 46 &&
    (value.charCodeAt(end - 1) | 32) === 116 &&
    (value.charCodeAt(end - 2) | 32) === 105 &&
    (value.charCodeAt(end - 3) | 32) === 103
  ) {
    end -= 4;
  }
  while (end > start && value.charCodeAt(end - 1) === 47) end -= 1;
  const totalLen = end - start;
  if (totalLen < 3 || totalLen > 140) return undefined;
  const slash = value.indexOf("/", start);
  if (slash <= start || slash >= end - 1) return undefined;
  const ownerLen = slash - start;
  const repoLen = end - slash - 1;
  if (ownerLen > 39 || repoLen > 100) return undefined;
  if (!isAsciiAlnum(value.charCodeAt(start))) return undefined;
  for (let i = start + 1; i < slash; i += 1) {
    const c = value.charCodeAt(i);
    if (!isAsciiAlnum(c) && c !== 45 /* - */) return undefined;
  }
  for (let i = slash + 1; i < end; i += 1) {
    const c = value.charCodeAt(i);
    if (!isAsciiAlnum(c) && c !== 46 /* . */ && c !== 95 /* _ */ && c !== 45 /* - */) return undefined;
  }
  if (
    (repoLen === 1 && value.charCodeAt(slash + 1) === 46) ||
    (repoLen === 2 && value.charCodeAt(slash + 1) === 46 && value.charCodeAt(slash + 2) === 46)
  ) {
    return undefined;
  }
  return start === 0 && end === value.length ? value : value.slice(start, end);
}

/// The host's word that GitHub changed under this page (the app finished an install GitHub handed back to it, #46018):
/// `cmux-github-changed` on the window. Returns the unwatch. With no window (a store a module builds when it loads, read
/// by bun with no DOM: the gallery's manifest and a server render) there is no host to hear, and nothing to watch.
export function watchGitHubChanged(
  run: () => void,
  view: Window | undefined = typeof window === "undefined" ? undefined : window,
): () => void {
  if (!view) return () => undefined;
  view.addEventListener("cmux-github-changed", run);
  return () => view.removeEventListener("cmux-github-changed", run);
}

/// The store: `call` is the host (postNative), `watchKey`/`isKey` the page's key state (pageKey.ts).
export function createGitHubPicker(
  call: Call = postNative,
  watchKey: (run: () => void) => () => void = watchPageKey,
  isKey: () => boolean = pageIsKey,
  watchChanged: (run: () => void) => () => void = watchGitHubChanged,
) {
  let state = INITIAL;
  const listeners = new Set<() => void>();
  // Each read's turn: an answer to an older read than the latest changes nothing.
  let statusTurn = 0;
  let reposTurn = 0;
  let unwatch: (() => void) | undefined;
  // A status read is out: an open while it is waits for that answer rather than asking twice.
  let statusOut = false;
  // The status the latest Connect was clicked in: the wait ends when the status moves off it.
  let waitingFrom: string | undefined;
  const set = (next: Partial<GitHubPickerState>) => {
    state = { ...state, ...next };
    for (const listener of listeners) listener();
  };
  const stopWaiting = () => {
    unwatch?.();
    unwatch = undefined;
  };
  // A list read after GitHub changed (or the page came back from GitHub) answers `wanted`; a list read for any
  // other reason (the menu opening before Connect) does not.
  let checksWanted = false;
  const settleWanted = (wanted: string, repos: readonly GitHubRepo[], truncated: boolean, query: string | null) => {
    const wantedLower = wanted.toLowerCase();
    const found = repos.find((repo) => repo.fullName.toLowerCase() === wantedLower);
    if (found) {
      checksWanted = false;
      set({ wanted: undefined, missing: undefined, returned: found.fullName });
    } else if (truncated && query !== wanted) {
      listRepos(wanted); // a page that stops short: ask for the repository by name before saying it's missing
    } else {
      checksWanted = false;
      set({ wanted: undefined, missing: wanted });
    }
  };
  const listRepos = (query: string | null) => {
    const turn = ++reposTurn;
    set({ loading: true, error: undefined, rateLimited: undefined, retryAfter: undefined, query });
    call("github.repos.list", { query }).then(
      (reply) => {
        if (turn !== reposTurn) return;
        const { repos, truncated } = githubReposFromReply(reply);
        set({ repos, truncated, loading: false });
        if (state.wanted && !state.waiting && checksWanted) settleWanted(state.wanted, repos, truncated, query);
      },
      (error: unknown) => {
        if (turn !== reposTurn) return;
        if ((error as { code?: unknown } | null)?.code === "github.not_connected") {
          set({ loading: false, repos: undefined, status: { state: "not_connected", reposScope: null } });
          return;
        }
        const failure = error as { code?: unknown; details?: { retry_after?: unknown } } | null;
        const rateLimited = failure?.code === "github.rate_limited" || failure?.code === "rate_limited";
        const retry = failure?.details?.retry_after;
        set({
          loading: false,
          error: errorMessage(error).trim() || translate("composer.githubReposFailed"),
          ...(rateLimited ? { rateLimited } : {}),
          ...(rateLimited && typeof retry === "number" && Number.isFinite(retry) && retry > 0
            ? { retryAfter: retry }
            : {}),
        });
      },
    );
  };
  // `relist`: list the repositories again even when some are shown (the installation's repositories changed).
  const readStatus = (relist = false) => {
    statusOut = true;
    const turn = ++statusTurn;
    call("github.status", {}).then(
      (reply) => {
        if (turn !== statusTurn) return;
        statusOut = false;
        const status = githubStatusFromReply(reply);
        const ready = status.state === "ready";
        // The wait goes on only while the browser's work is not done: still not installed, or still
        // signed out (back before the sign-in ended). Any other answer, a signed-in person's
        // not_connected included, ends it: the row is theirs to click again.
        const stays =
          state.waiting &&
          statusKey(status) === waitingFrom &&
          (status.state === "not_connected" || status.reason === "signed_out");
        if (!stays) stopWaiting();
        set({ status, ...(stays ? {} : { waiting: false }), ...(!ready ? { loading: false } : {}) });
        // A list still out for the same words (an earlier open's, Add project opened again under it) answers this
        // read too: a second would drop the first and keep the Loading row up longer (cmux#53226).
        const listing = state.loading && !relist;
        if (ready && !listing && (relist || state.repos === undefined || state.error !== undefined))
          listRepos(state.query);
      },
      () => {
        // A host that does not serve it (an older app) or refused it: GitHub can't be reached.
        if (turn !== statusTurn) return;
        statusOut = false;
        stopWaiting();
        set({
          status: { state: "unavailable", reposScope: null, reason: "unreachable" },
          waiting: false,
          loading: false,
        });
      },
    );
  };
  // One-shot listeners for the next change (`afterChange`): a Cloud start card's Retry once its Connect finished.
  const afterChanges = new Set<() => void>();
  // The app finished a connection (or a Reconfigure changed it): a menu that read the status reads it again, and its
  // repositories with it, with no restart and no click.
  watchChanged(() => {
    if (state.wanted) checksWanted = true;
    if (state.status !== undefined || state.wanted) readStatus(true);
    const runs = [...afterChanges];
    afterChanges.clear();
    for (const run of runs) run();
  });
  const picker = {
    snapshot: () => state,
    subscribe(listener: () => void): () => void {
      listeners.add(listener);
      return () => void listeners.delete(listener);
    },
    open() {
      // A fresh open says nothing of an earlier refusal.
      if (state.connectError !== undefined) set({ connectError: undefined });
      if (!statusOut) readStatus();
    },
    connect(want?: string, addAccount = false) {
      if (state.connecting) return;
      const wanted = addAccount ? undefined : githubFullName(want);
      checksWanted = false;
      set({ connectError: undefined, connecting: true, wanted, missing: undefined, returned: undefined });
      // The wanted repository goes to the host too: GitHub's page opens for its owner, and a connection that already
      // covers it answers `opened: false` with nothing to open. Add organization asks for GitHub's account chooser.
      call("github.connect", addAccount ? { add_account: true } : wanted ? { repo: wanted } : {}).then(
        (reply) => {
          set({ connecting: false });
          // Already connected (the host found it so as it re-read the status): read it here too.
          if ((reply as { opened?: unknown } | null)?.opened === false) {
            if (state.wanted) checksWanted = true;
            readStatus(state.wanted !== undefined);
            return;
          }
          waitingFrom = statusKey(state.status);
          set({ waiting: true });
          // Back from the browser: the page becomes the key one again, and the status is read.
          unwatch ??= watchKey(() => {
            if (!isKey()) return;
            // Choose more repositories… from a ready list: the status stays ready, so the list is read again for the
            // wanted repository (GitHub's settings page may not hand back to the app).
            if (state.wanted) checksWanted = true;
            readStatus(state.wanted !== undefined);
          });
        },
        (error: unknown) => {
          const code = (error as { code?: unknown } | null)?.code;
          const reason = typeof code === "string" ? CONNECT_REFUSAL_REASON[code] : undefined;
          set({
            connecting: false,
            connectError: errorMessage(error).trim() || translate("composer.githubConnectFailed"),
            // The refusal says why GitHub is unavailable: the row's words follow it.
            ...(reason && state.status?.state === "unavailable" ? { status: { ...state.status, reason } } : {}),
          });
        },
      );
    },
    /// Add organization: GitHub's account chooser, the same wait as Connect.
    addAccount() {
      picker.connect(undefined, true);
    },
    /// Records the first-time Cloud GitHub setup choice (`"app"`, `"local"`, or `"none"`), persists
    /// it to the host, and triggers the corresponding follow-up (App connect or status refresh).
    setAuthMode(choice: GitHubCloudSetupChoice, want?: string, options?: { triggerConnect?: boolean }): Promise<void> {
      const patch = gitHubCloudSetupPatch(choice);
      const nextStatus: GitHubStatus = {
        ...(state.status ?? { state: "not_connected", reposScope: null }),
        githubAuthMode: patch.githubAuthMode,
        ...(patch.useMyGitHubLogin !== undefined ? { useMyGitHubLogin: patch.useMyGitHubLogin } : {}),
      };
      set({ connectError: undefined, status: nextStatus, ...(choice === "local" ? { loading: true } : {}) });
      const persisted = persistGitHubCloudSetupChoice(call, choice).then(
        () => {
          if (choice === "local") readStatus(true);
        },
        (error: unknown) => {
          set({
            ...(choice === "local" ? { loading: false } : {}),
            connectError: errorMessage(error).trim() || translate("composer.githubConnectFailed"),
          });
        },
      );
      if (patch.triggerAppConnect && options?.triggerConnect !== false) picker.connect(want);
      return persisted;
    },
    /// A Cloud start card's Connect GitHub for `repo` (`owner/name`, #55104): the host asks the API for that
    /// repository, which reuses a connection that covers it (`connected`) or opens GitHub's page (`opened`), whose
    /// return the app finishes. Resolves how it ended; a refusal is shown as `connectError`, as `connect`'s.
    connectRepo(repo: string | undefined): Promise<ConnectOutcome> {
      if (state.connecting) return Promise.resolve("busy");
      set({ connectError: undefined, connecting: true });
      return call("github.connect", repo ? { repo } : {}).then(
        (reply) => {
          set({ connecting: false });
          if ((reply as { opened?: unknown } | null)?.opened === false) {
            readStatus(true);
            return "connected";
          }
          return "opened";
        },
        (error: unknown) => {
          set({
            connecting: false,
            connectError: errorMessage(error).trim() || translate("composer.githubConnectFailed"),
          });
          return "failed";
        },
      );
    },
    /// Runs `run` once, the next time the app says GitHub changed (a connect it finished); returns the cancel.
    takeReturned() {
      if (state.returned !== undefined) set({ returned: undefined });
    },
    afterChange(run: () => void): () => void {
      afterChanges.add(run);
      return () => void afterChanges.delete(run);
    },
    search: listRepos,
    retry: () => listRepos(state.query),
  };
  return picker;
}

export type GitHubPickerStore = ReturnType<typeof createGitHubPicker>;

let pageStore: GitHubPickerStore | undefined;

/// The page's one store (the folder menu's and every Cloud start card's).
export function gitHubPickerStore(): GitHubPickerStore {
  return pagePicker();
}

/// The host the page's store asks: the app's (`postNative`), or Cloud v2's in front of it (cloudV2GitHub.ts
/// `cloudV2GitHubCall`, which App.tsx routes here; it passes each call through while Cloud v2 is off).
let routedHost: Call | undefined;

/// Routes the page's store through `call` (undefined: the app's own host again).
export function routeGitHubPicker(call: Call | undefined): void {
  routedHost = call;
}

/// Reads `github.status` through the page's active GitHub host (Cloud v2 bridge routing when active, else `postNative`).
export function readGitHubStatus(
  call: Call = (method, params) => (routedHost ?? postNative)(method, params),
): Promise<GitHubStatus> {
  return call("github.status", {}).then(githubStatusFromReply, () => ({
    state: "unavailable" as const,
    reposScope: null,
    reason: "unreachable" as const,
  }));
}

function pagePicker(): GitHubPickerStore {
  if (!pageStore) pageStore = createGitHubPicker((method, params) => (routedHost ?? postNative)(method, params));
  return pageStore;
}

/// The page's one store and the folder menu's handle on it.
export function useGitHubPicker(store?: GitHubPickerStore): GitHubPicker {
  const picker = store ?? pagePicker();
  const state = useSyncExternalStore(picker.subscribe, picker.snapshot, picker.snapshot);
  return {
    state,
    onOpen: picker.open,
    onConnect: (want?: string) => picker.connect(want),
    onAddAccount: picker.addAccount,
    onSetAuthMode: (choice: GitHubCloudSetupChoice, want?: string) => void picker.setAuthMode(choice, want),
    onSearch: picker.search,
    onRetry: picker.retry,
    onTakeReturned: picker.takeReturned,
  };
}

/// Whether a repository picked in the folder menu (`isCloneFolder`) becomes the chat's start folder: a chat with no
/// session takes every pick; one whose session opened and is still empty (`unstarted`) takes it while Cloud is
/// picked, since its first Send starts on a Cloud machine in that repository. A chat that has prompts keeps its own.
export function cloneFolderPickKept(unsent: boolean, unstarted: boolean, cloud: boolean): boolean {
  return unsent || (unstarted && cloud);
}
