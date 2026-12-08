import { existsSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import type { CloudClient } from "@cloud-ts/client";
import { cleanGitIdentity, parseRepoPath, validateGithubProxyRequest } from "@cloud-ts/protocol/ext/github";
import type {
  GitIdentity,
  GithubAccount,
  GithubAccountInfo,
  GithubConnectResponse,
  GithubDevicePoll,
  GithubDeviceStart,
  GithubProxyMode,
  GithubProxyRegister,
  GithubProxyRequest,
  GithubProxyResponse,
  GithubThreadOptions,
  GithubThreadStatus,
} from "@cloud-ts/protocol/ext/github";

// GitHub for a Cloud v2 chat, from this computer.
//
// "Use my GitHub login" is strictly opt-in (`cloud.useMyGitHubLogin: true`, default `false`).
// When opted in, this computer NEVER sends a raw GitHub token off the Mac:
//   - Only the single active `github.com` account (or the explicitly pinned `cloud.githubLoginAccount`)
//     is inspected — never scraping GHE/enterprise hosts or inactive accounts.
//   - Thread starts and refreshes send non-secret proxy metadata (`proxy: { proxy: true, user, host }`).
//   - When the Cloud VM needs git or GitHub API access for the thread's repo, the control plane
//     relays a `proxy.request` over the live socket to this Mac bridge. This bridge validates the
//     repository and path scope, reads the local `gh` token strictly on the Mac, injects
//     Authorization ONLY on the outbound HTTPS fetch (`redirect: "manual"`), strips sensitive
//     headers from the response, and returns `proxy.response`.

/** The cmux setting that lets a Cloud chat use this computer's GitHub login (opt-in, default false). */
export const GITHUB_LOGIN_SETTING = "cloud.useMyGitHubLogin";
/** Optional pinned github.com username when using this computer's GitHub login. */
export const GITHUB_LOGIN_ACCOUNT_SETTING = "cloud.githubLoginAccount";

type Env = Record<string, string | undefined>;

/** cmux's settings file (cmux-tui `cmux_config::location`): CMUX_NEXT_CONFIG_FILE, else under the config folder. */
export function settingsPath(env: Env = process.env): string {
  if (env.CMUX_NEXT_CONFIG_FILE) return env.CMUX_NEXT_CONFIG_FILE;
  const base = env.XDG_CONFIG_HOME || join(homedir(), ".config");
  return join(base, process.platform === "darwin" ? "cmux-next" : "cmux", "cmux-next.json");
}

/** JSON with comments and trailing commas, as cmux's settings file allows. */
function parseJsonc(text: string): unknown {
  let out = "";
  for (let i = 0; i < text.length; i++) {
    const c = text[i]!;
    if (c === '"') {
      const start = i;
      for (i++; i < text.length && text[i] !== '"'; i++) if (text[i] === "\\") i++;
      out += text.slice(start, i + 1);
    } else if (c === "/" && text[i + 1] === "/") while (i < text.length && text[i] !== "\n") i++;
    else if (c === "/" && text[i + 1] === "*") {
      i = text.indexOf("*/", i + 2);
      if (i < 0) break;
      i++;
    } else out += c;
  }
  return JSON.parse(out.replace(/,(\s*[}\]])/g, "$1"));
}

function readSettingsDoc(env: Env): Record<string, unknown> | undefined {
  const path = settingsPath(env);
  if (!existsSync(path)) return undefined;
  try {
    const doc = parseJsonc(readFileSync(path, "utf8"));
    return doc && typeof doc === "object" && !Array.isArray(doc) ? (doc as Record<string, unknown>) : undefined;
  } catch {
    return undefined;
  }
}

/** The setting that names a new Cloud chat's machine size when the chat picks none (Settings, Machines). */
export const DEFAULT_SIZE_SETTING = "cloud.defaultMachineSize";

/**
 * The machine size the person set as their default (`cloud.defaultMachineSize`: sm, md, lg, xl, 2xl), read from
 * the settings file at each use so a change needs no restart. None while it is `auto`, unset, not a size, or the
 * file cannot be read: the bridge's own default applies then.
 */
export function defaultMachineSize(env: Env = process.env): string | undefined {
  const doc = readSettingsDoc(env);
  if (!doc) return undefined;
  const value = doc[DEFAULT_SIZE_SETTING] ?? (doc.cloud as Record<string, unknown> | undefined)?.defaultMachineSize;
  return typeof value === "string" && ["sm", "md", "lg", "xl", "2xl"].includes(value) ? value : undefined;
}

/**
 * Whether this computer's GitHub login may be used by Cloud via the Mac reverse proxy.
 * Strictly opt-in (default `false`): only `true` when `CMUX_CLOUD_V2_GITHUB_LOGIN` is
 * `on|1|true` or the settings file sets `cloud.useMyGitHubLogin` to `true`.
 */
export function useMyGitHubLogin(env: Env = process.env): boolean {
  const forced = env.CMUX_CLOUD_V2_GITHUB_LOGIN?.toLowerCase();
  if (forced) return forced === "on" || forced === "1" || forced === "true";
  const doc = readSettingsDoc(env);
  if (!doc) return false;
  const flat = doc[GITHUB_LOGIN_SETTING];
  const nested = (doc.cloud as Record<string, unknown> | undefined)?.useMyGitHubLogin;
  return (flat ?? nested) === true;
}

/** Optional pinned `github.com` account login (`cloud.githubLoginAccount` or `CMUX_CLOUD_V2_GITHUB_ACCOUNT`). */
export function githubLoginAccount(env: Env = process.env): string | undefined {
  const forced = env.CMUX_CLOUD_V2_GITHUB_ACCOUNT?.trim();
  if (forced) return /^[\w.-]+$/.test(forced) ? forced : undefined;
  const doc = readSettingsDoc(env);
  if (!doc) return undefined;
  const flat = doc[GITHUB_LOGIN_ACCOUNT_SETTING];
  const nested = (doc.cloud as Record<string, unknown> | undefined)?.githubLoginAccount;
  const raw = flat ?? nested;
  if (typeof raw !== "string") return undefined;
  const trimmed = raw.trim();
  return /^[\w.-]+$/.test(trimmed) ? trimmed : undefined;
}

/** `gh` with this computer's own login only: never a token an agent's environment names. */
function ghRun(env: Env, args: string[]): string | undefined {
  const clean: Record<string, string> = {};
  for (const [k, v] of Object.entries(env)) if (v !== undefined && !/^(GH|GITHUB)_(TOKEN|ENTERPRISE_TOKEN)$/.test(k)) clean[k] = v;
  try {
    const r = Bun.spawnSync([env.CMUX_CLOUD_V2_GH || "gh", ...args], { env: clean, stdout: "pipe", stderr: "ignore", timeout: 15_000 });
    return r.exitCode === 0 ? r.stdout.toString() : undefined;
  } catch {
    return undefined;
  }
}

/** This computer's own GitHub token for `github.com` (and optionally a specific user). Used strictly locally on the Mac. */
export function ghToken(env: Env = process.env, user?: string): string | undefined {
  const args = ["auth", "token", "--hostname", "github.com", ...(user && /^[\w.-]+$/.test(user) ? ["--user", user] : [])];
  return ghRun(env, args)?.trim() || undefined;
}

/** Picks ONLY the single active (or explicitly pinned) `github.com` account. Never scrapes GHE or other hosts. */
function pickGithubDotComAccount(listed: string | undefined, pinned: string | undefined): GithubAccountInfo | undefined {
  if (!listed) return undefined;
  let hosts: Record<string, { host?: string; login?: string; active?: boolean; state?: string }[]> | undefined;
  try {
    hosts = (JSON.parse(listed) as { hosts?: typeof hosts }).hosts;
  } catch {
    return undefined;
  }
  if (!hosts || typeof hosts !== "object") return undefined;
  const raw = hosts["github.com"];
  if (!Array.isArray(raw)) return undefined;
  const valid = raw.filter((a) => typeof a?.login === "string" && /^[\w.-]+$/.test(a.login));
  if (!valid.length) return undefined;
  if (pinned) {
    const hit = valid.find((a) => a.login!.toLowerCase() === pinned.toLowerCase());
    return hit ? { host: "github.com", user: hit.login!, active: !!hit.active } : undefined;
  }
  const active = valid.find((a) => a.active) ?? valid[0]!;
  return { host: "github.com", user: active.login!, active: true };
}

/**
 * Reads the active (or pinned) `github.com` username straight from `gh`'s `hosts.yml` (< 1 ms,
 * zero subprocesses, zero tokens read). Only used when `CMUX_CLOUD_V2_GH` is unset so test
 * wrappers keep exercising the fake `gh` binary.
 */
function readGithubDotComAccountFromHostsYml(env: Env, pinned: string | undefined): GithubAccountInfo | undefined {
  if (env.CMUX_CLOUD_V2_GH) return undefined;
  const folder = env.GH_CONFIG_DIR || join(env.XDG_CONFIG_HOME || join(env.HOME || homedir(), ".config"), "gh");
  let text: string;
  try {
    text = readFileSync(join(folder, "hosts.yml"), "utf8");
  } catch {
    return undefined;
  }
  const lines = text.split(/\r?\n/);
  let inGithub = false;
  let inUsers = false;
  let usersIndent = -1;
  let activeUser: string | undefined;
  const users: string[] = [];
  for (const rawLine of lines) {
    const line = rawLine.replace(/\s+#.*$/, "");
    if (!line.trim()) continue;
    const indent = line.length - line.trimStart().length;
    const trimmed = line.trim();
    if (indent === 0) {
      inGithub = trimmed === "github.com:" || trimmed === '"github.com":' || trimmed === "'github.com':";
      inUsers = false;
      usersIndent = -1;
      continue;
    }
    if (!inGithub) continue;
    if (inUsers) {
      if (indent <= usersIndent) {
        inUsers = false;
      } else if (indent > usersIndent) {
        const match = /^([A-Za-z0-9_.-]+):/.exec(trimmed);
        if (match && !users.includes(match[1]!)) users.push(match[1]!);
        continue;
      }
    }
    if (trimmed === "users:") {
      inUsers = true;
      usersIndent = indent;
      continue;
    }
    const userMatch = /^user:\s*["']?([A-Za-z0-9_.-]+)["']?$/.exec(trimmed);
    if (userMatch) activeUser = userMatch[1]!;
  }
  if (pinned) {
    const hit =
      (activeUser && activeUser.toLowerCase() === pinned.toLowerCase() ? activeUser : undefined) ??
      users.find((u) => u.toLowerCase() === pinned.toLowerCase());
    return hit ? { host: "github.com", user: hit, active: hit === activeUser } : undefined;
  }
  const chosen = activeUser ?? users[0];
  return chosen ? { host: "github.com", user: chosen, active: true } : undefined;
}

/**
 * Inspects ONLY the single active (or pinned `cloud.githubLoginAccount`) `github.com` account
 * without returning any token. Never scrapes other hosts (GHE) or inactive accounts.
 */
export function ghAccountInfo(env: Env = process.env): GithubAccountInfo | undefined {
  const pinned = githubLoginAccount(env);
  const fromFile = readGithubDotComAccountFromHostsYml(env, pinned);
  if (fromFile) return fromFile;
  const listed = ghRun(env, ["auth", "status", "--json", "hosts"]);
  if (listed !== undefined) {
    return pickGithubDotComAccount(listed, pinned);
  }
  // Older gh (< 2.50) without `--json hosts`: verify github.com login exists without exposing the token.
  const token = ghToken(env, pinned);
  return token ? { host: "github.com", user: pinned ?? "", active: true } : undefined;
}

/**
 * Reads ONLY the single active (or pinned `cloud.githubLoginAccount`) `github.com` account with its
 * token, strictly for local Mac operations (picker / Mac proxy). Never scrapes GHE or inactive accounts.
 */
export function ghAccounts(env: Env = process.env): GithubAccount[] | undefined {
  const pinned = githubLoginAccount(env);
  const fromFile = readGithubDotComAccountFromHostsYml(env, pinned);
  if (fromFile) {
    const token = ghToken(env, fromFile.user);
    return token ? [{ host: "github.com", user: fromFile.user, token, active: true }] : undefined;
  }
  const listed = ghRun(env, ["auth", "status", "--json", "hosts"]);
  if (listed !== undefined) {
    const picked = pickGithubDotComAccount(listed, pinned);
    if (!picked) return undefined;
    const token = ghToken(env, picked.user);
    return token ? [{ host: "github.com", user: picked.user, token, active: true }] : undefined;
  }
  const token = ghToken(env, pinned);
  return token ? [{ host: "github.com", user: pinned ?? "", token, active: true }] : undefined;
}

/**
 * Who this computer's commits are by: `git config --global user.name` and `user.email`. It goes with every
 * Cloud start, login or none (it is no secret), so a commit made on the machine is the person's. Nothing else
 * of the git config is read: no signing key, no credential helper. `CMUX_CLOUD_V2_GIT_IDENTITY=off` sends none.
 */
export function gitIdentity(env: Env = process.env): GitIdentity | undefined {
  const off = env.CMUX_CLOUD_V2_GIT_IDENTITY?.toLowerCase();
  if (off === "off" || off === "0" || off === "false") return undefined;
  const read = (key: string) => {
    try {
      const r = Bun.spawnSync([env.CMUX_CLOUD_V2_GIT || "git", "config", "--global", "--get", key], {
        env: env as Record<string, string>,
        stdout: "pipe",
        stderr: "ignore",
        timeout: 5_000,
      });
      return r.exitCode === 0 ? r.stdout.toString().trim() : "";
    } catch {
      return "";
    }
  };
  return cleanGitIdentity({ name: read("user.name"), email: read("user.email") });
}

// ---- async reads without blocking the bridge ----

async function runSoon(argv: string[], env: Record<string, string>, timeoutMs: number): Promise<string | undefined> {
  try {
    const p = Bun.spawn(argv, { env, stdin: "ignore", stdout: "pipe", stderr: "ignore" });
    const timer = setTimeout(() => p.kill(), timeoutMs);
    const out = await new Response(p.stdout).text();
    const code = await p.exited;
    clearTimeout(timer);
    return code === 0 ? out : undefined;
  } catch {
    return undefined;
  }
}

function ghRunSoon(env: Env, args: string[]): Promise<string | undefined> {
  const clean: Record<string, string> = {};
  for (const [k, v] of Object.entries(env)) if (v !== undefined && !/^(GH|GITHUB)_(TOKEN|ENTERPRISE_TOKEN)$/.test(k)) clean[k] = v;
  return runSoon([env.CMUX_CLOUD_V2_GH || "gh", ...args], clean, 15_000);
}

/** Async read of this computer's single `github.com` token (strictly local to Mac). */
export async function ghTokenSoon(env: Env = process.env, user?: string): Promise<string | undefined> {
  const args = ["auth", "token", "--hostname", "github.com", ...(user && /^[\w.-]+$/.test(user) ? ["--user", user] : [])];
  return (await ghRunSoon(env, args))?.trim() || undefined;
}

const accountInfoAsked = new WeakMap<Env, Promise<GithubAccountInfo | undefined>>();

/** Async `ghAccountInfo`: inspects ONLY the single active (or pinned) `github.com` account without reading tokens when `gh` supports `--json hosts`. */
export function ghAccountInfoSoon(env: Env = process.env): Promise<GithubAccountInfo | undefined> {
  const asked = accountInfoAsked.get(env);
  if (asked) return asked;
  const read = readAccountInfoSoon(env).finally(() => accountInfoAsked.delete(env));
  accountInfoAsked.set(env, read);
  return read;
}

async function readAccountInfoSoon(env: Env): Promise<GithubAccountInfo | undefined> {
  const pinned = githubLoginAccount(env);
  const fromFile = readGithubDotComAccountFromHostsYml(env, pinned);
  if (fromFile) return fromFile;
  const listed = await ghRunSoon(env, ["auth", "status", "--json", "hosts"]);
  if (listed !== undefined) {
    return pickGithubDotComAccount(listed, pinned);
  }
  const token = await ghTokenSoon(env, pinned);
  return token ? { host: "github.com", user: pinned ?? "", active: true } : undefined;
}

/** A read of the accounts under way: whoever asks meanwhile takes the same one. */
const accountsAsked = new WeakMap<Env, Promise<GithubAccount[] | undefined>>();

/** `ghAccounts`, async. Reads ONLY the single active/pinned `github.com` account. */
export function ghAccountsSoon(env: Env = process.env): Promise<GithubAccount[] | undefined> {
  const asked = accountsAsked.get(env);
  if (asked) return asked;
  const read = readAccountsSoon(env).finally(() => accountsAsked.delete(env));
  accountsAsked.set(env, read);
  return read;
}

async function readAccountsSoon(env: Env): Promise<GithubAccount[] | undefined> {
  const pinned = githubLoginAccount(env);
  const fromFile = readGithubDotComAccountFromHostsYml(env, pinned);
  if (fromFile) {
    const token = await ghTokenSoon(env, fromFile.user);
    return token ? [{ host: "github.com", user: fromFile.user, token, active: true }] : undefined;
  }
  const listed = await ghRunSoon(env, ["auth", "status", "--json", "hosts"]);
  if (listed !== undefined) {
    const picked = pickGithubDotComAccount(listed, pinned);
    if (!picked) return undefined;
    const token = await ghTokenSoon(env, picked.user);
    return token ? [{ host: "github.com", user: picked.user, token, active: true }] : undefined;
  }
  const token = await ghTokenSoon(env, pinned);
  return token ? [{ host: "github.com", user: pinned ?? "", token, active: true }] : undefined;
}

/** `gitIdentity`, with the name and the address read at once. */
export async function gitIdentitySoon(env: Env = process.env): Promise<GitIdentity | undefined> {
  const off = env.CMUX_CLOUD_V2_GIT_IDENTITY?.toLowerCase();
  if (off === "off" || off === "0" || off === "false") return undefined;
  const clean: Record<string, string> = {};
  for (const [k, v] of Object.entries(env)) if (v !== undefined) clean[k] = v;
  const read = async (key: string) => (await runSoon([env.CMUX_CLOUD_V2_GIT || "git", "config", "--global", "--get", key], clean, 5_000))?.trim() ?? "";
  const [name, email] = await Promise.all([read("user.name"), read("user.email")]);
  return cleanGitIdentity({ name, email });
}

/** The token of the active github.com account. */
export const activeToken = (accounts: GithubAccount[] | undefined) =>
  (accounts?.find((a) => a.host === "github.com" && a.active) ?? accounts?.find((a) => a.host === "github.com"))?.token;

// ---------- repo-scoped Mac reverse proxy ----------

const SAFE_REQ_HEADERS = new Set([
  "accept",
  "accept-encoding",
  "content-type",
  "content-encoding",
  "git-protocol",
  "x-github-api-version",
  "if-none-match",
  "if-modified-since",
  "range",
  "user-agent",
]);

const STRIP_RES_HEADERS = new Set([
  "authorization",
  "cookie",
  "set-cookie",
  "www-authenticate",
  "proxy-authenticate",
  "proxy-authorization",
  "transfer-encoding",
  "connection",
  "keep-alive",
]);

const MAX_PROXY_BODY_BYTES = 50 * 1024 * 1024;

export type MacProxyOptions = {
  allowedRepos: Iterable<string>;
  user?: string;
  host?: string;
  env?: Env;
  fetch?: (input: string, init?: RequestInit) => Promise<Response>;
  getToken?: () => Promise<string | undefined>;
  webBase?: string;
  apiBase?: string;
};

/**
 * Executes a single repo-scoped GitHub proxy request strictly on the Mac.
 * - Validates repo, method, path, query, and GraphQL scope (403 on any violation).
 * - Reads the local `gh` token only on the Mac and injects Authorization only on outbound HTTPS fetch.
 * - Uses `redirect: "manual"` and blocks any 3xx redirect with 403.
 * - Strips auth/cookie/www-authenticate headers from the upstream response.
 */
export async function executeMacGithubProxy(req: GithubProxyRequest, opts: MacProxyOptions): Promise<GithubProxyResponse> {
  const bodyBytes = req.bodyBase64 ? Buffer.from(req.bodyBase64, "base64") : undefined;
  const bodyText = bodyBytes && req.kind === "api" ? bodyBytes.toString("utf8") : undefined;
  const check = validateGithubProxyRequest(req, opts.allowedRepos, bodyText, {
    webBase: opts.webBase ?? opts.env?.CLOUD_TS_GITHUB_WEB_URL ?? "https://github.com",
    apiBase: opts.apiBase ?? opts.env?.CLOUD_TS_GITHUB_API_URL ?? "https://api.github.com",
  });
  if (!check.ok) {
    return { id: req.id, status: check.status, headers: {}, error: check.error };
  }
  const env = opts.env ?? process.env;
  const token = opts.getToken ? await opts.getToken() : await ghTokenSoon(env, opts.user || undefined);
  if (!token) {
    return { id: req.id, status: 401, headers: {}, error: "no GitHub login found on your Mac (run `gh auth login`)" };
  }
  const outHeaders: Record<string, string> = {};
  for (const [k, v] of Object.entries(req.headers ?? {})) {
    const lk = k.toLowerCase();
    if (SAFE_REQ_HEADERS.has(lk) && typeof v === "string") outHeaders[lk] = v;
  }
  if (!outHeaders["user-agent"]) outHeaders["user-agent"] = req.kind === "git" ? "git/2.40" : "cmux-github-proxy";
  if (req.kind === "api" && !outHeaders.accept) outHeaders.accept = "application/vnd.github+json";
  outHeaders.authorization =
    req.kind === "git" ? `Basic ${Buffer.from(`x-access-token:${token}`).toString("base64")}` : `Bearer ${token}`;

  const doFetch = opts.fetch ?? ((input: string, init?: RequestInit) => fetch(input, init));
  let res: Response;
  try {
    res = await doFetch(check.upstreamUrl, {
      method: req.method.toUpperCase(),
      headers: outHeaders,
      body: bodyBytes && req.method.toUpperCase() !== "GET" && req.method.toUpperCase() !== "HEAD" ? bodyBytes : undefined,
      redirect: "manual",
    });
  } catch (e) {
    return { id: req.id, status: 502, headers: {}, error: `GitHub upstream unreachable: ${(e as Error).message}` };
  }
  // Never follow or leak redirects (blocks credential-exfiltration or cross-repo redirect tricks).
  if (res.status >= 300 && res.status < 400) {
    return { id: req.id, status: 403, headers: {}, error: "upstream redirect blocked by GitHub proxy" };
  }
  const cleanHeaders: Record<string, string> = {};
  res.headers.forEach((v, k) => {
    const lk = k.toLowerCase();
    if (!STRIP_RES_HEADERS.has(lk)) cleanHeaders[lk] = v;
  });
  const buf = Buffer.from(await res.arrayBuffer());
  if (buf.byteLength > MAX_PROXY_BODY_BYTES) {
    return { id: req.id, status: 502, headers: {}, error: "upstream response exceeded proxy size limit" };
  }
  return {
    id: req.id,
    status: res.status,
    headers: cleanHeaders,
    ...(buf.byteLength ? { bodyBase64: buf.toString("base64") } : {}),
  };
}

// ---------- the composer's repository picker ----------

export type PickerRepo = { full_name: string; private: boolean; default_branch: string | null };
export type GithubPicker = {
  /** The selected github.com account (no tokens). */
  accounts: { host: string; user: string; active: boolean }[];
  /** Whether the login is enabled for Cloud (`cloud.useMyGitHubLogin`). */
  carried: boolean;
  repos: PickerRepo[];
  /** More repositories exist than were read. */
  truncated: boolean;
  query: string | null;
  /** Why the repositories could not be read, in words. */
  error?: string;
  /** This is what was kept from an earlier read: a newer answer follows. */
  pending?: boolean;
};

/** Pages of 100 read for the open list, and for a search. */
const PICKER_PAGES = 3;
const SEARCH_PAGES = 10;

async function ghApi(env: Env, token: string, path: string): Promise<unknown> {
  if (!env.CMUX_CLOUD_V2_GH) {
    const base = (env.CLOUD_TS_GITHUB_API_URL || "https://api.github.com").replace(/\/+$/, "");
    const url = `${base}/${path.replace(/^\/+/, "")}`;
    const res = await fetch(url, {
      headers: {
        Authorization: `Bearer ${token}`,
        Accept: "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "cmux-github-picker",
      },
      redirect: "manual",
      signal: AbortSignal.timeout(20_000),
    });
    if (!res.ok) {
      const body = await res.text().catch(() => "");
      if (res.status === 429 || (res.status === 403 && /rate limit/i.test(body))) {
        throw new Error("GitHub is rate limiting this account; try again in a minute");
      }
      throw new Error((body.trim().split("\n").pop() || `GitHub API returned ${res.status}`).slice(0, 200));
    }
    return res.json();
  }
  const clean: Record<string, string> = {};
  for (const [k, v] of Object.entries(env)) if (v !== undefined && !/^(GH|GITHUB)_(TOKEN|ENTERPRISE_TOKEN)$/.test(k)) clean[k] = v;
  const child = Bun.spawn([env.CMUX_CLOUD_V2_GH, "api", "-H", "Accept: application/vnd.github+json", path], {
    env: { ...clean, GH_TOKEN: token, GH_PROMPT_DISABLED: "1" },
    stdout: "pipe",
    stderr: "pipe",
  });
  const timer = setTimeout(() => child.kill(), 20_000);
  try {
    const [out, err, code] = await Promise.all([new Response(child.stdout).text(), new Response(child.stderr).text(), child.exited]);
    if (code !== 0) throw new Error(/rate limit/i.test(err) ? "GitHub is rate limiting this account; try again in a minute" : (err.trim().split("\n").pop() ?? "gh failed").slice(0, 200));
    return JSON.parse(out);
  } finally {
    clearTimeout(timer);
  }
}

function pickerRepo(raw: unknown): PickerRepo | undefined {
  const r = (raw ?? {}) as { full_name?: unknown; private?: unknown; default_branch?: unknown };
  if (typeof r.full_name !== "string" || !/^[A-Za-z0-9][\w.-]*\/[\w.-]+$/.test(r.full_name) || /\/\.{1,2}$/.test(r.full_name)) return undefined;
  return { full_name: r.full_name, private: r.private === true, default_branch: typeof r.default_branch === "string" && r.default_branch ? r.default_branch : null };
}

/** What was read of one account's repositories, kept beside the bridge's state so the menu opens at once. */
type PickerCache = { at: number; accounts: Record<string, { repos: PickerRepo[]; pages: number; complete: boolean }> };
/** How long a read list is shown before it is read again. */
const PICKER_FRESH_MS = 10 * 60_000;

function readCache(path: string | undefined, anyAge = false): PickerCache {
  try {
    const c = path && existsSync(path) ? (JSON.parse(readFileSync(path, "utf8")) as PickerCache) : undefined;
    if (c && typeof c.at === "number" && c.accounts && typeof c.accounts === "object" && (anyAge || Date.now() - c.at < PICKER_FRESH_MS)) return c;
  } catch {}
  return { at: 0, accounts: {} };
}

/**
 * The picker's answer. Only invokes `gh auth token` when `explicit` is true (user-initiated picker
 * request) or `useMyGitHubLogin(env)` is enabled — never silently in background when opt-in is off.
 * Only inspects the single active (or pinned) `github.com` account.
 */
export async function githubPicker(
  env: Env = process.env,
  query: string | null = null,
  cachePath?: string,
  kept = false,
  explicit = false,
  opts?: { preloadedAccounts?: GithubAccount[]; onPartial?: (picker: GithubPicker) => void },
): Promise<GithubPicker> {
  const carried = useMyGitHubLogin(env);
  if (!explicit && !carried) {
    return { accounts: [], carried: false, repos: [], truncated: false, query };
  }
  const all = (opts?.preloadedAccounts ?? (await ghAccountsSoon(env)) ?? []).filter((a) => a.host === "github.com");
  const accounts = [...all].sort((a, b) => Number(b.active) - Number(a.active)).slice(0, 1);
  const out: GithubPicker = { accounts: accounts.map(({ host, user, active }) => ({ host, user, active })), carried, repos: [], truncated: false, query };
  if (!accounts.length) return out;
  const words = (query ?? "").trim().toLowerCase().split(/\s+/).filter(Boolean);
  const named = /^[A-Za-z0-9][\w.-]*\/[\w.-]+$/.test(query?.trim() ?? "") ? query!.trim() : undefined;
  const cache = readCache(cachePath, kept);
  if (kept && (Date.now() - cache.at >= PICKER_FRESH_MS || accounts.some((a) => !cache.accounts[a.user || "-"]))) out.pending = true;
  const matches = (r: PickerRepo) => words.every((w) => r.full_name.toLowerCase().includes(w));
  let failure: string | undefined;
  let wrote = false;
  const appendPage = (had: { repos: PickerRepo[]; pages: number; complete: boolean }, list: unknown) => {
    if (!Array.isArray(list)) throw new Error("GitHub answered something that is no repository list");
    const seen = new Set(had.repos.map((x) => x.full_name));
    for (const raw of list) {
      const r = pickerRepo(raw);
      if (r && !seen.has(r.full_name)) {
        seen.add(r.full_name);
        had.repos.push(r);
      }
    }
    had.pages += 1;
    had.complete = list.length < 100;
    wrote = true;
  };
  const collect = () => {
    const seen = new Set<string>();
    out.repos = [];
    out.truncated = false;
    for (const account of accounts) {
      const had = cache.accounts[account.user || "-"];
      if (!had) continue;
      if (!had.complete) out.truncated = true;
      for (const r of had.repos) {
        const k = r.full_name.toLowerCase();
        if (seen.has(k) || !matches(r)) continue;
        seen.add(k);
        out.repos.push(r);
      }
    }
  };
  const read = async (account: GithubAccount, upTo: number) => {
    const key = account.user || "-";
    const had = (cache.accounts[key] ??= { repos: [], pages: 0, complete: false });
    if (kept || had.complete || had.pages >= upTo) return had;
    try {
      // Fetch the first uncached page first so users with <= 100 repos finish in 1 request,
      // and users with > 100 repos see their top 100 immediately while remaining pages load in parallel.
      const firstPage = had.pages + 1;
      const firstList = await ghApi(env, account.token, `user/repos?per_page=100&sort=pushed&page=${firstPage}`);
      appendPage(had, firstList);
      if (!had.complete && had.pages < upTo) {
        if (opts?.onPartial && firstPage === 1) {
          collect();
          if (out.repos.length) opts.onPartial({ ...out, repos: [...out.repos], pending: true });
        }
        const remaining: number[] = [];
        for (let p = had.pages + 1; p <= upTo; p++) remaining.push(p);
        const results = await Promise.all(
          remaining.map((p) => ghApi(env, account.token, `user/repos?per_page=100&sort=pushed&page=${p}`)),
        );
        for (const list of results) {
          appendPage(had, list);
          if (had.complete) break;
        }
      }
    } catch (e) {
      failure = (e as Error).message;
    }
    return had;
  };
  for (const account of accounts) await read(account, PICKER_PAGES);
  collect();
  if (!kept && words.length && !out.repos.length && out.truncated) {
    if (named) {
      for (const account of accounts) {
        const r = pickerRepo(await ghApi(env, account.token, `repos/${named}`).catch(() => undefined));
        if (!r) continue;
        out.repos = [r];
        break;
      }
    }
    if (!out.repos.length) {
      for (const account of accounts) await read(account, SEARCH_PAGES);
      collect();
    } else out.truncated = false;
  }
  if (wrote && cachePath) {
    try {
      if (!cache.at) cache.at = Date.now();
      writeFileSync(cachePath, JSON.stringify(cache), { mode: 0o600 });
    } catch {}
  }
  if (!out.repos.length && failure) out.error = failure;
  return out;
}

const proxyPrint = (p: GithubProxyMode) => `proxy:${p.host}/${p.user}`;
const identityPrint = (i: GitIdentity | undefined) => (i ? `${i.name ?? ""}\n${i.email ?? ""}` : "");

export type GithubMeta = {
  login: GithubThreadStatus["githubLogin"];
  user: string | null;
  repo: string | null;
  source: GithubThreadStatus["source"];
  needs: GithubThreadStatus["needs"];
  proxy?: boolean;
  loginRejected?: boolean;
  /** The gh accounts on the machine (no tokens). */
  accounts?: GithubThreadStatus["accounts"];
  /** The page that connects GitHub for the team, after `connect`. */
  connectUrl?: string;
  /** A device sign-in in progress (`device`): the code to type at `verificationUri`. */
  device?: { userCode: string; verificationUri: string; state: GithubDevicePoll["state"] };
};

/**
 * What changes when this computer's gh accounts do: gh's own `hosts.yml` (a login, a logout, a switch, a
 * refreshed token all rewrite it), as its time and size. None for a gh named outright (CMUX_CLOUD_V2_GH: a
 * wrapper or a test's, which keeps no file this can watch) and when the file cannot be read: gh is asked then.
 */
export function ghAccountsMark(env: Env = process.env): string | undefined {
  if (env.CMUX_CLOUD_V2_GH) return undefined;
  const folder = env.GH_CONFIG_DIR || join(env.XDG_CONFIG_HOME || join(env.HOME || homedir(), ".config"), "gh");
  try {
    const st = statSync(join(folder, "hosts.yml"));
    return `${st.mtimeMs}:${st.size}`;
  } catch {
    return undefined;
  }
}

/** How long gh's accounts, read and found to be what the thread has, are taken as unchanged while `hosts.yml` is. */
export const GH_UNCHANGED_MS = 10 * 60_000;

/** How long a read of the start's GitHub field begun ahead of the start stands in for a new one. */
export const FIELDS_FRESH_MS = 60_000;

type ProxyThreadEntry = {
  threadId: string;
  sessionId?: string;
  user: string;
  host: string;
  allowedRepos: Set<string>;
};

export class GithubLogin {
  /** What each thread was last sent (non-secret proxy key or ""). No token is ever sent or kept. */
  private readonly sent = new Map<string, string>();
  /** The git identity each thread was last sent, as text. */
  private readonly sentIdentity = new Map<string, string>();
  /** When each thread's account info was last checked, and gh's `hosts.yml` then (`ghAccountsMark`). */
  private readonly compared = new Map<string, { at: number; mark: string }>();
  private readonly statuses = new Map<string, GithubMeta>();
  private readonly devices = new Map<string, GithubDeviceStart & { state: GithubDevicePoll["state"] }>();
  /** Active threads served by this Mac's reverse proxy, keyed by threadId. */
  private readonly proxyThreads = new Map<string, ProxyThreadEntry>();

  constructor(
    private readonly client: CloudClient,
    private readonly env: Env = process.env,
    private readonly log?: (line: string) => void,
    private readonly onProxyChange?: () => void,
    private readonly proxyFetch?: (input: string, init?: RequestInit) => Promise<Response>,
  ) {}

  /**
   * The `github` field of a thread's start: non-secret proxy mode `{ proxy: { proxy: true, user, host } }`
   * when opted in, or why none comes, plus this computer's git identity. ZERO tokens leave this Mac.
   */
  startFields(): GithubThreadOptions {
    const identity = gitIdentity(this.env);
    const who = identity ? { identity } : {};
    if (!useMyGitHubLogin(this.env)) return { github: { login: "not_carried", ...who } };
    const account = ghAccountInfo(this.env);
    if (!account) return { github: { login: "none", ...who } };
    return { github: { proxy: { proxy: true, user: account.user, host: "github.com" }, ...who } };
  }

  /** A read of the start's `github` field begun ahead of the start, and when: kept in this process only. */
  private ahead: { at: number; carried: boolean; fields: Promise<GithubThreadOptions> } | undefined;

  private async readFields(carried = useMyGitHubLogin(this.env)): Promise<GithubThreadOptions> {
    const [identity, account] = await Promise.all([gitIdentitySoon(this.env), carried ? ghAccountInfoSoon(this.env) : undefined]);
    const who = identity ? { identity } : {};
    if (!carried) return { github: { login: "not_carried", ...who } };
    if (!account) return { github: { login: "none", ...who } };
    return { github: { proxy: { proxy: true, user: account.user, host: "github.com" }, ...who } };
  }

  /**
   * Begins reading what `startFields` answers, so a start that follows within `FIELDS_FRESH_MS` does not wait
   * for `gh`. When `useMyGitHubLogin` is false (default), spawns ZERO `gh` calls.
   */
  warm(now = Date.now()): void {
    if (this.ahead && now - this.ahead.at < FIELDS_FRESH_MS) return;
    const carried = useMyGitHubLogin(this.env);
    const fields = this.readFields(carried);
    fields.catch(() => {});
    this.ahead = { at: now, carried, fields };
  }

  /**
   * `startFields` without holding the bridge still: the read `warm` began when it is fresh, else a new one.
   * Re-checks `useMyGitHubLogin` now: a login turned off since the chat opened is never used.
   */
  startFieldsSoon(now = Date.now()): Promise<GithubThreadOptions> {
    const ahead = this.ahead;
    this.ahead = undefined;
    const carried = useMyGitHubLogin(this.env);
    return ahead && ahead.carried === carried && now - ahead.at < FIELDS_FRESH_MS ? ahead.fields.catch(() => this.readFields(carried)) : this.readFields(carried);
  }

  /** Record a thread's sessionId and allowed repo for Mac reverse proxy validation. */
  bindThread(threadId: string, info: { sessionId?: string; repo?: string | null; proxy?: GithubProxyMode }) {
    const existing = this.proxyThreads.get(threadId);
    const repo = parseRepoPath(info.repo);
    if (existing) {
      if (info.sessionId) existing.sessionId = info.sessionId;
      if (repo) existing.allowedRepos.add(repo);
      if (info.proxy) {
        existing.user = info.proxy.user;
        existing.host = info.proxy.host;
      }
      return;
    }
    if (info.proxy) {
      const allowedRepos = new Set<string>();
      if (repo) allowedRepos.add(repo);
      this.proxyThreads.set(threadId, {
        threadId,
        sessionId: info.sessionId,
        user: info.proxy.user,
        host: info.proxy.host,
        allowedRepos,
      });
    }
  }

  /** After the thread started with `fields`: remember what it has and register Mac proxy if active. */
  started(threadId: string, fields: GithubThreadOptions, info?: { sessionId?: string; repo?: string | null }) {
    const p = fields.github?.proxy;
    this.sent.set(threadId, p ? proxyPrint(p) : "");
    this.sentIdentity.set(threadId, identityPrint(fields.github?.identity));
    if (p) {
      this.bindThread(threadId, { sessionId: info?.sessionId, repo: info?.repo, proxy: p });
      const mark = ghAccountsMark(this.env);
      if (mark) this.compared.set(threadId, { at: Date.now(), mark });
      this.onProxyChange?.();
    }
  }

  /** Current Mac reverse proxy registrations to announce on the live socket. */
  proxyRegistrations(): GithubProxyRegister[] {
    const groups = new Map<string, GithubProxyRegister>();
    for (const entry of this.proxyThreads.values()) {
      const k = `${entry.host}/${entry.user}`;
      const g = groups.get(k) ?? { threadIds: [], user: entry.user, host: entry.host };
      g.threadIds.push(entry.threadId);
      groups.set(k, g);
    }
    return [...groups.values()];
  }

  /** Handles an incoming `proxy.request` from the control plane on the live socket. */
  async handleProxyRequest(req: GithubProxyRequest): Promise<GithubProxyResponse> {
    if (!useMyGitHubLogin(this.env)) {
      return { id: req.id, status: 403, headers: {}, error: `${GITHUB_LOGIN_SETTING} is disabled on your Mac` };
    }
    let hit: ProxyThreadEntry | undefined;
    for (const entry of this.proxyThreads.values()) {
      if (entry.sessionId && entry.sessionId === req.sessionId) {
        hit = entry;
        break;
      }
    }
    if (!hit) {
      return { id: req.id, status: 403, headers: {}, error: "session is not registered for Mac GitHub proxy" };
    }
    return executeMacGithubProxy(req, {
      allowedRepos: hit.allowedRepos,
      user: hit.user,
      host: hit.host,
      env: this.env,
      fetch: this.proxyFetch,
    });
  }

  /** The identity alone, when it changed here or this process has not sent it (a login is not needed for it). */
  private async refreshIdentity(threadId: string): Promise<void> {
    const identity = await gitIdentitySoon(this.env);
    if (!identity || this.sentIdentity.get(threadId) === identityPrint(identity)) return;
    this.note(threadId, await this.client.call<GithubThreadStatus>("PUT", `/v1/github/threads/${threadId}/login`, { identity }));
    this.sentIdentity.set(threadId, identityPrint(identity));
  }

  /**
   * Before a later prompt: announce proxy mode when opted in and changed (or not yet sent),
   * or forget it when the setting went off. NEVER sends raw tokens.
   */
  async refresh(threadId: string, info?: { sessionId?: string; repo?: string | null }): Promise<void> {
    try {
      if (!useMyGitHubLogin(this.env)) {
        const had = this.sent.get(threadId);
        if (had && had !== "") {
          await this.client.call("DELETE", `/v1/github/threads/${threadId}/login`);
          this.sent.set(threadId, "");
          this.proxyThreads.delete(threadId);
          this.onProxyChange?.();
        } else if (had === undefined && this.proxyThreads.has(threadId)) {
          await this.client.call("DELETE", `/v1/github/threads/${threadId}/login`);
          this.sent.set(threadId, "");
          this.proxyThreads.delete(threadId);
          this.onProxyChange?.();
        }
        await this.refreshIdentity(threadId);
        return;
      }
      const mark = ghAccountsMark(this.env);
      const before = this.compared.get(threadId);
      if (mark && before && before.mark === mark && this.sent.has(threadId) && Date.now() - before.at < GH_UNCHANGED_MS) {
        return await this.refreshIdentity(threadId);
      }
      const account = await ghAccountInfoSoon(this.env);
      const same = () => mark && this.compared.set(threadId, { at: Date.now(), mark });
      if (!account) {
        return await this.refreshIdentity(threadId);
      }
      const proxy: GithubProxyMode = { proxy: true, user: account.user, host: "github.com" };
      const print = proxyPrint(proxy);
      if (this.sent.get(threadId) === print) {
        same();
        return await this.refreshIdentity(threadId);
      }
      const identity = await gitIdentitySoon(this.env);
      const body = { proxy, ...(identity ? { identity } : {}) };
      this.note(threadId, await this.client.call<GithubThreadStatus>("PUT", `/v1/github/threads/${threadId}/login`, body));
      this.sent.set(threadId, print);
      this.sentIdentity.set(threadId, identityPrint(body.identity));
      this.bindThread(threadId, { sessionId: info?.sessionId, repo: info?.repo, proxy });
      this.onProxyChange?.();
      same();
    } catch (e) {
      this.log?.(`github login: ${(e as Error).message}`);
    }
  }

  private note(threadId: string, s: GithubThreadStatus, connectUrl?: string): GithubMeta {
    const m: GithubMeta = {
      login: s.githubLogin,
      user: s.githubUser,
      repo: s.repo,
      source: s.source,
      needs: s.needs,
      ...(s.proxy ? { proxy: true } : {}),
      ...(s.loginRejected ? { loginRejected: true } : {}),
      ...(s.accounts ? { accounts: s.accounts } : {}),
      ...(connectUrl ? { connectUrl } : {}),
    };
    const device = this.devices.get(threadId);
    if (device) m.device = { userCode: device.userCode, verificationUri: device.verificationUri, state: device.state };
    this.statuses.set(threadId, m);
    return m;
  }

  /** What the thread's repository has and needs now (and how a device sign-in stands). */
  async status(threadId: string): Promise<GithubMeta> {
    const d = this.devices.get(threadId);
    if (d?.state === "pending") {
      try {
        d.state = (await this.client.call<GithubDevicePoll>("GET", `/v1/github/device/${d.pollId}`)).state;
      } catch (e) {
        this.log?.(`github device: ${(e as Error).message}`);
      }
    }
    return this.note(threadId, await this.client.call<GithubThreadStatus>("GET", `/v1/github/threads/${threadId}`));
  }

  /**
   * GitHub's device sign-in, relayed by the control plane: the answer's `device` names the
   * code the person types at GitHub's page; `status` says when it is done, and the login is
   * then carried for this thread. For a computer with no gh login.
   */
  async device(threadId: string): Promise<GithubMeta> {
    const d = await this.client.call<GithubDeviceStart>("POST", "/v1/github/device", { threadId });
    this.devices.set(threadId, { ...d, state: "pending" });
    return this.status(threadId);
  }

  /** The Connect GitHub button: the page to open, and the status to show beside it. */
  async connect(threadId: string): Promise<GithubMeta> {
    const c = await this.client.call<GithubConnectResponse>("POST", "/v1/github/connect", {});
    return this.note(threadId, await this.client.call<GithubThreadStatus>("GET", `/v1/github/threads/${threadId}`), c.url);
  }

  /** Enable Mac reverse proxy login for this thread now (NEVER sends raw tokens). */
  async carry(threadId: string, info?: { sessionId?: string; repo?: string | null }): Promise<GithubMeta> {
    if (!useMyGitHubLogin(this.env)) throw new Error(`${GITHUB_LOGIN_SETTING} is off in cmux Settings`);
    const account = ghAccountInfo(this.env);
    if (!account) throw new Error("this computer has no GitHub login (run `gh auth login`)");
    const proxy: GithubProxyMode = { proxy: true, user: account.user, host: "github.com" };
    const identity = gitIdentity(this.env);
    const body = { proxy, ...(identity ? { identity } : {}) };
    const m = this.note(threadId, await this.client.call<GithubThreadStatus>("PUT", `/v1/github/threads/${threadId}/login`, body));
    this.sent.set(threadId, proxyPrint(proxy));
    this.bindThread(threadId, { sessionId: info?.sessionId, repo: info?.repo, proxy });
    this.onProxyChange?.();
    return m;
  }

  async forget(threadId: string): Promise<GithubMeta> {
    this.sent.set(threadId, "");
    this.proxyThreads.delete(threadId);
    this.onProxyChange?.();
    return this.note(threadId, await this.client.call<GithubThreadStatus>("DELETE", `/v1/github/threads/${threadId}/login`));
  }

  /** The last status read for a thread, for the chat's `_meta`. */
  last(threadId: string | undefined): GithubMeta | undefined {
    return threadId ? this.statuses.get(threadId) : undefined;
  }
}
