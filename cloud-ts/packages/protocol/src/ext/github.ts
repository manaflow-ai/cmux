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
//   GET    /v1/github/threads/:id            -> GithubThreadStatus
//   PUT    /v1/github/threads/:id/login {token} -> GithubThreadStatus (carry a login later)
//   DELETE /v1/github/threads/:id/login      -> GithubThreadStatus (forget it)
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
};

export type GithubConnectRequest = { returnTo?: string }; // a same-origin path, e.g. "/app/integrations"
export type GithubConnectResponse = { url: string; state: string };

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
 * "Use my GitHub login". The client reads the person's own GitHub token on their computer
 * (never the server) and passes it when it starts a thread, as an extra field on the
 * `POST /v1/threads` body. It serves that thread's session only: the control plane keeps it
 * in memory, never in its database or logs, and hands it to the machine on demand.
 *
 * `login` says why no token came, so the page can offer the right step:
 * "none": the computer has no GitHub login; "not_carried": the person's setting is off.
 */
export type GithubThreadOptions = { github?: { token?: string; login?: "none" | "not_carried" } };

export type GithubLoginState = "carried" | "none" | "not_carried";
export type GithubErrorCode = "not_configured" | "not_connected" | "no_access" | "no_repo" | "github_error";

export type GithubThreadStatus = {
  githubLogin: GithubLoginState;
  githubUser: string | null; // the carried login's account name, when known
  /** Set when the carried token was refused by GitHub (it is dropped then). */
  loginRejected?: boolean;
  repo: string | null; // "owner/name" of the thread's repo
  /** Which credential serves the thread's repo; null when none does (`needs` says why). */
  source: GithubCredentialSource | null;
  needs: GithubErrorCode | null;
};

// ---------------------------------------------------------------------------------------
// Ext messages, machine agent <-> control plane
//
//   machine -> control  "token"         GithubTokenRequest   (id set)
//   control -> machine  "token.result"  GithubTokenResult | GithubTokenError (same id)
//   control -> machine  "forget"        GithubForget         (drop cached credentials)
//   control -> machine  "status"        (id set) -> "status.result" GithubMachineStatus
// ---------------------------------------------------------------------------------------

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
export type GithubTokenError = { error: string; code: GithubErrorCode };

export type GithubForget = { sessionId?: string; repo?: string };
export type GithubMachineStatus = { installed: boolean; binDir: string; sock: string; cached: number };

// ---------------------------------------------------------------------------------------
// What a machine has, and the env contract
//
// Machine-wide (set in the machine agent's own environment, so every harness, terminal and
// exec inherits it; nothing is written to a git or gh config file, and no token to disk):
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
} as const;

export const GITHUB_TOKEN_USER = "x-access-token";

/** "owner/name" from "owner/name", "owner/name.git" or a longer path; null when it is neither. */
export function parseRepoPath(path: string | undefined | null): string | null {
  if (!path) return null;
  const parts = path.replace(/^\/+/, "").split("/");
  const owner = parts[0];
  const name = parts[1]?.replace(/\.git$/, "");
  if (!owner || !name || !/^[\w.-]+$/.test(owner) || !/^[\w.-]+$/.test(name)) return null;
  return `${owner}/${name}`;
}
