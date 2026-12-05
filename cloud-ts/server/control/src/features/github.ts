import type { CreateThreadRequest, Principal, ThreadInfo } from "@cloud-ts/protocol";
import { newId } from "@cloud-ts/protocol";
import {
  GITHUB_ENV,
  GITHUB_NS,
  GITHUB_TOKEN_USER,
  type GithubAccessDetail,
  type GithubAccount,
  type GitIdentity,
  type GithubAccountsSync,
  cleanGitIdentity,
  type GithubConnectRequest,
  type GithubConnectResponse,
  type GithubCredentialSource,
  type GithubDevicePoll,
  type GithubDeviceStart,
  type GithubErrorCode,
  type GithubInstallation,
  type GithubRepo,
  type GithubReposResponse,
  type GithubRepoStatus,
  type GithubStatus,
  type GithubThreadOptions,
  type GithubThreadStatus,
  type GithubTokenError,
  type GithubTokenRequest,
  type GithubTokenResult,
  parseRepoPath,
} from "@cloud-ts/protocol/ext/github";
import { visibleTo } from "../control.ts";
import { snapshotHooks } from "./snapshot-hooks.ts";
import { sealed, type Sealed } from "../seal.ts";
import { perControl } from "./per-control.ts";
import { type GitCredentialProvider, gitCredentialProviders } from "./repos.ts";
import type { Feature, FeatureCtx, Routes } from "./types.ts";

// GitHub for cloud-ts: App connect per team, repo listing, and short-lived credentials for
// the machine. Two credential sources, tried in this order for a repo (the same order the
// current Cloud uses):
//
//   1. the person's own GitHub login, carried for one session, when it can push to the repo;
//   2. an App installation token minted for that one repo (at most one hour);
//   3. the carried login again when it can only read and the App does not cover the repo.
//
// Nothing here stores a token. Installation tokens and carried logins live in memory only;
// the database holds installation ids and the pending connect states.
//
// Configuration (env):
//   CLOUD_TS_GITHUB_APP_ID             the App's id (or its client id), the JWT issuer
//   CLOUD_TS_GITHUB_APP_PRIVATE_KEY    PEM (PKCS#1 or PKCS#8); "\n" escapes and base64 are accepted
//   CLOUD_TS_GITHUB_APP_SLUG           optional; read from GET /app otherwise
//   CLOUD_TS_GITHUB_APP_CLIENT_ID      optional, with the secret: the callback then requires
//   CLOUD_TS_GITHUB_APP_CLIENT_SECRET  GitHub's `code` and checks the person can see the installation
//   CLOUD_TS_GITHUB_API_URL            default https://api.github.com
//   CLOUD_TS_GITHUB_WEB_URL            default https://github.com

export type GithubFeatureOpts = {
  /** Every GitHub HTTP call goes through this. Tests pass a fake GitHub. */
  fetch?: (input: string, init?: RequestInit) => Promise<Response>;
  now?: () => number;
  /**
   * Where a repo's token comes from, instead of this control plane's own GitHub App: a host that already has the
   * team's GitHub connection (a platform's account service) mints it. Asked for every token the App would mint
   * (a clone at thread start, a session's env, a machine's `gh`/git ask); the person's own login still wins where
   * it can push. A miss is answered with its code (`not_connected`, `no_access`, ...), as the App path answers one.
   */
  tokenSource?: GithubTokenSource;
};

export type GithubTokenAsk = { teamId: string | null | undefined; repo: string; sessionId?: string; machineId?: string | null };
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
  /** Carry the person's own GitHub token (and every gh account of their computer) for one session (memory only). */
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
  token: string | null; // the active github.com account's, the one git uses; null: only other hosts
  user: string | null;
  reach: Map<string, { access: "push" | "pull" | "none"; at: number }>;
  accounts: GithubAccount[]; // every gh account to sync to the machine
  synced: boolean; // the client sent its accounts (not only a token)
  /** GitHub's own name and noreply address for the login: what a commit is by when the client named neither. */
  profile?: GitIdentity;
};
type Device = { deviceCode: string; interval: number; expiresAt: number; nextAt: number; teamId: string; threadId: string | null; state: GithubDevicePoll["state"]; user?: string | null };
type Minted = { token: string; expiresAt: number };

const STATE_TTL_MS = 60 * 60_000; // an install can wait on an organization owner
const REUSE_MIN_LEFT_MS = 15 * 60_000; // reuse a minted token while this much life remains
const REACH_TTL_MS = 5 * 60_000;
const JSON_HEADERS = { "content-type": "application/json" };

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
  // PrivateKeyInfo ::= SEQUENCE { version 0, AlgorithmIdentifier { rsaEncryption, NULL }, OCTET STRING { PKCS#1 } }
  const alg = [0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05, 0x00];
  const body = [0x02, 0x01, 0x00, ...alg, 0x04, ...derLen(der.length), ...der];
  return new Uint8Array([0x30, ...derLen(body.length), ...body]);
}

export function githubFeature(o: GithubFeatureOpts = {}): GithubFeature {
  const doFetch = o.fetch ?? ((input: string, init?: RequestInit) => fetch(input, init));
  const now = o.now ?? Date.now;
  let ctx!: FeatureCtx;
  let cfg: Config | null = null;
  let signingKey: Promise<CryptoKey> | null = null;
  let jwt: { value: string; exp: number } | null = null;
  let slug: string | null = null;
  const minted = new Map<string, Minted>(); // `${installationId}|${repoName or "*"}`
  const logins = new Map<string, Login>(); // sessionId -> the person's own token (memory only)
  const loginNotes = new Map<string, { state: "none" | "not_carried"; rejected?: boolean }>();
  /** sessionId -> the git name and email the client named (memory only: the client sends them again). */
  const identities = new Map<string, GitIdentity>();
  const devices = new Map<string, Device>(); // pollId -> a device sign-in in progress (memory only)
  // Where the deployment sets a sealing key, the two maps above are also kept encrypted (seal.ts): a runtime
  // that drops memory when idle (edge) would otherwise lose a login seconds after it was sent.
  let loginStore: Sealed<Omit<Login, "reach">> | null = null;
  let deviceStore: Sealed<Device> | null = null;
  const keepLogin = (sessionId: string, l: Login) => {
    logins.set(sessionId, l);
    loginStore?.put(sessionId, { token: l.token, user: l.user, accounts: l.accounts, synced: l.synced, ...(l.profile ? { profile: l.profile } : {}) });
  };
  const dropLogin = (sessionId: string) => {
    logins.delete(sessionId);
    loginStore?.del(sessionId);
  };
  /** Machines that were sent gh accounts since their last seal. Written down: a snapshot must not forget it. */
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
    const exp = sec + 540; // GitHub allows at most 10 minutes; iat is backdated for clock drift
    const head = `${b64url(JSON.stringify({ alg: "RS256", typ: "JWT" }))}.${b64url(JSON.stringify({ iat: sec - 60, exp, iss: cfg.appId }))}`;
    const sig = await crypto.subtle.sign("RSASSA-PKCS1-v1_5", await signingKey, new TextEncoder().encode(head));
    jwt = { value: `${head}.${b64url(new Uint8Array(sig))}`, exp };
    return jwt.value;
  }

  async function gh<T = Record<string, unknown>>(method: string, path: string, bearer: string, body?: unknown): Promise<{ status: number; body: T }> {
    const base = cfg?.api ?? "https://api.github.com";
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

  /** Ask GitHub about each of the team's installations again: drop the removed, update the rest. */
  async function refresh(teamId: string) {
    const bearer = await appJwt();
    for (const row of rowsFor(teamId)) {
      const r = await gh<GhInstallation>("GET", `/app/installations/${row.installation_id}`, bearer);
      if (r.status === 404) dropInstallation(teamId, row.installation_id);
      else if (r.status === 200) saveInstallation(teamId, row.user_id, r.body);
    }
  }

  /** An installation token, for one repo of it (`repoName`) or for all it covers (null). */
  async function mint(row: InstallationRow, repoName: string | null): Promise<Minted | null> {
    const key = `${row.installation_id}|${repoName ?? "*"}`;
    const have = minted.get(key);
    if (have && have.expiresAt - now() > REUSE_MIN_LEFT_MS) return have;
    const r = await gh<{ token?: string; expires_at?: string; message?: string }>(
      "POST",
      `/app/installations/${row.installation_id}/access_tokens`,
      await appJwt(),
      repoName ? { repositories: [repoName] } : {},
    );
    if (r.status === 404) {
      dropInstallation(row.team_id, row.installation_id); // uninstalled since we last looked
      return null;
    }
    if (r.status === 422) return null; // the installation does not cover this repo
    if (r.status === 403 && row.suspended) return null;
    if (r.status !== 201 || !r.body.token) throw new GithubError("github_error", `GitHub refused a token (${r.status}${r.body.message ? `: ${r.body.message}` : ""})`);
    const m = { token: r.body.token, expiresAt: r.body.expires_at ? Date.parse(r.body.expires_at) : now() + 60 * 60_000 };
    minted.set(key, m);
    return m;
  }

  type AppMiss = { code: GithubErrorCode; detail?: GithubAccessDetail; installationId?: number };

  async function appToken(teamId: string | null | undefined, repo: string): Promise<Minted | AppMiss> {
    if (!cfg) return { code: "not_configured" };
    const rows = rowsFor(teamId).filter((r) => !r.suspended);
    if (!rows.length) return { code: "not_connected" };
    const [owner, name] = repo.split("/") as [string, string];
    let installed: number | undefined;
    for (const row of rows.filter((r) => r.account_login.toLowerCase() === owner.toLowerCase())) {
      const m = await mint(row, name);
      if (m) return m;
      if (rowsFor(teamId).some((r) => r.installation_id === row.installation_id)) installed ??= row.installation_id; // not dropped as uninstalled
    }
    return installed ? { code: "no_access", detail: "repo_not_granted", installationId: installed } : { code: "no_access", detail: "owner_not_installed" };
  }

  /** A token from the host's source (`tokenSource`), kept until shortly before it ends, per machine and repo. */
  async function sourced(a: GithubTokenAsk): Promise<Minted | (AppMiss & { message?: string })> {
    const key = `src|${a.machineId ?? ""}|${a.teamId ?? ""}|${a.repo.toLowerCase()}`;
    const have = minted.get(key);
    if (have && have.expiresAt - now() > 5 * 60_000) return have;
    const r = await o.tokenSource!(a);
    if (!("token" in r)) return r;
    const m = { token: r.token, expiresAt: r.expiresAt ?? now() + 30 * 60_000 };
    minted.set(key, m);
    return m;
  }

  // ---------- the person's own login ----------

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

  async function credentialFor(a: GithubTokenAsk): Promise<GithubCredential> {
    const repo = parseRepoPath(a.repo);
    if (!repo) throw new GithubError("no_repo", `not a GitHub repo: ${a.repo}`);
    const login = a.sessionId ? logins.get(a.sessionId) : undefined;
    const reach = login ? await loginReach(login, repo) : "none";
    if (login && reach === "push") return loginCredential(login, repo);
    let app: Minted | (AppMiss & { message?: string });
    try {
      app = o.tokenSource ? await sourced({ ...a, repo }) : await appToken(a.teamId, repo);
    } catch (e) {
      if (login && reach === "pull") return loginCredential(login, repo);
      throw e;
    }
    if ("token" in app) return { token: app.token, expiresAt: app.expiresAt, source: "app", user: null, repo };
    if (login && reach === "pull") return loginCredential(login, repo);
    const why: Record<string, string> = {
      not_configured: "GitHub is not set up on this Cloud",
      not_connected: "GitHub is not connected for this team",
      no_access:
        app.detail === "repo_not_granted"
          ? `the GitHub App is not installed on ${repo} (it is on ${repo.split("/")[0]}, without this repo)`
          : `the GitHub App is not installed on ${repo}`,
    };
    throw new GithubError(app.code, `${app.message ?? why[app.code] ?? app.code}${login?.token ? `, and the GitHub login ${login.user ?? ""} has no access to it` : ""}`, app.detail);
  }

  /** Well-formed accounts only: a host and user gh would write, a token. */
  function cleanAccounts(list: unknown): GithubAccount[] {
    if (!Array.isArray(list)) return [];
    const out: GithubAccount[] = [];
    for (const a of list as Partial<GithubAccount>[]) {
      if (!a || typeof a.host !== "string" || typeof a.token !== "string" || !a.token || /\s/.test(a.token)) continue;
      if (!/^[A-Za-z0-9.-]+(:\d+)?$/.test(a.host) || (typeof a.user === "string" && a.user && !/^[\w.-]+$/.test(a.user))) continue;
      out.push({ host: a.host.toLowerCase(), user: typeof a.user === "string" ? a.user : "", token: a.token, active: !!a.active });
    }
    return out.slice(0, 32);
  }

  async function setLogin(sessionId: string, tokenIn: string | undefined, accountsIn?: GithubAccount[]) {
    let accounts = cleanAccounts(accountsIn ?? []);
    const dotcom = accounts.filter((a) => a.host === "github.com");
    const token = tokenIn || (dotcom.find((a) => a.active) ?? dotcom[0])?.token || null;
    let user: string | null = null;
    let profile: GitIdentity | undefined;
    if (token) {
      const r = await gh<{ login?: string; id?: number; name?: string | null; email?: string | null }>("GET", "/user", token).catch(() => null);
      if (r && r.status === 401) {
        dropLogin(sessionId);
        loginNotes.set(sessionId, { state: "not_carried", rejected: true });
        return { user: null, rejected: true };
      }
      user = (r?.status === 200 && r.body.login) || null;
      // The address GitHub gives every account, so a commit is theirs without showing a private one.
      if (user) profile = cleanGitIdentity({ name: r!.body.name || user, email: r!.body.email || (typeof r!.body.id === "number" ? `${r!.body.id}+${user}@users.noreply.github.com` : `${user}@users.noreply.github.com`) });
    } else if (!accounts.length) throw new GithubError("github_error", "no token");
    // The token alone (an older client): it is the active github.com account.
    if (token && !accounts.some((a) => a.token === token)) accounts = [{ host: "github.com", user: user ?? "", token, active: true }, ...accounts.map((a) => (a.host === "github.com" ? { ...a, active: false } : a))];
    // gh needs a user name per account: the active one's comes from GitHub when the client had none.
    accounts = accounts.map((a) => (a.token === token && !a.user && user ? { ...a, user } : a)).filter((a) => a.user);
    keepLogin(sessionId, { token, user, reach: new Map(), accounts, synced: !!accountsIn?.length, ...(profile ? { profile } : {}) });
    loginNotes.delete(sessionId);
    return { user, rejected: false };
  }

  /** The session's gh accounts to its machine (its gh then lists them). */
  function pushAccounts(sessionId: string, machineId: string | null | undefined) {
    const l = logins.get(sessionId);
    if (!machineId || !l?.accounts.length) return;
    const body: GithubAccountsSync = { sessionId, accounts: l.accounts };
    if (ctx.sendToMachine(machineId, { op: "ext", ns: GITHUB_NS, type: "accounts", body })) syncedMachines.add(machineId);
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
    dropLogin(sessionId);
    loginNotes.set(sessionId, { state: "not_carried" });
    if (machineId) ctx.sendToMachine(machineId, { op: "ext", ns: GITHUB_NS, type: "forget", body: { sessionId } });
  }

  const repoOf = (t: ThreadInfo) => (t.repo ? parseRepoPath(`${t.repo.owner}/${t.repo.name}`) : null);

  async function threadStatus(t: ThreadInfo): Promise<GithubThreadStatus> {
    const login = logins.get(t.sessionId);
    const note = loginNotes.get(t.sessionId);
    const repo = repoOf(t);
    let source: GithubCredentialSource | null = null;
    let needs: GithubErrorCode | null = null;
    if (repo) {
      try {
        source = (await credentialFor({ teamId: t.teamId, repo, sessionId: t.sessionId, machineId: t.machineId })).source;
      } catch (e) {
        needs = e instanceof GithubError ? e.code : "github_error";
      }
    }
    return {
      githubLogin: login ? "carried" : (note?.state ?? "none"),
      githubUser: login?.user ?? null,
      ...(note?.rejected ? { loginRejected: true } : {}),
      repo,
      source,
      needs,
      ...(login?.synced ? { accounts: login.accounts.map(({ host, user, active }) => ({ host, user, active })) } : {}),
      ...(identityOf(t.sessionId) ? { identity: identityOf(t.sessionId) } : {}),
    };
  }

  // ---------- the machine asks for a token ----------

  async function answerMachine(machineId: string, req: GithubTokenRequest): Promise<GithubTokenResult> {
    const machine = ctx.control.getMachine(machineId);
    if (!machine) throw new GithubError("no_access", "unknown machine");
    // A session counts only when it runs on the machine that asks.
    const thread = req.sessionId ? ctx.control.listThreads().find((t) => t.sessionId === req.sessionId && t.machineId === machineId) : undefined;
    const repo = parseRepoPath(req.repo) ?? (thread ? repoOf(thread) : null);
    const login = thread ? logins.get(thread.sessionId) : undefined;
    if (!repo) {
      if (login?.token) return loginCredential(login, null);
      throw new GithubError("no_repo", "no GitHub repo to get a token for (run this inside a clone, or name the repo)");
    }
    return credentialFor({ teamId: thread?.teamId ?? machine.teamId, repo, sessionId: thread?.sessionId, machineId });
  }

  // ---------- clones at thread start (the repos feature asks; see gitCredentialProviders) ----------

  /** "owner/name" when the URL is a repo on the GitHub this control plane talks to; else null. */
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

  /** What a start request carries for its session: the person's login, gh accounts and git identity. Safe to call twice. */
  async function carry(sessionId: string, machineId: string, req: unknown) {
    const g = (req as (CreateThreadRequest & GithubThreadOptions) | null | undefined)?.github;
    if (!g || typeof g !== "object") return;
    const identity = cleanGitIdentity(g.identity);
    if (identity) identities.set(sessionId, identity);
    if ((typeof g.token === "string" && g.token) || (Array.isArray(g.accounts) && g.accounts.length)) {
      const token = typeof g.token === "string" && g.token ? g.token : undefined;
      const accounts = cleanAccounts(g.accounts);
      delete g.token; // no later feature or log sees the person's tokens
      delete g.accounts;
      const r = await setLogin(sessionId, token, accounts);
      if (!r.rejected) pushAccounts(sessionId, machineId);
    } else if ((g.login === "none" || g.login === "not_carried") && !logins.has(sessionId)) {
      loginNotes.set(sessionId, { state: g.login });
    }
  }

  const provider: GitCredentialProvider = async (a, c) => {
    if (c !== ctx) return null; // another control plane in this process
    const repo = repoOfUrl(a.url);
    if (!repo) return null;
    try {
      const machineId = a.machineId ?? (a.sessionId ? ctx.control.listThreads().find((t) => t.sessionId === a.sessionId)?.machineId : undefined);
      // The clone runs in another feature's `beforeSessionStart`, which a host may order before this one's: the
      // login the start request carries is taken here, so the clone has it either way.
      if (a.req && a.sessionId && machineId) await carry(a.sessionId, machineId, a.req);
      const cred = await credentialFor({ teamId: a.teamId, repo, sessionId: a.sessionId, machineId });
      return { token: cred.token, username: GITHUB_TOKEN_USER };
    } catch {
      return null; // nothing serves the repo: the clone runs with what the machine has (a public repo still works)
    }
  };

  // ---------- connect ----------

  /** With OAuth credentials set: is this installation one the person who came back can see? */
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
    // "request": an organization member asked an owner to install. Nothing to store yet; the
    // state stays valid so the owner's approval can finish with the same link.
    if (q.get("setup_action") === "request" || !q.get("installation_id")) {
      ctx.sql.run("INSERT OR REPLACE INTO github_pending_requests (team_id, user_id, created_at) VALUES (?, ?, ?)", row.team_id, row.user_id ?? "", now());
      return done("requested");
    }
    const installationId = Number(q.get("installation_id"));
    if (!Number.isSafeInteger(installationId) || installationId <= 0) return fail(400, "bad installation_id");
    // installation_id comes from the browser, so it proves nothing by itself. With OAuth
    // credentials set, GitHub's `code` must show the person can see that installation.
    if (cfg.clientId && cfg.clientSecret) {
      const code = q.get("code");
      if (!code || !(await personSeesInstallation(code, installationId))) return fail(403, "GitHub did not confirm you can use that installation");
    }
    const r = await gh<GhInstallation>("GET", `/app/installations/${installationId}`, await appJwt());
    if (r.status !== 200) return fail(400, `GitHub does not know that installation of this App (${r.status})`);
    ctx.sql.run("DELETE FROM github_connect_states WHERE state = ?", state); // one use
    saveInstallation(row.team_id, row.user_id, r.body);
    ctx.sql.run("DELETE FROM github_pending_requests WHERE team_id = ?", row.team_id);
    return done("connected", { installation: toInstallation(rowsFor(row.team_id).find((x) => x.installation_id === installationId)!) });
  }

  // ---------- what the picker needs ----------

  /** The installation's configure page on GitHub, where repos are added to it. */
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

  // ---------- device sign-in (relayed for a computer with no gh login) ----------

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
    if (now() < d.nextAt) return { state: "pending" }; // GitHub asks for no more than one poll per interval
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
          pushAccounts(t.sessionId, t.machineId);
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

  /** Before a snapshot of a machine: its synced accounts and cached tokens go; after it, the accounts come back. */
  async function sealForSnapshot(machineId: string, c: FeatureCtx): Promise<(() => void) | void> {
    if (c !== ctx) return;
    try {
      await ctx.requestMachine(machineId, GITHUB_NS, "seal", {}, 30_000);
      syncedMachines.delete(machineId);
    } catch (e) {
      // Fail closed only where tokens may be: a machine that was never sent any snapshots as it is.
      if (syncedMachines.has(machineId)) throw new Error(`the machine holds synced GitHub accounts and could not remove them before the snapshot: ${(e as Error).message}`);
      return;
    }
    return () => {
      for (const t of ctx.control.listThreads()) if (t.machineId === machineId) pushAccounts(t.sessionId, machineId);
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
        // With a host's token source the App is the host's: whether a repo is covered is said per repo.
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
        // GitHub's redirect back names no team: the state says which control plane issued it (routing only).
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
          const tok = await mint(row, null);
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
      const b = (await req.json().catch(() => ({}))) as { token?: string; accounts?: GithubAccount[]; identity?: GitIdentity };
      const token = typeof b.token === "string" && b.token ? b.token : undefined;
      const accounts = cleanAccounts(b.accounts);
      const identity = cleanGitIdentity(b.identity);
      if (identity) identities.set(t.sessionId, identity);
      if (!token && !accounts.length) {
        // The identity alone (a computer with no GitHub login, or one that is not carried).
        if (!identity) return json({ error: "token, accounts or identity is required" }, 400);
        pushIdentity(t.sessionId, t.machineId);
        return json(await threadStatus(t));
      }
      const r = await setLogin(t.sessionId, token, accounts);
      // The machine may hold an App answer (or a refusal) for this session: ask again. A refused
      // login also takes its accounts off the machine; an accepted one replaces them.
      if (t.machineId) ctx.sendToMachine(t.machineId, { op: "ext", ns: GITHUB_NS, type: "forget", body: { sessionId: t.sessionId, ...(r.rejected ? {} : { keepAccounts: true }) } });
      if (!r.rejected) pushAccounts(t.sessionId, t.machineId);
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
    // Bun only: installation -> team is global data, and the callback and webhook arrive without a team.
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
      const ls = (loginStore = sealed(c, "github.logins"));
      const ds = (deviceStore = sealed(c, "github.devices"));
      // Nothing to wait for without a sealing key: init stays synchronous then.
      if (!ls.on) return;
      return (async () => {
        for (const [k, l] of await ls.load()) if (!logins.has(k)) logins.set(k, { ...l, reach: new Map() });
        for (const [k, d] of await ds.load()) if (!devices.has(k)) devices.set(k, d);
      })();
    },

    shutdown() {
      const i = gitCredentialProviders.indexOf(provider);
      if (i >= 0) gitCredentialProviders.splice(i, 1);
      const j = snapshotHooks.indexOf(sealForSnapshot);
      if (j >= 0) snapshotHooks.splice(j, 1);
    },

    routes: () => routes,

    // A GitHub other than github.com (Enterprise, or a test's): the machine's git helper answers for it.
    machineEnv: (): Record<string, string> => (cfg && cfg.web !== "https://github.com" ? { CLOUD_TS_GITHUB_WEB_URL: cfg.web } : {}),

    async beforeSessionStart({ thread, machine, req }) {
      await carry(thread.sessionId, machine.id, req);
      // Before the agent's first turn: a commit it makes is the person's.
      pushIdentity(thread.sessionId, machine.id);
      const repo = repoOf(thread);
      if (!repo) return; // no env: a session without one keeps its warm harness
      try {
        const c = await credentialFor({ teamId: thread.teamId, repo, sessionId: thread.sessionId, machineId: thread.machineId });
        return {
          env: {
            [GITHUB_ENV.token]: c.token,
            [GITHUB_ENV.user]: GITHUB_TOKEN_USER,
            [GITHUB_ENV.host]: "github.com",
            [GITHUB_ENV.source]: c.source,
            ...(c.expiresAt ? { [GITHUB_ENV.expiresAt]: String(c.expiresAt) } : {}),
            [GITHUB_ENV.session]: thread.sessionId,
          },
        };
      } catch {
        return; // GET /v1/github/threads/:id says what the thread needs
      }
    },

    onMachineExt(machineId, msg) {
      if (msg.ns !== GITHUB_NS || msg.type !== "token" || !msg.id) return;
      const id = msg.id;
      const reply = (body: GithubTokenResult | GithubTokenError) => ctx.sendToMachine(machineId, { op: "ext", ns: GITHUB_NS, type: "token.result", id, body });
      answerMachine(machineId, (msg.body ?? {}) as GithubTokenRequest).then(reply, (e: unknown) =>
        reply({
          error: (e as Error).message,
          code: e instanceof GithubError ? e.code : "github_error",
          ...(e instanceof GithubError && e.detail ? { detail: e.detail } : {}),
          repo: parseRepoPath((msg.body as GithubTokenRequest | undefined)?.repo) ?? null,
        }),
      );
    },

    credentialFor,
    setLogin,
    forgetLogin,
  };
}

/** Listed in FEATURES: one instance per control plane (see per-control.ts). */
export const github = perControl(() => githubFeature());
