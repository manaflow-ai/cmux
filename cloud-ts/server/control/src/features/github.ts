import type { CreateThreadRequest, Ext, Principal, ThreadInfo } from "@cloud-ts/protocol";
import { newId } from "@cloud-ts/protocol";
import {
  GITHUB_ENV,
  GITHUB_NS,
  GITHUB_TOKEN_USER,
  type GitIdentity,
  type GithubAccessDetail,
  type GithubAccount,
  type GithubConnectRequest,
  type GithubConnectResponse,
  type GithubCredentialSource,
  type GithubDevicePoll,
  type GithubDeviceStart,
  type GithubErrorCode,
  type GithubInstallation,
  type GithubProxyMode,
  type GithubProxyRegister,
  type GithubProxyRequest,
  type GithubProxyResponse,
  type GithubProxySession,
  type GithubRepo,
  type GithubRepoStatus,
  type GithubReposResponse,
  type GithubStatus,
  type GithubThreadOptions,
  type GithubThreadStatus,
  type GithubTokenError,
  type GithubTokenPermissions,
  type GithubTokenRequest,
  type GithubTokenResult,
  cleanGitIdentity,
  parseRepoPath,
} from "@cloud-ts/protocol/ext/github";
import { visibleTo } from "../control.ts";
import { sealed, type Sealed } from "../seal.ts";
import { perControl } from "./per-control.ts";
import { type GitCredentialProvider, gitCredentialProviders } from "./repos.ts";
import { snapshotHooks } from "./snapshot-hooks.ts";
import type { Feature, FeatureCtx, LiveClient, Routes } from "./types.ts";

// GitHub for cloud-ts: App connect per team, repo listing, short-lived repo-scoped App
// credentials, and the repo-scoped Mac reverse proxy (zero user tokens off-Mac).
//
// Credential precedence for a repository (App FIRST):
//   1. GitHub App installation token minted for that one repo (scoped permissions, no workflows:write)
//      or the host's `tokenSource`.
//   2. Only when the App does NOT cover the repo (`not_configured`, `not_connected`,
//      `owner_not_installed`, `repo_not_granted`) — NEVER bypassing an explicit team policy denial —
//      fall back to the person's repo-scoped Mac reverse proxy (preferred, zero tokens off-Mac)
//      or an ephemeral in-memory session login.
//
// Security invariants:
//   - Raw personal GitHub tokens are NEVER persisted in SQLite / Durable Object storage.
//   - `GIT_TOKEN` is NEVER injected into agent session environments (`beforeSessionStart`).
//   - Standalone OAuth callback FAILS CLOSED unless both `CLOUD_TS_GITHUB_APP_CLIENT_ID` and
//     `CLOUD_TS_GITHUB_APP_CLIENT_SECRET` are set and GitHub confirms installation ownership.
//   - In Mac reverse proxy mode, the control plane relays `proxy.request` / `proxy.response`
//     between the machine and the owning Mac client socket and NEVER sees a user token.

export type GithubFeatureOpts = {
  /** Every GitHub HTTP call goes through this. Tests pass a fake GitHub. */
  fetch?: (input: string, init?: RequestInit) => Promise<Response>;
  now?: () => number;
  /**
   * Where a repo's token comes from, instead of this control plane's own GitHub App: a host that already has the
   * team's GitHub connection mints it. Tried FIRST before any personal login fallback.
   */
  tokenSource?: GithubTokenSource;
  /** How long a Mac proxy request waits for a reconnecting client socket before answering 503 (default 2000ms). */
  proxyConnectWaitMs?: number;
  /** How long a Mac proxy request waits for the Mac client's response (default 60000ms). */
  proxyTimeoutMs?: number;
};

export type GithubTokenAsk = {
  teamId: string | null | undefined;
  repo: string;
  sessionId?: string;
  machineId?: string | null;
  permissions?: GithubTokenPermissions;
};

export type GithubTokenSource = (
  ask: GithubTokenAsk,
) => Promise<{ token: string; expiresAt: number | null } | { code: GithubErrorCode; detail?: GithubAccessDetail; message?: string }>;

export type GithubCredential = GithubTokenResult;

export class GithubError extends Error {
  constructor(
    readonly code: GithubErrorCode,
    message: string,
    readonly detail?: GithubAccessDetail,
  ) {
    super(message);
  }
}

export interface GithubFeature extends Feature {
  /**
   * A credential for one repo ("owner/name"), for other control-plane features (e.g. the
   * repos feature's clone). Throws a GithubError when nothing serves the repo.
   */
  credentialFor(a: GithubTokenAsk): Promise<GithubCredential>;
  /** Carry an ephemeral in-memory GitHub token for one session (legacy compatibility; never persisted to SQLite). */
  setLogin(sessionId: string, token: string | undefined, accounts?: GithubAccount[]): Promise<{ user: string | null; rejected: boolean }>;
  forgetLogin(sessionId: string, machineId?: string | null): void;
}

type Config = {
  appId: string;
  privateKey: string;
  slug: string | null;
  clientId: string | null;
  clientSecret: string | null;
  api: string;
  web: string;
};

type InstallationRow = {
  installation_id: number;
  team_id: string;
  user_id: string | null;
  account_login: string;
  account_type: string;
  repository_selection: string;
  suspended: number;
  created_at: number;
};

type Login = {
  token: string | null;
  user: string | null;
  reach: Map<string, { access: "push" | "pull" | "none"; at: number }>;
  profile?: GitIdentity;
};

type ProxySession = {
  threadId: string | null;
  user: string;
  host: string;
  repo: string | null;
};

type PendingProxy = {
  machineId: string;
  client: LiveClient;
  reply: (res: GithubProxyResponse) => void;
  timer: ReturnType<typeof setTimeout>;
};

type Device = {
  deviceCode: string;
  interval: number;
  expiresAt: number;
  nextAt: number;
  teamId: string;
  threadId: string | null;
  state: GithubDevicePoll["state"];
  user?: string | null;
};

type Minted = { token: string; expiresAt: number };

const STATE_TTL_MS = 60 * 60_000;
const REUSE_MIN_LEFT_MS = 15 * 60_000;
const REACH_TTL_MS = 5 * 60_000;
const JSON_HEADERS = { "content-type": "application/json" };

const MAC_OFFLINE_MSG = "Your Mac is offline; open cmux on your Mac or install the cmux GitHub App for unattended Cloud access";

/** Least-privilege read-only permissions for listing installation repositories. */
const DEFAULT_READ_PERMISSIONS: GithubTokenPermissions = {
  metadata: "read",
  contents: "read",
};

/** Default repo-scoped permissions for agent work (NEVER includes workflows:write by default). */
const DEFAULT_REPO_PERMISSIONS: GithubTokenPermissions = {
  metadata: "read",
  contents: "write",
  pull_requests: "write",
  issues: "write",
};

const json = (v: unknown, status = 200) => Response.json(v, { status });
const b64url = (b: Uint8Array | string) =>
  Buffer.from(typeof b === "string" ? new TextEncoder().encode(b) : b)
    .toString("base64")
    .replace(/=+$/, "")
    .replace(/\+/g, "-")
    .replace(/\//g, "_");

function derLen(n: number): number[] {
  if (n < 0x80) return [n];
  const out: number[] = [];
  for (let v = n; v > 0; v >>= 8) out.unshift(v & 0xff);
  return [0x80 | out.length, ...out];
}

/** DER of a PKCS#8 private key from a PEM. GitHub hands out PKCS#1 ("RSA PRIVATE KEY"); WebCrypto wants PKCS#8. */
export function pkcs8FromPem(pemIn: string): Uint8Array {
  let pem = pemIn.trim().replace(/\\n/g, "\n");
  if (!pem.includes("-----BEGIN")) pem = Buffer.from(pem, "base64").toString("utf8");
  const m = /-----BEGIN ([A-Z ]+)-----([\s\S]+?)-----END \1-----/.exec(pem);
  if (!m) throw new Error("the GitHub App private key is not a PEM");
  const der = new Uint8Array(Buffer.from(m[2]!.replace(/\s+/g, ""), "base64"));
  if (m[1] === "PRIVATE KEY") return der;
  if (m[1] !== "RSA PRIVATE KEY") throw new Error(`unsupported private key type ${m[1]}`);
  const alg = [0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05, 0x00];
  const body = [0x02, 0x01, 0x00, ...alg, 0x04, ...derLen(der.length), ...der];
  return new Uint8Array([0x30, ...derLen(body.length), ...body]);
}

function cleanProxyMode(x: unknown): GithubProxyMode | undefined {
  if (!x || typeof x !== "object") return undefined;
  const p = x as Partial<GithubProxyMode>;
  if (p.proxy !== true) return undefined;
  const host = typeof p.host === "string" ? p.host.trim().toLowerCase() : "github.com";
  if (host !== "github.com") return undefined;
  const user = typeof p.user === "string" ? p.user.trim() : "";
  if (user && !/^[\w.-]+$/.test(user)) return undefined;
  return { proxy: true, user, host: "github.com" };
}

export function isTransparentEgress(env: Record<string, string | undefined> | undefined): boolean {
  const v = env?.[GITHUB_ENV.transparentEgress]?.trim().toLowerCase();
  return v === "1" || v === "true" || v === "on";
}

function canFallbackToPersonalLogin(app: { code: GithubErrorCode; detail?: GithubAccessDetail }): boolean {
  if (app.code === "not_configured" || app.code === "not_connected") return true;
  if (app.code === "no_access" && (app.detail === "owner_not_installed" || app.detail === "repo_not_granted")) return true;
  return false;
}

export function githubFeature(o: GithubFeatureOpts = {}): GithubFeature {
  const doFetch = o.fetch ?? ((input: string, init?: RequestInit) => fetch(input, init));
  const now = o.now ?? Date.now;
  const proxyConnectWaitMs = o.proxyConnectWaitMs ?? 2_000;
  const proxyTimeoutMs = o.proxyTimeoutMs ?? 60_000;
  let ctx!: FeatureCtx;
  let cfg: Config | null = null;
  let signingKey: Promise<CryptoKey> | null = null;
  let jwt: { value: string; exp: number } | null = null;
  let slug: string | null = null;
  const minted = new Map<string, Minted>(); // `${installationId}|${repoName or "*"}|${permsKey}`
  // Personal logins & Mac proxy sessions are STRICTLY ephemeral in memory — NEVER written to SQLite!
  const logins = new Map<string, Login>();
  const proxySessions = new Map<string, ProxySession>(); // sessionId -> Mac proxy metadata (NO token)
  const proxyClients = new Map<string, Set<LiveClient>>(); // threadId -> connected Mac client sockets
  const pendingProxy = new Map<string, PendingProxy>(); // proxyReqId -> waiter
  const loginNotes = new Map<string, { state: "none" | "not_carried"; rejected?: boolean }>();
  const identities = new Map<string, GitIdentity>();
  const devices = new Map<string, Device>();
  let deviceStore: Sealed<Device> | null = null;

  const syncedMachines = {
    add: (id: string) => ctx.sql.run("INSERT OR IGNORE INTO github_synced_machines (machine_id) VALUES (?)", id),
    delete: (id: string) => ctx.sql.run("DELETE FROM github_synced_machines WHERE machine_id = ?", id),
    has: (id: string) => !!ctx.sql.get("SELECT 1 AS x FROM github_synced_machines WHERE machine_id = ?", id),
  };

  // ---------- GitHub HTTP ----------

  async function appJwt(): Promise<string> {
    if (!cfg) throw new GithubError("not_configured", "GitHub is not set up on this Cloud");
    const sec = Math.floor(now() / 1000);
    if (jwt && jwt.exp - sec > 120) return jwt.value;
    signingKey ??= crypto.subtle.importKey(
      "pkcs8",
      pkcs8FromPem(cfg.privateKey) as BufferSource,
      { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" },
      false,
      ["sign"],
    );
    const exp = sec + 540;
    const head = `${b64url(JSON.stringify({ alg: "RS256", typ: "JWT" }))}.${b64url(JSON.stringify({ iat: sec - 60, exp, iss: cfg.appId }))}`;
    const sig = await crypto.subtle.sign("RSASSA-PKCS1-v1_5", await signingKey, new TextEncoder().encode(head));
    jwt = { value: `${head}.${b64url(new Uint8Array(sig))}`, exp };
    return jwt.value;
  }

  async function gh<T = Record<string, unknown>>(method: string, path: string, bearer: string, body?: unknown): Promise<{ status: number; body: T }> {
    const base = cfg?.api ?? (ctx?.env.CLOUD_TS_GITHUB_API_URL ?? "https://api.github.com").replace(/\/+$/, "");
    let r: Response;
    try {
      r = await doFetch(`${base}${path}`, {
        method,
        headers: {
          accept: "application/vnd.github+json",
          "x-github-api-version": "2022-11-28",
          "user-agent": "cloud-ts",
          authorization: `Bearer ${bearer}`,
          ...(body === undefined ? {} : JSON_HEADERS),
        },
        body: body === undefined ? undefined : JSON.stringify(body),
      });
    } catch (e) {
      throw new GithubError("github_error", `GitHub could not be reached: ${(e as Error).message}`);
    }
    return { status: r.status, body: (await r.json().catch(() => ({}))) as T };
  }

  async function appSlug(): Promise<string> {
    if (slug) return slug;
    const r = await gh<{ slug?: string }>("GET", "/app", await appJwt());
    if (r.status !== 200 || !r.body.slug) throw new GithubError("github_error", `GitHub did not name the App (${r.status})`);
    return (slug = r.body.slug);
  }

  // ---------- installations ----------

  const rowsFor = (teamId: string | null | undefined) =>
    teamId ? ctx.sql.all<InstallationRow>("SELECT * FROM github_installations WHERE team_id = ? ORDER BY created_at", teamId) : [];

  const toInstallation = (r: InstallationRow): GithubInstallation => ({
    id: r.installation_id,
    account: r.account_login,
    accountType: r.account_type === "Organization" ? "Organization" : "User",
    repositorySelection: r.repository_selection === "all" ? "all" : "selected",
    suspended: !!r.suspended,
    connectedBy: r.user_id,
    connectedAt: r.created_at,
  });

  function dropInstallation(teamId: string, id: number) {
    ctx.sql.run("DELETE FROM github_installations WHERE team_id = ? AND installation_id = ?", teamId, id);
    for (const k of minted.keys()) if (k.startsWith(`${id}|`)) minted.delete(k);
  }

  type GhInstallation = {
    id: number;
    account?: { login?: string; type?: string };
    repository_selection?: string;
    suspended_at?: string | null;
  };

  function saveInstallation(teamId: string, userId: string | null, i: GhInstallation) {
    ctx.sql.run(
      `INSERT INTO github_installations (installation_id, team_id, user_id, account_login, account_type, repository_selection, suspended, created_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?)
       ON CONFLICT (team_id, installation_id) DO UPDATE SET account_login = excluded.account_login, account_type = excluded.account_type,
         repository_selection = excluded.repository_selection, suspended = excluded.suspended`,
      i.id,
      teamId,
      userId,
      i.account?.login ?? "",
      i.account?.type ?? "User",
      i.repository_selection ?? "selected",
      i.suspended_at ? 1 : 0,
      now(),
    );
  }

  async function refresh(teamId: string) {
    const bearer = await appJwt();
    for (const row of rowsFor(teamId)) {
      const r = await gh<GhInstallation>("GET", `/app/installations/${row.installation_id}`, bearer);
      if (r.status === 404) dropInstallation(teamId, row.installation_id);
      else if (r.status === 200) saveInstallation(teamId, row.user_id, r.body);
    }
  }

  /**
   * Mints a short-lived installation token with explicit least-privilege permissions
   * (NEVER requesting `workflows:write` by default).
   */
  async function mint(row: InstallationRow, repoName: string | null, permissions?: GithubTokenPermissions): Promise<Minted | null> {
    const effectivePerms: GithubTokenPermissions = permissions ?? (repoName ? DEFAULT_REPO_PERMISSIONS : DEFAULT_READ_PERMISSIONS);
    const permKey = Object.entries(effectivePerms)
      .sort(([a], [b]) => a.localeCompare(b))
      .map(([k, v]) => `${k}:${v}`)
      .join(",");
    const key = `${row.installation_id}|${repoName ?? "*"}|${permKey}`;
    const have = minted.get(key);
    if (have && have.expiresAt - now() > REUSE_MIN_LEFT_MS) return have;
    const payload: Record<string, unknown> = { permissions: effectivePerms };
    if (repoName) payload.repositories = [repoName];
    const r = await gh<{ token?: string; expires_at?: string; message?: string }>(
      "POST",
      `/app/installations/${row.installation_id}/access_tokens`,
      await appJwt(),
      payload,
    );
    if (r.status === 404) {
      dropInstallation(row.team_id, row.installation_id);
      return null;
    }
    if (r.status === 422) return null;
    if (r.status === 403 && row.suspended) return null;
    if (r.status !== 201 || !r.body.token) {
      throw new GithubError("github_error", `GitHub refused a token (${r.status}${r.body.message ? `: ${r.body.message}` : ""})`);
    }
    const m = { token: r.body.token, expiresAt: r.body.expires_at ? Date.parse(r.body.expires_at) : now() + 60 * 60_000 };
    minted.set(key, m);
    return m;
  }

  type AppMiss = { code: GithubErrorCode; detail?: GithubAccessDetail; installationId?: number; message?: string };

  async function appToken(teamId: string | null | undefined, repo: string, permissions?: GithubTokenPermissions): Promise<Minted | AppMiss> {
    if (!cfg) return { code: "not_configured" };
    const rows = rowsFor(teamId).filter((r) => !r.suspended);
    if (!rows.length) return { code: "not_connected" };
    const [owner, name] = repo.split("/") as [string, string];
    let installed: number | undefined;
    for (const row of rows.filter((r) => r.account_login.toLowerCase() === owner.toLowerCase())) {
      const m = await mint(row, name, permissions);
      if (m) return m;
      if (rowsFor(teamId).some((r) => r.installation_id === row.installation_id)) installed ??= row.installation_id;
    }
    return installed ? { code: "no_access", detail: "repo_not_granted", installationId: installed } : { code: "no_access", detail: "owner_not_installed" };
  }

  async function sourced(a: GithubTokenAsk): Promise<Minted | AppMiss> {
    const key = `src|${a.machineId ?? ""}|${a.teamId ?? ""}|${a.repo.toLowerCase()}`;
    const have = minted.get(key);
    if (have && have.expiresAt - now() > 5 * 60_000) return have;
    const r = await o.tokenSource!(a);
    if (!("token" in r)) return r;
    const m = { token: r.token, expiresAt: r.expiresAt ?? now() + 30 * 60_000 };
    minted.set(key, m);
    return m;
  }

  async function tryApp(a: GithubTokenAsk): Promise<Minted | AppMiss> {
    return o.tokenSource ? await sourced(a) : await appToken(a.teamId, a.repo, a.permissions);
  }

  // ---------- the person's own login / Mac proxy ----------

  async function loginReach(l: Login, repo: string): Promise<"push" | "pull" | "none"> {
    if (!l.token) return "none";
    const have = l.reach.get(repo.toLowerCase());
    if (have && now() - have.at < REACH_TTL_MS) return have.access;
    const r = await gh<{ permissions?: { push?: boolean; pull?: boolean } }>("GET", `/repos/${repo}`, l.token);
    const access = r.status !== 200 ? "none" : r.body.permissions?.push ? "push" : "pull";
    l.reach.set(repo.toLowerCase(), { access, at: now() });
    return access;
  }

  const loginCredential = (l: Login, repo: string | null): GithubCredential => ({ token: l.token!, expiresAt: null, source: "login", user: l.user, repo });

  /**
   * Resolves a token credential for one repo:
   *   1. GitHub App (or host `tokenSource`) FIRST whenever configured/connected.
   *   2. Only fall back to ephemeral personal login when App does NOT cover the repo
   *      (`not_configured`, `not_connected`, `owner_not_installed`, `repo_not_granted`),
   *      NEVER bypassing an explicit team policy denial.
   */
  async function credentialFor(a: GithubTokenAsk): Promise<GithubCredential> {
    const repo = parseRepoPath(a.repo);
    if (!repo) throw new GithubError("no_repo", `not a GitHub repo: ${a.repo}`);

    const app = await tryApp({ ...a, repo });
    if ("token" in app) {
      return { token: app.token, expiresAt: app.expiresAt, source: "app", user: null, repo };
    }

    const login = a.sessionId ? logins.get(a.sessionId) : undefined;
    if (canFallbackToPersonalLogin(app) && login) {
      const reach = await loginReach(login, repo);
      if (reach === "push" || reach === "pull") return loginCredential(login, repo);
    }

    const why: Record<string, string> = {
      not_configured: "GitHub is not set up on this Cloud",
      not_connected: "GitHub is not connected for this team",
      no_access:
        app.detail === "policy_denied"
          ? `team policy denies GitHub access to ${repo}`
          : app.detail === "repo_not_granted"
            ? `the GitHub App is not installed on ${repo} (it is on ${repo.split("/")[0]}, without this repo)`
            : `the GitHub App is not installed on ${repo}`,
    };
    throw new GithubError(
      app.code,
      `${app.message ?? why[app.code] ?? app.code}${login?.token && canFallbackToPersonalLogin(app) ? `, and the GitHub login ${login.user ?? ""} has no access to it` : ""}`,
      app.detail,
    );
  }

  /** Well-formed github.com accounts only (legacy compatibility; multi-host GHE tokens are never accepted). */
  function cleanAccounts(list: unknown): GithubAccount[] {
    if (!Array.isArray(list)) return [];
    const out: GithubAccount[] = [];
    for (const a of list as Partial<GithubAccount>[]) {
      if (!a || typeof a.host !== "string" || typeof a.token !== "string" || !a.token || /\s/.test(a.token)) continue;
      if (a.host.toLowerCase() !== "github.com") continue;
      if (typeof a.user === "string" && a.user && !/^[\w.-]+$/.test(a.user)) continue;
      out.push({ host: "github.com", user: typeof a.user === "string" ? a.user : "", token: a.token, active: !!a.active });
    }
    return out.slice(0, 1);
  }

  async function setLogin(sessionId: string, tokenIn: string | undefined, accountsIn?: GithubAccount[]) {
    const accounts = cleanAccounts(accountsIn ?? []);
    const token = tokenIn || (accounts.find((a) => a.active) ?? accounts[0])?.token || null;
    if (!token) throw new GithubError("github_error", "no token");
    const r = await gh<{ login?: string; id?: number; name?: string | null; email?: string | null }>("GET", "/user", token).catch(() => null);
    if (r && r.status === 401) {
      logins.delete(sessionId);
      loginNotes.set(sessionId, { state: "not_carried", rejected: true });
      return { user: null, rejected: true };
    }
    const user = (r?.status === 200 && r.body.login) || null;
    let profile: GitIdentity | undefined;
    if (user) {
      profile = cleanGitIdentity({
        name: r!.body.name || user,
        email: r!.body.email || (typeof r!.body.id === "number" ? `${r!.body.id}+${user}@users.noreply.github.com` : `${user}@users.noreply.github.com`),
      });
    }
    proxySessions.delete(sessionId);
    logins.set(sessionId, { token, user, reach: new Map(), ...(profile ? { profile } : {}) });
    loginNotes.delete(sessionId);
    return { user, rejected: false };
  }

  function setProxySession(sessionId: string, threadId: string | null, proxy: GithubProxyMode, repo: string | null) {
    logins.delete(sessionId);
    loginNotes.delete(sessionId);
    proxySessions.set(sessionId, { threadId, user: proxy.user, host: proxy.host, repo });
  }

  async function syncProxySession(sessionId: string, machineId: string | null | undefined, repoOverride?: string | null, awaitAck = false) {
    if (!machineId) return;
    const ps = proxySessions.get(sessionId);
    const repo = parseRepoPath(repoOverride) ?? ps?.repo ?? null;
    const body: GithubProxySession = ps
      ? { sessionId, repo, user: ps.user, host: ps.host, enabled: true }
      : { sessionId, repo: null, user: "", host: "github.com", enabled: false };
    if (ps) {
      ps.repo = repo;
      syncedMachines.add(machineId);
    }
    if (awaitAck) {
      await ctx.requestMachine(machineId, GITHUB_NS, "proxy.session", body, 10_000).catch(() => {});
    } else {
      ctx.sendToMachine(machineId, { op: "ext", ns: GITHUB_NS, type: "proxy.session", body });
    }
  }

  /** The identity a session's commits are by: what the client named, each missing field from the carried login. */
  function identityOf(sessionId: string): GitIdentity | undefined {
    const own = identities.get(sessionId);
    const profile = logins.get(sessionId)?.profile;
    return cleanGitIdentity({ name: own?.name ?? profile?.name, email: own?.email ?? profile?.email });
  }

  /** The session's git identity to its machine (written where the machine has none of its own). */
  function pushIdentity(sessionId: string, machineId: string | null | undefined) {
    const identity = identityOf(sessionId);
    if (machineId && identity) ctx.sendToMachine(machineId, { op: "ext", ns: GITHUB_NS, type: "identity", body: identity });
  }

  function forgetLogin(sessionId: string, machineId?: string | null) {
    const hadProxy = proxySessions.delete(sessionId);
    logins.delete(sessionId);
    loginNotes.set(sessionId, { state: "not_carried" });
    if (machineId) {
      if (hadProxy) {
        ctx.sendToMachine(machineId, {
          op: "ext",
          ns: GITHUB_NS,
          type: "proxy.session",
          body: { sessionId, repo: null, user: "", host: "github.com", enabled: false } satisfies GithubProxySession,
        });
      }
      ctx.sendToMachine(machineId, { op: "ext", ns: GITHUB_NS, type: "forget", body: { sessionId } });
    }
  }

  const repoOf = (t: ThreadInfo) => (t.repo ? parseRepoPath(`${t.repo.owner}/${t.repo.name}`) : null);

  async function threadStatus(t: ThreadInfo): Promise<GithubThreadStatus> {
    const login = logins.get(t.sessionId);
    const proxy = proxySessions.get(t.sessionId);
    const note = loginNotes.get(t.sessionId);
    const repo = repoOf(t);
    let source: GithubCredentialSource | null = null;
    let needs: GithubErrorCode | null = null;
    let usingProxy = false;
    if (repo) {
      const app = await tryApp({ teamId: t.teamId, repo, sessionId: t.sessionId, machineId: t.machineId }).catch(
        (e): AppMiss => ({ code: e instanceof GithubError ? e.code : "github_error", detail: e instanceof GithubError ? e.detail : undefined }),
      );
      if ("token" in app) {
        source = "app";
      } else if (canFallbackToPersonalLogin(app)) {
        if (proxy) {
          source = "login";
          usingProxy = true;
        } else if (login) {
          const reach = await loginReach(login, repo).catch(() => "none" as const);
          if (reach !== "none") source = "login";
          else needs = app.code;
        } else {
          needs = app.code;
        }
      } else {
        needs = app.code;
      }
    }
    return {
      githubLogin: proxy || login ? "carried" : (note?.state ?? "none"),
      githubUser: proxy ? proxy.user || null : (login?.user ?? null),
      ...(usingProxy || (proxy && !repo) ? { proxy: true } : {}),
      ...(note?.rejected ? { loginRejected: true } : {}),
      repo,
      source,
      needs,
      ...(identityOf(t.sessionId) ? { identity: identityOf(t.sessionId) } : {}),
    };
  }

  // ---------- the machine asks for a token ----------

  async function answerMachine(machineId: string, req: GithubTokenRequest): Promise<GithubTokenResult> {
    const machine = ctx.control.getMachine(machineId);
    if (!machine) throw new GithubError("no_access", "unknown machine");
    const thread = req.sessionId ? ctx.control.listThreads().find((t) => t.sessionId === req.sessionId && t.machineId === machineId) : undefined;
    const repo = parseRepoPath(req.repo) ?? (thread ? repoOf(thread) : null);
    const login = thread ? logins.get(thread.sessionId) : undefined;
    if (!repo) {
      if (login?.token) return loginCredential(login, null);
      throw new GithubError("no_repo", "no GitHub repo to get a token for (run this inside a clone, or name the repo)");
    }
    return credentialFor({ teamId: thread?.teamId ?? machine.teamId, repo, sessionId: thread?.sessionId, machineId });
  }

  // ---------- Mac reverse proxy relay (control plane NEVER sees user tokens) ----------

  async function relayProxyRequest(machineId: string, req: GithubProxyRequest): Promise<GithubProxyResponse> {
    const machine = ctx.control.getMachine(machineId);
    if (!machine) return { id: req.id, status: 403, headers: {}, error: "unknown machine" };
    const thread = req.sessionId ? ctx.control.listThreads().find((t) => t.sessionId === req.sessionId && t.machineId === machineId) : undefined;
    if (!thread) return { id: req.id, status: 403, headers: {}, error: "session does not belong to this machine" };
    const ps = proxySessions.get(thread.sessionId);
    if (!ps) return { id: req.id, status: 403, headers: {}, error: "Mac GitHub proxy is not enabled for this session" };
    const allowedRepo = repoOf(thread) ?? ps.repo;
    const reqRepo = parseRepoPath(req.repo);
    if (!reqRepo || !allowedRepo || reqRepo.toLowerCase() !== allowedRepo.toLowerCase()) {
      return { id: req.id, status: 403, headers: {}, error: `repository ${req.repo} is not allowed for this session` };
    }
    // Check App / team policy: never let Mac proxy bypass an explicit team policy denial.
    const appCheck = await tryApp({ teamId: thread.teamId, repo: reqRepo, sessionId: thread.sessionId, machineId }).catch(
      (): AppMiss => ({ code: "github_error" }),
    );
    if (!("token" in appCheck) && !canFallbackToPersonalLogin(appCheck)) {
      return { id: req.id, status: 403, headers: {}, error: appCheck.message ?? "team policy denies GitHub access to this repository" };
    }
    // Wait briefly if the Mac bridge just created the thread and is completing its live-socket registration.
    const deadline = Date.now() + proxyConnectWaitMs;
    let client = [...(proxyClients.get(thread.id) ?? [])].at(-1);
    while (!client && Date.now() < deadline) {
      await new Promise((r) => setTimeout(r, 25));
      client = [...(proxyClients.get(thread.id) ?? [])].at(-1);
    }
    if (!client) {
      return { id: req.id, status: 503, headers: {}, error: MAC_OFFLINE_MSG };
    }
    const relayId = newId("ghp");
    return new Promise<GithubProxyResponse>((resolve) => {
      const timer = setTimeout(() => {
        pendingProxy.delete(relayId);
        resolve({ id: req.id, status: 504, headers: {}, error: "Your Mac did not answer the GitHub proxy request in time" });
      }, proxyTimeoutMs);
      pendingProxy.set(relayId, {
        machineId,
        client,
        timer,
        reply: (res) => resolve({ ...res, id: req.id }),
      });
      client!.send({
        op: "ext",
        ns: GITHUB_NS,
        type: "proxy.request",
        id: relayId,
        body: { ...req, id: relayId } satisfies GithubProxyRequest,
      });
    });
  }

  // ---------- clones at thread start ----------

  function repoOfUrl(url: string): string | null {
    const web = cfg?.web ?? "https://github.com";
    try {
      const u = new URL(url);
      const w = new URL(web);
      if (u.protocol !== w.protocol || u.host !== w.host) return null;
      return parseRepoPath(u.pathname);
    } catch {
      return null;
    }
  }

  /** What a start request carries for its session: Mac proxy metadata (preferred), legacy login, and git identity. */
  async function carry(sessionId: string, machineId: string, req: unknown, threadId: string | null = null, repo: string | null = null) {
    const g = (req as (CreateThreadRequest & GithubThreadOptions) | null | undefined)?.github;
    if (!g || typeof g !== "object") return;
    const identity = cleanGitIdentity(g.identity);
    if (identity) identities.set(sessionId, identity);
    const proxy = cleanProxyMode(g.proxy);
    if (proxy) {
      delete g.proxy;
      delete g.token;
      delete g.accounts;
      setProxySession(sessionId, threadId, proxy, repo);
      return;
    }
    if ((typeof g.token === "string" && g.token) || (Array.isArray(g.accounts) && g.accounts.length)) {
      const token = typeof g.token === "string" && g.token ? g.token : undefined;
      const accounts = cleanAccounts(g.accounts);
      delete g.token;
      delete g.accounts;
      await setLogin(sessionId, token, accounts);
    } else if ((g.login === "none" || g.login === "not_carried") && !logins.has(sessionId) && !proxySessions.has(sessionId)) {
      loginNotes.set(sessionId, { state: g.login });
    }
  }

  const provider: GitCredentialProvider = async (a, c) => {
    if (c !== ctx) return null;
    const repo = repoOfUrl(a.url);
    if (!repo) return null;
    try {
      const thread = a.sessionId ? ctx.control.listThreads().find((t) => t.sessionId === a.sessionId) : undefined;
      const machineId = a.machineId ?? thread?.machineId;
      if (a.req && a.sessionId && machineId) await carry(a.sessionId, machineId, a.req, thread?.id ?? null, repo);
      // App FIRST: try App / tokenSource before Mac proxy or personal login.
      const app = await tryApp({ teamId: a.teamId, repo, sessionId: a.sessionId, machineId });
      if ("token" in app) {
        // Under transparent network-boundary egress, git clone flows straight through the TLS
        // boundary with zero raw GitHub tokens sent into the VM's repo.ensure RPC.
        if (isTransparentEgress(ctx.env)) return null;
        return { token: app.token, username: GITHUB_TOKEN_USER };
      }
      if (!canFallbackToPersonalLogin(app)) return null;
      // Mac reverse proxy mode: enable the machine's loopback proxy before `git clone` and return no static token!
      if (a.sessionId && machineId && proxySessions.has(a.sessionId)) {
        await syncProxySession(a.sessionId, machineId, repo, true);
        return null;
      }
      // Ephemeral legacy login fallback (in-memory only).
      const login = a.sessionId ? logins.get(a.sessionId) : undefined;
      if (login && (await loginReach(login, repo)) !== "none") {
        return { token: login.token!, username: GITHUB_TOKEN_USER };
      }
      return null;
    } catch {
      return null;
    }
  };

  // ---------- connect (FAIL CLOSED without OAuth verification) ----------

  async function personSeesInstallation(code: string, installationId: number): Promise<boolean> {
    let r: Response;
    try {
      r = await doFetch(`${cfg!.web}/login/oauth/access_token`, {
        method: "POST",
        headers: { ...JSON_HEADERS, accept: "application/json", "user-agent": "cloud-ts" },
        body: JSON.stringify({ client_id: cfg!.clientId, client_secret: cfg!.clientSecret, code }),
      });
    } catch {
      return false;
    }
    const tok = ((await r.json().catch(() => ({}))) as { access_token?: string }).access_token;
    if (!tok) return false;
    for (let page = 1; page <= 10; page++) {
      const l = await gh<{ installations?: { id: number }[] }>("GET", `/user/installations?per_page=100&page=${page}`, tok);
      const list = l.body.installations ?? [];
      if (list.some((i) => i.id === installationId)) return true;
      if (l.status !== 200 || list.length < 100) return false;
    }
    return false;
  }

  async function callback(url: URL, wantsJson: boolean): Promise<Response> {
    const q = url.searchParams;
    const fail = (status: number, error: string) =>
      wantsJson ? json({ error }, status) : new Response(`GitHub connect failed: ${error}`, { status, headers: { "content-type": "text/plain; charset=utf-8" } });
    if (!cfg) return fail(503, "GitHub is not set up on this Cloud");
    const state = q.get("state") ?? "";
    const row = ctx.sql.get<{ team_id: string; user_id: string | null; return_to: string | null; created_at: number }>(
      "SELECT team_id, user_id, return_to, created_at FROM github_connect_states WHERE state = ?",
      state,
    );
    if (!row || now() - row.created_at > STATE_TTL_MS) return fail(400, "this connect link is unknown or has expired; start again");
    const done = (result: string, extra: Record<string, unknown> = {}) => {
      if (wantsJson) return json({ ok: true, result, ...extra });
      const to = new URL(row.return_to ?? "/app/integrations", url.origin);
      to.searchParams.set("github", result);
      return Response.redirect(to.toString(), 302);
    };
    if (q.get("setup_action") === "request" || !q.get("installation_id")) {
      ctx.sql.run("INSERT OR REPLACE INTO github_pending_requests (team_id, user_id, created_at) VALUES (?, ?, ?)", row.team_id, row.user_id ?? "", now());
      return done("requested");
    }
    const installationId = Number(q.get("installation_id"));
    if (!Number.isSafeInteger(installationId) || installationId <= 0) return fail(400, "bad installation_id");
    // FAIL CLOSED: installation_id comes from browser query params and proves nothing without OAuth verification.
    if (!cfg.clientId || !cfg.clientSecret) {
      return fail(503, "GitHub App OAuth credentials (CLOUD_TS_GITHUB_APP_CLIENT_ID and CLOUD_TS_GITHUB_APP_CLIENT_SECRET) are required to verify installation ownership");
    }
    const code = q.get("code");
    if (!code || !(await personSeesInstallation(code, installationId))) {
      return fail(403, "GitHub did not confirm you can use that installation");
    }
    const r = await gh<GhInstallation>("GET", `/app/installations/${installationId}`, await appJwt());
    if (r.status !== 200) return fail(400, `GitHub does not know that installation of this App (${r.status})`);
    ctx.sql.run("DELETE FROM github_connect_states WHERE state = ?", state);
    saveInstallation(row.team_id, row.user_id, r.body);
    ctx.sql.run("DELETE FROM github_pending_requests WHERE team_id = ?", row.team_id);
    return done("connected", { installation: toInstallation(rowsFor(row.team_id).find((x) => x.installation_id === installationId)!) });
  }

  // ---------- what the picker needs ----------

  const configureUrl = (r: InstallationRow) =>
    r.account_type === "Organization" ? `${cfg!.web}/organizations/${r.account_login}/settings/installations/${r.installation_id}` : `${cfg!.web}/settings/installations/${r.installation_id}`;

  const PENDING_TTL_MS = 30 * 24 * 60 * 60_000;
  const pendingFor = (teamId: string) => !!ctx.sql.get("SELECT 1 AS x FROM github_pending_requests WHERE team_id = ? AND created_at > ?", teamId, now() - PENDING_TTL_MS);

  async function repoStatus(teamId: string, repo: string): Promise<GithubRepoStatus> {
    const out: GithubRepoStatus = { repo, state: "ready", source: null, installationId: null, url: null };
    if (!cfg) return { ...out, state: "not_configured" };
    let app: Minted | AppMiss;
    try {
      app = await appToken(teamId, repo);
    } catch {
      return { ...out, state: "github_error" };
    }
    const owner = repo.split("/")[0]!.toLowerCase();
    const row = rowsFor(teamId).find((r) => !r.suspended && r.account_login.toLowerCase() === owner);
    if ("token" in app) return { ...out, source: "app", installationId: row?.installation_id ?? null };
    if (app.code === "not_connected") return { ...out, state: pendingFor(teamId) ? "pending_approval" : "not_connected" };
    if (app.detail === "repo_not_granted" && row) return { ...out, state: "not_granted", installationId: row.installation_id, url: configureUrl(row) };
    if (app.code === "no_access") return { ...out, state: pendingFor(teamId) ? "pending_approval" : "not_installed" };
    return { ...out, state: app.code === "not_configured" ? "not_configured" : "github_error" };
  }

  // ---------- device sign-in ----------

  async function webPost<T>(path: string, body: Record<string, string>): Promise<T | null> {
    try {
      const r = await doFetch(`${cfg!.web}${path}`, { method: "POST", headers: { ...JSON_HEADERS, accept: "application/json", "user-agent": "cloud-ts" }, body: JSON.stringify(body) });
      return (await r.json().catch(() => null)) as T | null;
    } catch {
      return null;
    }
  }

  async function pollDevice(d: Device): Promise<GithubDevicePoll> {
    if (d.state !== "pending") return { state: d.state, ...(d.user !== undefined ? { user: d.user } : {}) };
    if (now() > d.expiresAt) return { state: (d.state = "expired") };
    if (now() < d.nextAt) return { state: "pending" };
    d.nextAt = now() + d.interval * 1000;
    const r = await webPost<{ access_token?: string; error?: string; interval?: number }>("/login/oauth/access_token", {
      client_id: cfg!.clientId!,
      device_code: d.deviceCode,
      grant_type: "urn:ietf:params:oauth:grant-type:device_code",
    });
    if (r?.access_token) {
      const t = d.threadId ? ctx.control.getThread(d.threadId) : undefined;
      if (t) {
        const res = await setLogin(t.sessionId, r.access_token);
        if (t.machineId && !res.rejected) {
          ctx.sendToMachine(t.machineId, { op: "ext", ns: GITHUB_NS, type: "forget", body: { sessionId: t.sessionId, keepAccounts: true } });
        }
        d.user = res.user;
        d.state = res.rejected ? "denied" : "done";
      } else {
        d.user = ((await gh<{ login?: string }>("GET", "/user", r.access_token).catch(() => null))?.body.login as string | undefined) ?? null;
        d.state = "done";
      }
      d.deviceCode = "";
      return { state: d.state, user: d.user };
    }
    if (r?.error === "slow_down") d.interval += 5;
    if (r?.error === "expired_token") d.state = "expired";
    if (r?.error === "access_denied") d.state = "denied";
    return { state: d.state };
  }

  // ---------- snapshots carry no token ----------

  async function sealForSnapshot(machineId: string, c: FeatureCtx): Promise<(() => void) | void> {
    if (c !== ctx) return;
    try {
      await ctx.requestMachine(machineId, GITHUB_NS, "seal", {}, 30_000);
      syncedMachines.delete(machineId);
    } catch (e) {
      if (syncedMachines.has(machineId)) throw new Error(`the machine holds GitHub session state and could not seal it before the snapshot: ${(e as Error).message}`);
      return;
    }
    return () => {
      for (const t of ctx.control.listThreads()) {
        if (t.machineId === machineId && proxySessions.has(t.sessionId)) {
          void syncProxySession(t.sessionId, machineId, repoOf(t), false);
        }
      }
    };
  }

  // ---------- routes ----------

  function threadFor(id: string, p: Principal | null) {
    const t = ctx.control.getThread(id);
    return t && visibleTo(p, t.teamId) ? t : null;
  }

  const fromGithubError = (e: unknown) =>
    e instanceof GithubError ? json({ error: e.message, code: e.code }, e.code === "not_configured" ? 503 : e.code === "github_error" ? 502 : 400) : json({ error: (e as Error).message }, 500);

  const routes: Routes = {
    "GET /v1/github/status": async (_req, rc) => {
      const teamId = rc.principal!.teamId;
      try {
        if (cfg && rc.url.searchParams.get("refresh")) await refresh(teamId);
      } catch (e) {
        return fromGithubError(e);
      }
      const installations = rowsFor(teamId).map(toInstallation);
      const status: GithubStatus = {
        configured: !!cfg || !!o.tokenSource,
        connected: !!o.tokenSource || (!!cfg && installations.some((i) => !i.suspended)),
        appSlug: slug,
        installations,
        pendingApproval: pendingFor(teamId),
      };
      return json(status);
    },
    "POST /v1/github/connect": async (req, rc) => {
      const b = (await req.json().catch(() => ({}))) as GithubConnectRequest;
      const returnTo = typeof b.returnTo === "string" && /^\/(?![/\\])/.test(b.returnTo) ? b.returnTo : null;
      try {
        const s = await appSlug();
        const state = `${newId("ghs")}${ctx.routeTag()}`;
        ctx.sql.run("DELETE FROM github_connect_states WHERE created_at < ?", now() - STATE_TTL_MS);
        ctx.sql.run(
          "INSERT INTO github_connect_states (state, team_id, user_id, return_to, created_at) VALUES (?, ?, ?, ?, ?)",
          state,
          rc.principal!.teamId,
          rc.principal!.userId,
          returnTo,
          now(),
        );
        const repo = typeof b.repo === "string" ? parseRepoPath(b.repo.replace(/^github:/, "")) : null;
        const owner = repo?.split("/")[0]?.toLowerCase();
        const there = owner ? rowsFor(rc.principal!.teamId).find((r) => !r.suspended && r.account_login.toLowerCase() === owner) : undefined;
        const res: GithubConnectResponse = there
          ? { url: configureUrl(there), state, kind: "configure" }
          : { url: `${cfg!.web}/apps/${s}/installations/new?state=${state}`, state, kind: "install" };
        return json(res);
      } catch (e) {
        return fromGithubError(e);
      }
    },
    "GET /v1/github/callback": {
      public: true,
      handler: async (req, rc) => {
        const wantsJson = (req.headers.get("accept") ?? "").includes("application/json");
        try {
          return await callback(rc.url, wantsJson);
        } catch (e) {
          return fromGithubError(e);
        }
      },
    },
    "DELETE /v1/github/installations/:id": (req, rc) => {
      dropInstallation(rc.principal!.teamId, Number(req.params.id));
      return json({ ok: true });
    },
    "GET /v1/github/repos": async (_req, rc) => {
      const q = (rc.url.searchParams.get("q") ?? "").toLowerCase();
      const only = Number(rc.url.searchParams.get("installation_id") ?? 0);
      const out: GithubRepo[] = [];
      let truncated = false;
      try {
        if (!cfg) throw new GithubError("not_configured", "GitHub is not set up on this Cloud");
        for (const row of rowsFor(rc.principal!.teamId)) {
          if (row.suspended || (only && only !== row.installation_id)) continue;
          const tok = await mint(row, null, DEFAULT_READ_PERMISSIONS);
          if (!tok) continue;
          type R = { name: string; full_name: string; private: boolean; default_branch?: string; owner: { login: string }; permissions?: { push?: boolean } };
          for (let page = 1; ; page++) {
            const r = await gh<{ total_count?: number; repositories?: R[] }>("GET", `/installation/repositories?per_page=100&page=${page}`, tok.token);
            if (r.status !== 200) throw new GithubError("github_error", `GitHub refused the repo list (${r.status})`);
            const list = r.body.repositories ?? [];
            for (const x of list) {
              if (q && !x.full_name.toLowerCase().includes(q)) continue;
              out.push({
                owner: x.owner.login,
                name: x.name,
                fullName: x.full_name,
                private: x.private,
                defaultBranch: x.default_branch ?? "main",
                installationId: row.installation_id,
                canPush: x.permissions?.push ?? true,
              });
            }
            if (list.length < 100) break;
            if (page >= 10) {
              truncated = true;
              break;
            }
          }
        }
      } catch (e) {
        return fromGithubError(e);
      }
      const res: GithubReposResponse = { repos: out, truncated };
      return json(res);
    },
    "GET /v1/github/repos/:owner/:name/status": async (req, rc) => {
      const repo = parseRepoPath(`${req.params.owner}/${req.params.name}`);
      if (!repo) return json({ error: "not a GitHub repo", code: "no_repo" }, 400);
      return json(await repoStatus(rc.principal!.teamId, repo));
    },
    "POST /v1/github/device": async (req, rc) => {
      const b = (await req.json().catch(() => ({}))) as { threadId?: string };
      const t = b.threadId ? threadFor(b.threadId, rc.principal) : null;
      if (b.threadId && !t) return json({ error: "not found" }, 404);
      if (!cfg?.clientId) return json({ error: "GitHub device sign-in is not set up on this Cloud (CLOUD_TS_GITHUB_APP_CLIENT_ID)", code: "not_configured" }, 503);
      const r = await webPost<{ device_code?: string; user_code?: string; verification_uri?: string; expires_in?: number; interval?: number; error?: string }>("/login/device/code", { client_id: cfg.clientId });
      if (!r?.device_code || !r.user_code) return json({ error: `GitHub refused a device code${r?.error ? `: ${r.error}` : ""}`, code: "github_error" }, 502);
      const pollId = newId("ghd");
      const interval = Math.max(5, r.interval ?? 5);
      for (const [k, d] of devices)
        if (d.expiresAt < now()) {
          devices.delete(k);
          deviceStore?.del(k);
        }
      const device: Device = { deviceCode: r.device_code, interval, expiresAt: now() + (r.expires_in ?? 900) * 1000, nextAt: 0, teamId: rc.principal!.teamId, threadId: t?.id ?? null, state: "pending" };
      devices.set(pollId, device);
      deviceStore?.put(pollId, device);
      const res: GithubDeviceStart = { userCode: r.user_code, verificationUri: r.verification_uri ?? `${cfg.web}/login/device`, expiresIn: r.expires_in ?? 900, interval, pollId };
      return json(res);
    },
    "GET /v1/github/device/:pollId": async (req, rc) => {
      const d = devices.get(req.params.pollId!);
      if (!d || d.teamId !== rc.principal!.teamId) return json({ error: "not found" }, 404);
      const was = `${d.state} ${d.interval}`;
      const res = await pollDevice(d);
      if (was !== `${d.state} ${d.interval}`) deviceStore?.put(req.params.pollId!, d);
      return json(res);
    },
    "GET /v1/github/threads/:id": async (req, rc) => {
      const t = threadFor(req.params.id!, rc.principal);
      return t ? json(await threadStatus(t)) : json({ error: "not found" }, 404);
    },
    "PUT /v1/github/threads/:id/login": async (req, rc) => {
      const t = threadFor(req.params.id!, rc.principal);
      if (!t) return json({ error: "not found" }, 404);
      const b = (await req.json().catch(() => ({}))) as { token?: string; accounts?: GithubAccount[]; proxy?: GithubProxyMode; identity?: GitIdentity };
      const identity = cleanGitIdentity(b.identity);
      if (identity) identities.set(t.sessionId, identity);
      const proxy = cleanProxyMode(b.proxy);
      if (proxy) {
        const repo = repoOf(t);
        setProxySession(t.sessionId, t.id, proxy, repo);
        // Only activate the VM loopback proxy if App does not already cover the repo.
        const appCovered = repo ? "token" in (await tryApp({ teamId: t.teamId, repo, sessionId: t.sessionId, machineId: t.machineId }).catch(() => ({ code: "github_error" as const }))) : false;
        if (t.machineId && !appCovered) {
          ctx.sendToMachine(t.machineId, { op: "ext", ns: GITHUB_NS, type: "forget", body: { sessionId: t.sessionId } });
          await syncProxySession(t.sessionId, t.machineId, repo, false);
        }
        pushIdentity(t.sessionId, t.machineId);
        return json(await threadStatus(t));
      }
      const token = typeof b.token === "string" && b.token ? b.token : undefined;
      const accounts = cleanAccounts(b.accounts);
      if (!token && !accounts.length) {
        if (!identity) return json({ error: "proxy, token, accounts or identity is required" }, 400);
        pushIdentity(t.sessionId, t.machineId);
        return json(await threadStatus(t));
      }
      const r = await setLogin(t.sessionId, token, accounts);
      if (t.machineId) ctx.sendToMachine(t.machineId, { op: "ext", ns: GITHUB_NS, type: "forget", body: { sessionId: t.sessionId, ...(r.rejected ? {} : { keepAccounts: true }) } });
      pushIdentity(t.sessionId, t.machineId);
      return json(await threadStatus(t));
    },
    "DELETE /v1/github/threads/:id/login": async (req, rc) => {
      const t = threadFor(req.params.id!, rc.principal);
      if (!t) return json({ error: "not found" }, 404);
      forgetLogin(t.sessionId, t.machineId);
      return json(await threadStatus(t));
    },
  };

  return {
    name: "github",
    stickyExt: { ns: GITHUB_NS, keep: ["proxy.register"] },
    init(c) {
      ctx = c;
      c.sql.exec("CREATE TABLE IF NOT EXISTS github_synced_machines (machine_id TEXT PRIMARY KEY) WITHOUT ROWID");
      c.sql.exec(`
        CREATE TABLE IF NOT EXISTS github_installations (
          installation_id INTEGER NOT NULL, team_id TEXT NOT NULL, user_id TEXT, account_login TEXT NOT NULL,
          account_type TEXT NOT NULL, repository_selection TEXT NOT NULL, suspended INTEGER NOT NULL DEFAULT 0,
          created_at INTEGER NOT NULL, PRIMARY KEY (team_id, installation_id)) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS github_connect_states (
          state TEXT PRIMARY KEY, team_id TEXT NOT NULL, user_id TEXT, return_to TEXT, created_at INTEGER NOT NULL) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS github_pending_requests (
          team_id TEXT NOT NULL, user_id TEXT NOT NULL, created_at INTEGER NOT NULL, PRIMARY KEY (team_id, user_id)) WITHOUT ROWID;
      `);
      const e = c.env;
      const appId = e.CLOUD_TS_GITHUB_APP_ID;
      const privateKey = e.CLOUD_TS_GITHUB_APP_PRIVATE_KEY;
      slug = e.CLOUD_TS_GITHUB_APP_SLUG ?? null;
      cfg =
        appId && privateKey
          ? {
              appId,
              privateKey,
              slug,
              clientId: e.CLOUD_TS_GITHUB_APP_CLIENT_ID ?? null,
              clientSecret: e.CLOUD_TS_GITHUB_APP_CLIENT_SECRET ?? null,
              api: (e.CLOUD_TS_GITHUB_API_URL ?? "https://api.github.com").replace(/\/+$/, ""),
              web: (e.CLOUD_TS_GITHUB_WEB_URL ?? "https://github.com").replace(/\/+$/, ""),
            }
          : null;
      if (!gitCredentialProviders.includes(provider)) gitCredentialProviders.push(provider);
      if (!snapshotHooks.includes(sealForSnapshot)) snapshotHooks.push(sealForSnapshot);
      // Note: Personal logins are NEVER stored in SQLite (loginStore removed intentionally).
      // Actively purge any legacy personal GitHub login rows left in `sealed` from earlier versions.
      try {
        c.sql.run("DELETE FROM sealed WHERE store = 'github.logins'");
      } catch {
        // `sealed` table may not exist yet on fresh databases.
      }
      const ds = (deviceStore = sealed(c, "github.devices"));
      if (!ds.on) return;
      return (async () => {
        for (const [k, d] of await ds.load()) if (!devices.has(k)) devices.set(k, d);
      })();
    },

    shutdown() {
      const i = gitCredentialProviders.indexOf(provider);
      if (i >= 0) gitCredentialProviders.splice(i, 1);
      const j = snapshotHooks.indexOf(sealForSnapshot);
      if (j >= 0) snapshotHooks.splice(j, 1);
      for (const [, p] of pendingProxy) {
        clearTimeout(p.timer);
      }
      pendingProxy.clear();
    },

    routes: () => routes,

    machineEnv: (): Record<string, string> => {
      const env: Record<string, string> = {};
      if (cfg && cfg.web !== "https://github.com") env.CLOUD_TS_GITHUB_WEB_URL = cfg.web;
      if (ctx?.env.CLOUD_TS_GITHUB_EDGE_URL) env[GITHUB_ENV.edgeUrl] = ctx.env.CLOUD_TS_GITHUB_EDGE_URL;
      if (ctx?.env.CLOUD_TS_GITHUB_GIT_EDGE_URL) env.CLOUD_TS_GITHUB_GIT_EDGE_URL = ctx.env.CLOUD_TS_GITHUB_GIT_EDGE_URL;
      if (ctx?.env.CLOUD_TS_GITHUB_API_EDGE_URL) env.CLOUD_TS_GITHUB_API_EDGE_URL = ctx.env.CLOUD_TS_GITHUB_API_EDGE_URL;
      if (ctx?.env[GITHUB_ENV.transparentEgress]) env[GITHUB_ENV.transparentEgress] = ctx.env[GITHUB_ENV.transparentEgress]!;
      return env;
    },

    async beforeSessionStart({ thread, machine, req }): Promise<{ env?: Record<string, string> } | void> {
      const repo = repoOf(thread);
      await carry(thread.sessionId, machine.id, req, thread.id, repo);
      pushIdentity(thread.sessionId, machine.id);
      if (!repo) return;
      // NEVER put GIT_TOKEN in the agent session's env! Keep non-secret metadata only so git/gh
      // fetch fresh short-lived tokens per-request or route through Mac proxy / PlatformEdge.
      try {
        const app = await tryApp({ teamId: thread.teamId, repo, sessionId: thread.sessionId, machineId: thread.machineId });
        if ("token" in app) {
          return {
            env: {
              [GITHUB_ENV.user]: GITHUB_TOKEN_USER,
              [GITHUB_ENV.host]: "github.com",
              [GITHUB_ENV.source]: "app",
              ...(app.expiresAt ? { [GITHUB_ENV.expiresAt]: String(app.expiresAt) } : {}),
              [GITHUB_ENV.session]: thread.sessionId,
            },
          };
        }
        if (!canFallbackToPersonalLogin(app)) return;
        if (proxySessions.has(thread.sessionId)) {
          await syncProxySession(thread.sessionId, machine.id, repo, true);
          return {
            env: {
              [GITHUB_ENV.host]: "github.com",
              [GITHUB_ENV.source]: "login",
              [GITHUB_ENV.proxy]: "1",
              [GITHUB_ENV.session]: thread.sessionId,
            },
          };
        }
        const login = logins.get(thread.sessionId);
        if (login && (await loginReach(login, repo)) !== "none") {
          return {
            env: {
              [GITHUB_ENV.user]: GITHUB_TOKEN_USER,
              [GITHUB_ENV.host]: "github.com",
              [GITHUB_ENV.source]: "login",
              [GITHUB_ENV.session]: thread.sessionId,
            },
          };
        }
        return;
      } catch {
        return;
      }
    },

    sessionEnv(thread) {
      if (repoOf(thread) || proxySessions.has(thread.sessionId) || logins.has(thread.sessionId)) {
        return { [GITHUB_ENV.session]: thread.sessionId };
      }
      return undefined;
    },

    onClientExt(client: LiveClient, msg: Ext) {
      if (msg.ns !== GITHUB_NS) return;
      if (msg.type === "proxy.register") {
        const b = (msg.body ?? {}) as Partial<GithubProxyRegister>;
        const ids = Array.isArray(b.threadIds) ? b.threadIds : [];
        for (const threadId of ids.slice(0, 256)) {
          if (typeof threadId !== "string") continue;
          const t = ctx.control.getThread(threadId);
          if (!t || !visibleTo(client.principal, t.teamId)) continue;
          if (t.createdBy && client.principal?.userId && t.createdBy !== client.principal.userId) continue;
          let set = proxyClients.get(threadId);
          if (!set) proxyClients.set(threadId, (set = new Set()));
          set.delete(client);
          set.add(client);
        }
        return;
      }
      if (msg.type === "proxy.response") {
        const b = (msg.body ?? {}) as Partial<GithubProxyResponse>;
        const id = (typeof b.id === "string" && b.id) || msg.id;
        if (!id) return;
        const waiter = pendingProxy.get(id);
        if (!waiter || waiter.client !== client) return;
        pendingProxy.delete(id);
        clearTimeout(waiter.timer);
        waiter.reply({
          id,
          status: typeof b.status === "number" ? b.status : 502,
          headers: b.headers && typeof b.headers === "object" ? b.headers : {},
          ...(typeof b.bodyBase64 === "string" ? { bodyBase64: b.bodyBase64 } : {}),
          ...(typeof b.error === "string" ? { error: b.error } : {}),
        });
      }
    },

    onClientClose(client: LiveClient) {
      for (const [threadId, set] of proxyClients) {
        set.delete(client);
        if (!set.size) proxyClients.delete(threadId);
      }
      for (const [id, waiter] of pendingProxy) {
        if (waiter.client !== client) continue;
        pendingProxy.delete(id);
        clearTimeout(waiter.timer);
        waiter.reply({ id, status: 503, headers: {}, error: MAC_OFFLINE_MSG });
      }
    },

    onMachineExt(machineId, msg) {
      if (msg.ns !== GITHUB_NS || !msg.id) return;
      const id = msg.id;
      if (msg.type === "token") {
        const reply = (body: GithubTokenResult | GithubTokenError) => ctx.sendToMachine(machineId, { op: "ext", ns: GITHUB_NS, type: "token.result", id, body });
        answerMachine(machineId, (msg.body ?? {}) as GithubTokenRequest).then(reply, (e: unknown) =>
          reply({
            error: (e as Error).message,
            code: e instanceof GithubError ? e.code : "github_error",
            ...(e instanceof GithubError && e.detail ? { detail: e.detail } : {}),
            repo: parseRepoPath((msg.body as GithubTokenRequest | undefined)?.repo) ?? null,
          }),
        );
        return;
      }
      if (msg.type === "proxy.request") {
        const req = (msg.body ?? {}) as GithubProxyRequest;
        const reply = (body: GithubProxyResponse) => ctx.sendToMachine(machineId, { op: "ext", ns: GITHUB_NS, type: "proxy.response", id, body });
        ctx.waitUntil(
          relayProxyRequest(machineId, { ...req, id: req.id || id }).then(reply, (e: unknown) =>
            reply({ id: req.id || id, status: 502, headers: {}, error: (e as Error).message }),
          ),
        );
      }
    },

    credentialFor,
    setLogin,
    forgetLogin,
  };
}

/** Listed in FEATURES: one instance per control plane (see per-control.ts). */
export const github = perControl(() => githubFeature());
