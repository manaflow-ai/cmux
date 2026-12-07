import type { CreateThreadRequest, Effort, PermissionMode, RepoRef, ThreadInfo } from "../index.ts";

// Repos: clone a repository on a machine and start (or move) a chat in it.
//
// Control plane feature: `repos`. Machine extension namespace: `repo`.
//
// ## Git credential contract
//
// A clone or fetch uses the first credential found, in this order:
//
// 1. `gitToken` on the request (`RepoThreadRequest.gitToken`, `RepoCdRequest.gitToken`), or the
//    token stored on the environment the thread names. Sent to the machine as `token` in
//    `RepoEnsureRequest`.
// 2. A credential provider registered in the control plane (the GitHub workstream registers one;
//    see `gitCredentialProviders` in the `repos` feature). Also sent as `token`.
// 3. `GIT_TOKEN` in the machine agent's own environment (a feature's `machineEnv` hook can set it).
//
// On the machine the token never touches disk and never enters the remote URL. Git gets it
// through a credential helper that reads `GIT_TOKEN` (and `GIT_USERNAME`, default
// `x-access-token`) from the git process's environment. Every checkout made by `ensure` has the
// same helper in its local config, so inside an agent session `git fetch` / `git push` work
// whenever the session's environment carries `GIT_TOKEN` (any feature may return it as `env` from
// `beforeSessionStart`; the `repos` and `environments` features do so for a per-request or
// per-environment token). Without `GIT_TOKEN` the helper prints nothing and git falls back to
// whatever else the machine has configured. Tokens only apply to http(s) remotes.

export const REPO_NS = "repo";

/** A repository to clone: a full `url`, or `owner` + `name` (resolved by the control plane). */
export type RepoSpec = Partial<RepoRef> & { url?: string };

/** `POST /v1/threads` body with the repo fields this area adds. */
export type RepoThreadRequest = Omit<CreateThreadRequest, "repo"> & {
  repo?: RepoSpec;
  /** Git credential for this request only (see the contract above). Never stored. */
  gitToken?: string;
};

/** blobless: full history, file contents on demand (default). shallow: `depth` commits. */
export type RepoCloneMode = "blobless" | "shallow" | "full";

// ---- control plane -> machine (Ext requests, answered with `${type}.result`) ----

/** type `ensure`: clone the repo, or reuse the checkout that is already there. */
export type RepoEnsureRequest = {
  url: string;
  /** Branch, tag or commit to check out. Default: the remote's default branch. */
  ref?: string;
  token?: string;
  username?: string;
  mode?: RepoCloneMode;
  depth?: number; // for mode "shallow"; default 1
  /** Fetch and fast-forward an existing checkout (a new clone is always current). */
  update?: boolean;
  /** When `update` is set, fail instead of keeping a stale checkout if fetch fails, and reset a clean diverged branch to `@{u}`. */
  strictUpdate?: boolean;
  /** Folder under the machine's home. Default: `repos/<owner>/<name>` from the URL. */
  dir?: string;
};
export type RepoEnsureResult = {
  cwd: string; // absolute path on the machine
  dir: string; // the same folder, relative to the machine's home
  head: string; // commit
  branch: string | null; // null when detached
  reused: boolean;
  ms: number;
  /** Set when an update could not reach the remote and the existing checkout was kept. */
  warning?: string;
};

/** type `run`: run a shell script; output streams as `run.log` messages before the result. */
export type RepoRunRequest = { jobId: string; script: string; cwd?: string; env?: Record<string, string>; timeoutMs?: number; isolated?: boolean };
export type RepoRunResult = { code: number | null; timedOut: boolean; ms: number };
/** type `run.log` (machine -> control plane, no id). */
export type RepoRunLog = { jobId: string; data: string };

/** type `list`: checkouts under `~/repos` and where each live session runs. */
export type RepoListResult = {
  repos: { dir: string; cwd: string; url: string | null; head: string | null; branch: string | null }[];
  sessions: { sessionId: string; cwd: string }[];
};

/** type `detach`: close a live agent session so it can be started again in another folder. */
export type RepoDetachRequest = { sessionId: string };
export type RepoDetachResult = { closed: boolean };

// ---- HTTP ----

/**
 * `POST /v1/threads/:id/repo`: move an existing thread into a repo ("cd"). The checkout is made
 * or reused on the thread's machine, then the thread's agent session starts again in that folder
 * (the thread's log continues; the harness starts with a fresh context).
 */
export type RepoCdRequest = {
  repo: RepoSpec;
  gitToken?: string;
  update?: boolean;
  mode?: RepoCloneMode;
  /** First prompt in the new folder, sent with the session start. */
  prompt?: string;
};
export type RepoCdResponse = { thread: ThreadInfo; checkout: RepoEnsureResult };

/** `GET /v1/machines/:id/repos` */
export type RepoListResponse = RepoListResult;
