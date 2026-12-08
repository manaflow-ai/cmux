// GitHub: App connect, repo listing, and short-lived repo credentials on the machine.
//
// Three surfaces share this file: the HTTP routes under /v1/github, the Ext messages between
// the control plane and the machine agent (ns "github"), and the env contract a session gets.

export const GITHUB_NS = "github";

// ---------------------------------------------------------------------------------------
// HTTP (all under /v1/github; every route but the callback needs a principal)
//
//   GET    /v1/github/status[?refresh=1]     -> GithubStatus
//   POST   /v1/github/connect  {returnTo?}   -> GithubConnectResponse (open `url` in a browser)
//   GET    /v1/github/callback?installation_id&setup_action&state[&code]   (public; GitHub
//          redirects the browser here. Redirects to returnTo, or answers JSON with
//          `Accept: application/json`.)
//   DELETE /v1/github/installations/:id      -> { ok: true } (forgets it; does not uninstall)
//   GET    /v1/github/repos[?q=&installation_id=] -> GithubReposResponse
//   GET    /v1/github/repos/:owner/:name/status -> GithubRepoStatus (what one repo still needs)
//   GET    /v1/github/threads/:id            -> GithubThreadStatus
//   PUT    /v1/github/threads/:id/login {token?, accounts?} -> GithubThreadStatus (carry the
//          login, or every gh account of the person's computer, later or again)
//   DELETE /v1/github/threads/:id/login      -> GithubThreadStatus (forget it; the machine
//          deletes the synced gh accounts)
//   POST   /v1/github/device {threadId?}     -> GithubDeviceStart (GitHub's device sign-in, relayed)
//   GET    /v1/github/device/:pollId         -> GithubDevicePoll (done: the login is carried
//          for the thread named at the start)
// ---------------------------------------------------------------------------------------

export type GithubInstallation = {
  id: number;
  account: string; // the user or organization the App is installed on
  accountType: "User" | "Organization";
  repositorySelection: "all" | "selected";
  suspended: boolean;
  connectedBy: string | null; // userId of the person who connected it to the team
  connectedAt: number;
};

export type GithubStatus = {
  configured: boolean; // the control plane has App credentials
  connected: boolean; // the team has at least one usable installation
  appSlug: string | null;
  installations: GithubInstallation[];
  /** A member asked an organization owner to install the App (GitHub's `setup_action=request`) and no installation came since. */
  pendingApproval: boolean;
};

/**
 * `returnTo`: a same-origin path, e.g. "/app/integrations". `repo`: "owner/name" the person is
 * after: when the App is already installed on its owner the answer is that installation's
 * configure page (pick the repo there); otherwise GitHub's install page.
 */
export type GithubConnectRequest = { returnTo?: string; repo?: string };
export type GithubConnectResponse = { url: string; state: string; kind?: "install" | "configure" };

/**
 * One repo as the picker needs it (the v1 paths of docs/findings/2026-11-25-github-setup-handoffs.md):
 *   ready             a credential serves it (`source` says which)
 *   not_configured    this Cloud has no GitHub App
 *   not_connected     the team has no installation
 *   not_installed     the App is not installed on the repo's owner (Connect installs it there)
 *   not_granted       installed on the owner, but the repo is not one it was given (`url`: the configure page)
 *   pending_approval  not installed on the owner, and an organization owner has the team's request
 *   github_error      GitHub did not answer
 */
export type GithubRepoState = "ready" | "not_configured" | "not_connected" | "not_installed" | "not_granted" | "pending_approval" | "github_error";
export type GithubRepoStatus = {
  repo: string;
  state: GithubRepoState;
  source: GithubCredentialSource | null;
  installationId: number | null;
  /** The GitHub page that fixes it, when one does without a state (the installation's configure page). */
  url: string | null;
};

export type GithubDeviceStart = { userCode: string; verificationUri: string; expiresIn: number; interval: number; pollId: string };
export type GithubDevicePoll = { state: "pending" | "done" | "expired" | "denied"; user?: string | null };

export type GithubRepo = {
  owner: string;
  name: string;
  fullName: string; // "owner/name"
  private: boolean;
  defaultBranch: string;
  installationId: number;
  canPush: boolean;
};
export type GithubReposResponse = { repos: GithubRepo[]; truncated: boolean };

/**
 * "Use my GitHub login" via the Mac reverse proxy: the client announces only non-secret
 * metadata (`proxy: { proxy: true, user, host }`). ZERO GitHub tokens ever leave the Mac
 * or enter the control plane / Cloud VM.
 *
 * Legacy fields (`token`, `accounts`) remain typed for backwards compatibility with older
 * callers and direct tests, but new bridge clients only send `proxy`.
 *
 * `login` says why no login came, so the page can offer the right step:
 * "none": the computer has no GitHub login; "not_carried": the person's setting is off.
 */
export type GithubProxyMode = { proxy: true; user: string; host: string };
export type GithubThreadOptions = {
  github?: {
    token?: string;
    accounts?: GithubAccount[];
    proxy?: GithubProxyMode;
    login?: "none" | "not_carried";
    identity?: GitIdentity;
  };
};

/**
 * Who the person's commits are by: `git config user.name` and `user.email` of their computer. Sent with a
 * thread's start (and with `PUT /v1/github/threads/:id/login`), with or without a login, so a commit made on
 * the machine is theirs. A field the client had none of is filled from the carried GitHub login (its name, and
 * its noreply address). The machine writes it to its user's global git config only where that has none, or
 * still has what this wrote before: an identity the person set on the machine themselves stays. Nothing else
 * of a git config travels: no signing key, no credential helper.
 */
export type GitIdentity = { name?: string; email?: string };

/** A name or address git would take on one line: no control characters, no angle brackets, at most 200. */
export function cleanGitIdentity(x: unknown): GitIdentity | undefined {
  if (!x || typeof x !== "object") return undefined;
  const one = (v: unknown) => {
    if (typeof v !== "string") return undefined;
    const t = v.trim();
    // biome-ignore lint/suspicious/noControlCharactersInRegex: control characters are what is refused
    return t && t.length <= 200 && !/[\u0000-\u001f\u007f<>]/.test(t) ? t : undefined;
  };
  const name = one((x as GitIdentity).name);
  const email = one((x as GitIdentity).email);
  if (!name && !email) return undefined;
  return { ...(name ? { name } : {}), ...(email ? { email } : {}) };
}

/**
 * One gh account of the person's computer (`gh auth status`: every host, every user, and the
 * active one per host). With `accounts`, the machine's gh has the same accounts (`gh auth
 * status` there lists them) in the machine user's own gh config, deleted when the login is
 * forgotten and before a snapshot. `token` may be absent when `token` above is the active
 * github.com one. The active github.com account is the session's login for git.
 */
export type GithubAccount = { host: string; user: string; token: string; active: boolean };
/** An account as status answers show it: never its token. */
export type GithubAccountInfo = Omit<GithubAccount, "token">;

export type GithubLoginState = "carried" | "none" | "not_carried";
export type GithubErrorCode = "not_configured" | "not_connected" | "no_access" | "no_repo" | "github_error";

export type GithubThreadStatus = {
  githubLogin: GithubLoginState;
  githubUser: string | null; // the carried login's account name, when known
  /** Set when the carried token was refused by GitHub (it is dropped then). */
  loginRejected?: boolean;
  /** True when the session uses the repo-scoped Mac reverse proxy (zero tokens off Mac). */
  proxy?: boolean;
  repo: string | null; // "owner/name" of the thread's repo
  /** Which credential serves the thread's repo; null when none does (`needs` says why). */
  source: GithubCredentialSource | null;
  needs: GithubErrorCode | null;
  /** The gh accounts associated with this session (no tokens). */
  accounts?: GithubAccountInfo[];
  /** The git identity sent to the machine for this session, when there is one. */
  identity?: GitIdentity;
};

// ---------------------------------------------------------------------------------------
// Ext messages, machine agent <-> control plane <-> client (Mac reverse proxy)
//
//   machine -> control  "token"          GithubTokenRequest   (id set)
//   control -> machine  "token.result"   GithubTokenResult | GithubTokenError (same id)
//   machine -> control  "proxy.request"  GithubProxyRequest   (id set; relayed to Mac client)
//   control -> client   "proxy.request"  GithubProxyRequest   (id set)
//   client  -> control  "proxy.response" GithubProxyResponse  (same id; relayed to machine)
//   control -> machine  "proxy.response" GithubProxyResponse  (same id)
//   client  -> control  "proxy.register" GithubProxyRegister  (standing registration on live socket)
//   control -> machine  "proxy.session"  GithubProxySession   (enable/disable local loopback proxy)
//   control -> machine  "forget"         GithubForget         (drop cached credentials & proxy state)
//   control -> machine  "accounts"       GithubAccountsSync   (deprecated; never writes tokens to disk)
//   control -> machine  "identity"       GitIdentitySync      (the person's git name and email)
//   control -> machine  "seal"           (id set) -> "seal.result" {}: before a snapshot, clear all
//                                        cached tokens, proxy state, and any legacy synced files
//   control -> machine  "status"         (id set) -> "status.result" GithubMachineStatus
// ---------------------------------------------------------------------------------------

export type GithubProxyKind = "git" | "api";

export type GithubProxyRequest = {
  id: string;
  sessionId: string;
  repo: string; // "owner/name"
  kind: GithubProxyKind;
  method: string;
  path: string;
  query: string;
  headers: Record<string, string>;
  bodyBase64?: string;
};

export type GithubProxyResponse = {
  id: string;
  status: number;
  headers: Record<string, string>;
  bodyBase64?: string;
  error?: string;
};

export type GithubProxyRegister = {
  threadIds: string[];
  user: string;
  host: string;
};

export type GithubProxySession = {
  sessionId: string;
  repo: string | null;
  user: string;
  host: string;
  enabled: boolean;
};

export type GithubTokenPermissions = Record<string, "read" | "write">;

export type GithubCredentialSource = "app" | "login";

export type GithubTokenRequest = {
  repo?: string; // "owner/name"; absent: the session's own repo, or its carried login
  sessionId?: string; // the session git/gh runs in, when the machine could tell
};

export type GithubTokenResult = {
  token: string;
  /** ms epoch. null: a carried login, which has no known expiry (ask again after a few minutes). */
  expiresAt: number | null;
  source: GithubCredentialSource;
  user: string | null; // the login's account name; null for an App token
  repo: string | null;
};
/**
 * `detail` for `no_access`: the App is not installed on the repo's owner, or it is and the
 * repo is not one it was given.
 */
export type GithubAccessDetail = "owner_not_installed" | "repo_not_granted" | "policy_denied";
export type GithubTokenError = { error: string; code: GithubErrorCode; detail?: GithubAccessDetail; repo?: string | null };

/** `keepAccounts`: drop cached tokens only; the session's synced accounts stay (new ones follow). */
export type GithubForget = { sessionId?: string; repo?: string; keepAccounts?: boolean };
export type GithubAccountsSync = { sessionId: string; accounts: GithubAccount[] };
/** control -> machine "identity": the person's git identity, for the machine user's global git config. */
export type GitIdentitySync = GitIdentity;
export type GithubMachineStatus = {
  installed: boolean;
  binDir: string;
  sock: string;
  cached: number;
  /** The machine user's gh config folder (GH_CONFIG_DIR). */
  ghConfigDir: string;
  /** The synced accounts gh has now (no tokens). */
  accounts: GithubAccountInfo[];
  /** Loopback HTTP proxy URL when Mac proxy or PlatformEdge mode is active. */
  proxyUrl?: string | null;
};

// ---------------------------------------------------------------------------------------
// What a machine has, and the env contract
//
// Machine-wide (set in the machine agent's own environment, so every harness, terminal and
// exec inherits it; nothing is written to a git config file, and no token to disk except the
// synced gh accounts in GH_CONFIG_DIR below):
//
//   PATH                      starts with a folder holding a `gh` wrapper. Each run asks for a
//                             fresh token and passes it to the real gh as GH_TOKEN, for that
//                             one process. A GH_TOKEN/GITHUB_TOKEN or gh login the person set
//                             up on the machine wins instead.
//   GIT_CONFIG_COUNT/KEY/VALUE  add `credential.https://github.com.helper` (the cloud-ts
//                             helper, after any helper the machine already has) and
//                             `credential.https://github.com.useHttpPath=true` (so the helper
//                             learns which repo is asked for). A plain
//                             `git clone https://github.com/owner/name` therefore works with
//                             no token passed at all, and so does a push an hour later.
//   CLOUD_TS_GITHUB_SOCK      the unix socket the helper and wrapper ask (the machine agent
//                             answers from memory, or asks the control plane over its link).
//   GH_CONFIG_DIR             the machine user's own gh folder (<home>/.config/gh). The person's
//                             synced gh accounts are written there (hosts.yml, 0600), so the
//                             real gh sees them and the wrapper hands over to it; nothing else
//                             holds them on disk. A local machine gets its own folder, never
//                             this computer's.
//   credential.helper         also the helper with `--hosts`: a git host other than github.com
//                             (GitHub Enterprise) gets the synced account for that host.
//
// Per session, in the `beforeSessionStart` env result, only for a thread that names a repo
// and only when a credential serves that repo:
//
//   GIT_TOKEN                 a token for the thread's repo, valid now. For one-shot use at
//                             start (a clone). It is NOT refreshed in the env: anything that
//                             runs later must go through git or gh, which ask again.
//   GIT_TOKEN_USER            always "x-access-token" (the https username to pair it with).
//   GIT_TOKEN_HOST            always "github.com".
//   GIT_TOKEN_SOURCE          "app" (installation token for that one repo, at most 1 hour)
//                             or "login" (the person's own token, carried for this session).
//   GIT_TOKEN_EXPIRES_AT      ms epoch; absent for "login".
//   CLOUD_TS_GITHUB_SESSION   the session id, so the helper can tell which session asks.
//                             Without it the helper matches the working folder against the
//                             machine's session folders.
//
// GH_TOKEN and GITHUB_TOKEN are deliberately never set: gh would keep using a stale one.
// Control-plane features can also call `github.credentialFor(...)` in-process.
// ---------------------------------------------------------------------------------------

export const GITHUB_ENV = {
  token: "GIT_TOKEN",
  user: "GIT_TOKEN_USER",
  host: "GIT_TOKEN_HOST",
  source: "GIT_TOKEN_SOURCE",
  expiresAt: "GIT_TOKEN_EXPIRES_AT",
  session: "CLOUD_TS_GITHUB_SESSION",
  sock: "CLOUD_TS_GITHUB_SOCK",
  proxy: "CLOUD_TS_GITHUB_PROXY",
  edgeUrl: "CLOUD_TS_GITHUB_EDGE_URL",
  transparentEgress: "CLOUD_TS_GITHUB_TRANSPARENT_EGRESS",
} as const;

export const GITHUB_TOKEN_USER = "x-access-token";

/** Non-secret sentinel token so `gh` passes its local auth check without any real GitHub token ever existing in the VM. */
export const GITHUB_PROXY_PLACEHOLDER_TOKEN = "cmux-egress-proxy";

/**
 * A GitHub remote behind a git proxy of the computer itself (`http://127.0.0.1:<port>/github.com/<owner>/<name>.git`,
 * a git cache or gate in front of GitHub) as GitHub's own URL: no other computer reaches that proxy. Any other URL
 * is returned as it is.
 */
export function portableGitRemote(url: string): string {
  const m = /^https?:\/\/(?:127(?:\.\d{1,3}){3}|localhost|\[::1\])(?::\d+)?\/github\.com\/([\w.-]+)\/([\w.-]+?)(?:\.git)?\/?$/i.exec(url.trim());
  return m ? `https://github.com/${m[1]}/${m[2]}.git` : url;
}

/** Whether a network git URL names this computer or a private network (loopback, link-local, RFC 1918, unique local): a machine elsewhere cannot clone it. */
export function isLocalNetGitUrl(url: string): boolean {
  const m = /^(?:[a-z][a-z0-9+.-]*:\/\/)(?:[^/@\s]*@)?(\[[0-9a-f:.]+\]|[^/:\s]+)/i.exec(url.trim()) ?? /^(?:[^/@\s]+@)(\[[0-9a-f:.]+\]|[^/:\s]+):/i.exec(url.trim());
  if (!m || /^file:/i.test(url.trim())) return false;
  const h = m[1]!.toLowerCase().replace(/^\[|\]$/g, "");
  if (h === "localhost" || h.endsWith(".localhost") || h === "::1" || h === "::" || /^f[cd][0-9a-f]{2}:/.test(h) || /^fe[89ab][0-9a-f]:/.test(h)) return true;
  const q = /^(\d{1,3})\.(\d{1,3})\.\d{1,3}\.\d{1,3}$/.exec(h);
  if (!q) return false;
  const [a, b] = [Number(q[1]), Number(q[2])];
  return a === 127 || a === 10 || a === 0 || (a === 169 && b === 254) || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168);
}

/** "owner/name" from "owner/name", "owner/name.git" or a longer path; null when it is neither. */
export function parseRepoPath(path: string | undefined | null): string | null {
  if (!path) return null;
  const parts = path.replace(/^\/+/, "").split("/");
  const owner = parts[0];
  const name = parts[1]?.replace(/\.git$/, "");
  if (!owner || !name || !/^[\w.-]+$/.test(owner) || !/^[\w.-]+$/.test(name)) return null;
  if (owner === "." || owner === ".." || name === "." || name === "..") return null;
  return `${owner}/${name}`;
}

export type ProxyValidationResult =
  | { ok: true; upstreamUrl: string; repo: string }
  | { ok: false; status: number; error: string };

const GIT_METHODS = new Set(["GET", "POST"]);
const API_METHODS = new Set(["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE"]);
const DANGEROUS_GRAPHQL =
  /\b(?:viewer|user|users|organization|organizations|enterprise|search|sshKey|sshKeys|publicKey|publicKeys|gpgKey|gpgKeys|addSshKey|createSshKey|deleteSshKey|addGpgKey|createPublicKey|updateUser|deleteRepository|transferRepository|createRepository|archiveRepository|createDeployKey|addCollaborator|removeCollaborator|updateOrganization|addOrganizationMember|inviteEnterpriseMember|createEnterpriseOrganization|updateEnvironment|createEnvironment|deleteEnvironment)\b/i;

function hasPathSmuggling(raw: string): boolean {
  if (!raw || !raw.startsWith("/")) return true;
  // biome-ignore lint/suspicious/noControlCharactersInRegex: control characters are rejected
  if (/[\u0000-\u001f\u007f\\?#\s@]/.test(raw)) return true;
  if (/%2e|%2f|%5c|%00|%0a|%0d/i.test(raw)) return true;
  let decoded: string;
  try {
    decoded = decodeURIComponent(raw);
  } catch {
    return true;
  }
  // biome-ignore lint/suspicious/noControlCharactersInRegex: control characters are rejected
  if (/[\u0000-\u001f\u007f\\?#\s@]/.test(decoded)) return true;
  const segs = decoded.split("/");
  if (segs.some((s) => s === "." || s === "..")) return true;
  if (raw.includes("//") || decoded.includes("//")) return true;
  return false;
}

function validateScopedGraphql(repo: string, bodyText: string | undefined): { ok: true } | { ok: false; error: string } {
  if (!bodyText) return { ok: false, error: "GraphQL proxy request requires a JSON body" };
  let parsed: unknown;
  try {
    parsed = JSON.parse(bodyText);
  } catch {
    return { ok: false, error: "GraphQL proxy body must be valid JSON" };
  }
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return { ok: false, error: "GraphQL proxy body must be a JSON object" };
  const query = (parsed as { query?: unknown }).query;
  const variables = (parsed as { variables?: unknown }).variables;
  if (typeof query !== "string" || !query.trim()) return { ok: false, error: "GraphQL query is required" };
  if (DANGEROUS_GRAPHQL.test(query)) return { ok: false, error: "GraphQL query references disallowed user, org, key, or admin fields" };
  const [allowedOwner, allowedName] = repo.toLowerCase().split("/") as [string, string];
  const vars = variables && typeof variables === "object" && !Array.isArray(variables) ? (variables as Record<string, unknown>) : {};
  // Every `repository(...)` selection in the query must target the allowed repo (via literals or variables).
  const repoCalls = [...query.matchAll(/\brepository\s*\(([^)]*)\)/gi)];
  for (const m of repoCalls) {
    const args = m[1] ?? "";
    const ownerLit = /\bowner\s*:\s*"([^"]+)"/.exec(args)?.[1];
    const ownerVar = /\bowner\s*:\s*\$([A-Za-z_]\w*)/.exec(args)?.[1];
    const nameLit = /\bname\s*:\s*"([^"]+)"/.exec(args)?.[1];
    const nameVar = /\bname\s*:\s*\$([A-Za-z_]\w*)/.exec(args)?.[1];
    const owner = ownerLit ?? (ownerVar && typeof vars[ownerVar] === "string" ? (vars[ownerVar] as string) : undefined);
    const name = nameLit ?? (nameVar && typeof vars[nameVar] === "string" ? (vars[nameVar] as string) : undefined);
    if (!owner || !name || owner.toLowerCase() !== allowedOwner || name.toLowerCase() !== allowedName) {
      return { ok: false, error: "GraphQL query references a repository outside the allowed scope" };
    }
  }
  // Also reject variables naming a different repo if owner/repo/name are supplied without repository() literal.
  for (const [k, v] of Object.entries(vars)) {
    if (typeof v !== "string") continue;
    const kl = k.toLowerCase();
    if ((kl === "owner" || kl === "repoowner") && v.toLowerCase() !== allowedOwner) {
      return { ok: false, error: "GraphQL variables reference another repository owner" };
    }
    if ((kl === "repo" || kl === "name" || kl === "reponame") && v.toLowerCase() !== allowedName) {
      return { ok: false, error: "GraphQL variables reference another repository name" };
    }
  }
  return { ok: true };
}

/**
 * Strictly validates a repo-scoped GitHub proxy request (used on the Mac bridge and control plane).
 * Fails closed with 403 for cross-repo access, account/org/key endpoints, path traversal, or disallowed methods.
 */
export function validateGithubProxyRequest(
  req: Pick<GithubProxyRequest, "repo" | "kind" | "method" | "path" | "query">,
  allowedRepos: Iterable<string>,
  bodyText?: string,
  bases?: { webBase?: string; apiBase?: string },
): ProxyValidationResult {
  const repo = parseRepoPath(req.repo);
  if (!repo) return { ok: false, status: 403, error: "invalid repository name" };
  const allowed = new Set<string>();
  for (const r of allowedRepos) {
    const clean = parseRepoPath(r);
    if (clean) allowed.add(clean.toLowerCase());
  }
  if (!allowed.has(repo.toLowerCase())) {
    return { ok: false, status: 403, error: `repository ${repo} is not allowed for this session` };
  }
  const method = String(req.method ?? "").toUpperCase();
  const path = String(req.path ?? "");
  const query = String(req.query ?? "").replace(/^\?/, "");
  if (hasPathSmuggling(path)) {
    return { ok: false, status: 403, error: "disallowed path or path traversal detected" };
  }
  // biome-ignore lint/suspicious/noControlCharactersInRegex: control characters are rejected
  if (/[\u0000-\u001f\u007f]/.test(query)) {
    return { ok: false, status: 403, error: "invalid query string" };
  }
  const webBase = (bases?.webBase ?? "https://github.com").replace(/\/+$/, "");
  const apiBase = (bases?.apiBase ?? "https://api.github.com").replace(/\/+$/, "");
  const repoLower = repo.toLowerCase();

  if (req.kind === "git") {
    if (!GIT_METHODS.has(method)) return { ok: false, status: 403, error: `disallowed git method ${method}` };
    const m = /^\/([\w.-]+\/[\w.-]+?)(?:\.git)?\/(info\/refs|git-upload-pack|git-receive-pack)$/.exec(path);
    if (!m || m[1]!.toLowerCase() !== repoLower) {
      return { ok: false, status: 403, error: "git path is outside the allowed repository or service" };
    }
    const endpoint = m[2]!;
    if (endpoint === "info/refs") {
      if (method !== "GET" || (query !== "service=git-upload-pack" && query !== "service=git-receive-pack")) {
        return { ok: false, status: 403, error: "disallowed git info/refs request" };
      }
    } else {
      if (method !== "POST" || query !== "") {
        return { ok: false, status: 403, error: `disallowed git ${endpoint} request` };
      }
    }
    return { ok: true, repo, upstreamUrl: `${webBase}/${repo}.git/${endpoint}${query ? `?${query}` : ""}` };
  }

  if (req.kind === "api") {
    if (!API_METHODS.has(method)) return { ok: false, status: 403, error: `disallowed API method ${method}` };
    const m = /^\/repos\/([\w.-]+\/[\w.-]+)(\/.*)?$/.exec(path);
    if (!m || m[1]!.toLowerCase() !== repoLower) {
      return { ok: false, status: 403, error: "API path is outside the allowed repository scope" };
    }
    const rest = m[2] ?? "";
    if (rest === "/graphql") {
      if (method !== "POST") return { ok: false, status: 403, error: "GraphQL endpoint requires POST" };
      const gql = validateScopedGraphql(repo, bodyText);
      if (!gql.ok) return { ok: false, status: 403, error: gql.error };
      return { ok: true, repo, upstreamUrl: `${apiBase}/graphql` };
    }
    return { ok: true, repo, upstreamUrl: `${apiBase}${path}${query ? `?${query}` : ""}` };
  }

  return { ok: false, status: 403, error: "unknown GitHub proxy request kind" };
}
