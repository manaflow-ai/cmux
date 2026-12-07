import { existsSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import type { CloudClient } from "@cloud-ts/client";
import { cleanGitIdentity } from "@cloud-ts/protocol/ext/github";
import type {
  GitIdentity,
  GithubAccount,
  GithubConnectResponse,
  GithubDevicePoll,
  GithubDeviceStart,
  GithubThreadOptions,
  GithubThreadStatus,
} from "@cloud-ts/protocol/ext/github";

// GitHub for a Cloud v2 chat, from this computer.
//
// "Use my GitHub login": every gh account of this computer (`gh auth status`: each host, each
// user, which one is active) with its token rides to the thread when it starts (`github:
// { token, accounts }` on `POST /v1/threads`) and again whenever one changed or the control
// plane lost them (`PUT /v1/github/threads/:id/login`), so the chat's machine has the same gh
// accounts and `git` and `gh` work there for the repositories the person can reach. It is carried only
// while the cmux setting `cloud.useMyGitHubLogin` is on (its default); the control plane keeps
// it in memory for that thread's session and nothing here writes it anywhere.
//
// The Connect GitHub card: `connect` asks the control plane for the page that installs the
// cmux GitHub App for the team (`POST /v1/github/connect`), and `status` says what the chat's
// repository still needs (`GET /v1/github/threads/:id`).

/** The cmux setting that lets a Cloud chat use this computer's GitHub login. */
export const GITHUB_LOGIN_SETTING = "cloud.useMyGitHubLogin";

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

/** The setting that names a new Cloud chat's machine size when the chat picks none (Settings, Machines). */
export const DEFAULT_SIZE_SETTING = "cloud.defaultMachineSize";

/**
 * The machine size the person set as their default (`cloud.defaultMachineSize`: sm, md, lg, xl, 2xl), read from
 * the settings file at each use so a change needs no restart. None while it is `auto`, unset, not a size, or the
 * file cannot be read: the bridge's own default applies then.
 */
export function defaultMachineSize(env: Env = process.env): string | undefined {
  const path = settingsPath(env);
  if (!existsSync(path)) return undefined;
  try {
    const doc = parseJsonc(readFileSync(path, "utf8")) as Record<string, unknown>;
    const value = doc[DEFAULT_SIZE_SETTING] ?? (doc.cloud as Record<string, unknown> | undefined)?.defaultMachineSize;
    return typeof value === "string" && ["sm", "md", "lg", "xl", "2xl"].includes(value) ? value : undefined;
  } catch {
    return undefined;
  }
}

/**
 * Whether this computer's GitHub login may ride to Cloud. CMUX_CLOUD_V2_GITHUB_LOGIN (`on` or
 * `off`) decides when set: whoever starts the bridge passes the effective setting there, which
 * is how an administrator's policy reaches it. Otherwise the person's settings file is read
 * at each use, and the login is carried unless the file turns the setting off. A file that
 * cannot be read carries nothing.
 */
export function useMyGitHubLogin(env: Env = process.env): boolean {
  const forced = env.CMUX_CLOUD_V2_GITHUB_LOGIN?.toLowerCase();
  if (forced) return forced === "on" || forced === "1" || forced === "true";
  const path = settingsPath(env);
  if (!existsSync(path)) return true;
  try {
    const doc = parseJsonc(readFileSync(path, "utf8")) as Record<string, unknown>;
    const flat = doc[GITHUB_LOGIN_SETTING];
    const nested = (doc.cloud as Record<string, unknown> | undefined)?.useMyGitHubLogin;
    return (flat ?? nested) !== false;
  } catch {
    return false;
  }
}

/** This computer's own GitHub token, as `gh` holds it (never one an agent's environment names). */
export function ghToken(env: Env = process.env): string | undefined {
  return ghRun(env, ["auth", "token", "--hostname", "github.com"])?.trim() || undefined;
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

/**
 * Every gh account of this computer with its token: each host and user `gh auth status`
 * lists, and which is active per host. A gh without `--json` (older than 2.50) gives the
 * active github.com account only. Undefined: no account.
 */
export function ghAccounts(env: Env = process.env): GithubAccount[] | undefined {
  const out: GithubAccount[] = [];
  const listed = ghRun(env, ["auth", "status", "--json", "hosts"]);
  let hosts: Record<string, { host?: string; login?: string; active?: boolean }[]> | undefined;
  try {
    hosts = listed ? (JSON.parse(listed) as { hosts?: typeof hosts }).hosts : undefined;
  } catch {
    hosts = undefined;
  }
  for (const [host, list] of Object.entries(hosts ?? {})) {
    for (const a of Array.isArray(list) ? list : []) {
      if (!a.login || !/^[\w.-]+$/.test(host) || !/^[\w.-]+$/.test(a.login)) continue;
      const token = ghRun(env, ["auth", "token", "--hostname", host, "--user", a.login])?.trim();
      if (token) out.push({ host, user: a.login, token, active: !!a.active });
    }
  }
  if (!out.length) {
    const token = ghToken(env);
    if (token) out.push({ host: "github.com", user: "", token, active: true });
  }
  return out.length ? out : undefined;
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

// ---- the same reads without holding the bridge still ----
//
// `gh` takes about half a second a call and a start needs two or more (the accounts, then each token): read
// with `spawnSync` they held the whole bridge still for that long, in the middle of the start. These read the
// same things side by side, off the start's path (`GithubLogin.warm`).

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

/** A read of the accounts under way: whoever asks meanwhile takes the same one (a chat's opening asks three times). */
const accountsAsked = new WeakMap<Env, Promise<GithubAccount[] | undefined>>();

/** `ghAccounts`, with every account's token read at once. Nothing is kept once the read has answered. */
export function ghAccountsSoon(env: Env = process.env): Promise<GithubAccount[] | undefined> {
  const asked = accountsAsked.get(env);
  if (asked) return asked;
  const read = readAccountsSoon(env).finally(() => accountsAsked.delete(env));
  accountsAsked.set(env, read);
  return read;
}

async function readAccountsSoon(env: Env): Promise<GithubAccount[] | undefined> {
  const listed = await ghRunSoon(env, ["auth", "status", "--json", "hosts"]);
  let hosts: Record<string, { host?: string; login?: string; active?: boolean }[]> | undefined;
  try {
    hosts = listed ? (JSON.parse(listed) as { hosts?: typeof hosts }).hosts : undefined;
  } catch {
    hosts = undefined;
  }
  const asked: Promise<GithubAccount | undefined>[] = [];
  for (const [host, list] of Object.entries(hosts ?? {})) {
    for (const a of Array.isArray(list) ? list : []) {
      if (!a.login || !/^[\w.-]+$/.test(host) || !/^[\w.-]+$/.test(a.login)) continue;
      const user = a.login;
      asked.push(ghRunSoon(env, ["auth", "token", "--hostname", host, "--user", user]).then((t) => (t?.trim() ? { host, user, token: t.trim(), active: !!a.active } : undefined)));
    }
  }
  const out = (await Promise.all(asked)).filter((a): a is GithubAccount => Boolean(a));
  if (!out.length) {
    const token = (await ghRunSoon(env, ["auth", "token", "--hostname", "github.com"]))?.trim();
    if (token) out.push({ host: "github.com", user: "", token, active: true });
  }
  return out.length ? out : undefined;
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

/** The token of the active github.com account: the session's login for git. */
export const activeToken = (accounts: GithubAccount[] | undefined) =>
  (accounts?.find((a) => a.host === "github.com" && a.active) ?? accounts?.find((a) => a.host === "github.com"))?.token;

// ---------- the composer's repository picker ----------
//
// Before a chat exists, Add project's GitHub row asks what GitHub this computer has: the gh accounts
// (the connection, for Cloud v2: their login rides to the chat's machine) and the repositories those
// accounts reach, newest push first. Read with gh's own API calls, each account by its own token,
// which goes to gh in its environment only.

export type PickerRepo = { full_name: string; private: boolean; default_branch: string | null };
export type GithubPicker = {
  /** The github.com accounts (no tokens), the active one first. */
  accounts: { host: string; user: string; active: boolean }[];
  /** Whether the login is carried to Cloud (`cloud.useMyGitHubLogin`). */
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
  const clean: Record<string, string> = {};
  for (const [k, v] of Object.entries(env)) if (v !== undefined && !/^(GH|GITHUB)_(TOKEN|ENTERPRISE_TOKEN)$/.test(k)) clean[k] = v;
  const child = Bun.spawn([env.CMUX_CLOUD_V2_GH || "gh", "api", "-H", "Accept: application/vnd.github+json", path], {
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
 * The picker's answer. The open list is the first pages of each account, newest push first. `query`:
 * every word must be in `owner/name`; when what was read has no match and more exists, more pages are
 * read, and an `owner/name` the accounts reach is found by name. `cachePath`: where the read pages are
 * kept (mode 600) for ten minutes, so opening the menu again asks GitHub nothing. `kept`: only what the
 * file holds, of any age, with GitHub asked nothing; `pending` then says a read would find more or newer.
 */
export async function githubPicker(env: Env = process.env, query: string | null = null, cachePath?: string, kept = false): Promise<GithubPicker> {
  // Read without holding the bridge still: this runs as a chat opens, when the person may already be sending.
  const all = ((await ghAccountsSoon(env)) ?? []).filter((a) => a.host === "github.com");
  const accounts = [...all].sort((a, b) => Number(b.active) - Number(a.active)).slice(0, 4);
  const out: GithubPicker = { accounts: accounts.map(({ host, user, active }) => ({ host, user, active })), carried: useMyGitHubLogin(env), repos: [], truncated: false, query };
  if (!accounts.length) return out;
  const words = (query ?? "").trim().toLowerCase().split(/\s+/).filter(Boolean);
  const named = /^[A-Za-z0-9][\w.-]*\/[\w.-]+$/.test(query?.trim() ?? "") ? query!.trim() : undefined;
  const cache = readCache(cachePath, kept);
  if (kept && (Date.now() - cache.at >= PICKER_FRESH_MS || accounts.some((a) => !cache.accounts[a.user || "-"]))) out.pending = true;
  const matches = (r: PickerRepo) => words.every((w) => r.full_name.toLowerCase().includes(w));
  let failure: string | undefined;
  let wrote = false;
  const read = async (account: GithubAccount, upTo: number) => {
    const key = account.user || "-";
    const had = (cache.accounts[key] ??= { repos: [], pages: 0, complete: false });
    try {
      while (!kept && !had.complete && had.pages < upTo) {
        const list = await ghApi(env, account.token, `user/repos?per_page=100&sort=pushed&page=${had.pages + 1}`);
        if (!Array.isArray(list)) throw new Error("GitHub answered something that is no repository list");
        for (const raw of list) {
          const r = pickerRepo(raw);
          if (r && !had.repos.some((x) => x.full_name === r.full_name)) had.repos.push(r);
        }
        had.pages += 1;
        had.complete = list.length < 100;
        wrote = true;
      }
    } catch (e) {
      failure = (e as Error).message;
    }
    return had;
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
  for (const account of accounts) await read(account, PICKER_PAGES);
  collect();
  // A search what was read does not answer reads on, and asks for a repository by its name.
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

const fingerprint = (token: string) => new Bun.CryptoHasher("sha256").update(token).digest("hex").slice(0, 16);
const accountsPrint = (accounts: GithubAccount[]) =>
  fingerprint(JSON.stringify([...accounts].sort((a, b) => `${a.host}/${a.user}`.localeCompare(`${b.host}/${b.user}`))));

const identityPrint = (i: GitIdentity | undefined) => (i ? `${i.name ?? ""}\n${i.email ?? ""}` : "");

export type GithubMeta = {
  login: GithubThreadStatus["githubLogin"];
  user: string | null;
  repo: string | null;
  source: GithubThreadStatus["source"];
  needs: GithubThreadStatus["needs"];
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

export class GithubLogin {
  /** What each thread was last sent, as a fingerprint: the token itself is never kept. */
  private readonly sent = new Map<string, string>();
  /** The git identity each thread was last sent, as text. */
  private readonly sentIdentity = new Map<string, string>();
  /** When each thread's accounts were last compared with gh's, and gh's `hosts.yml` then (`ghAccountsMark`). */
  private readonly compared = new Map<string, { at: number; mark: string }>();
  private readonly statuses = new Map<string, GithubMeta>();
  private readonly devices = new Map<string, GithubDeviceStart & { state: GithubDevicePoll["state"] }>();

  constructor(
    private readonly client: CloudClient,
    private readonly env: Env = process.env,
    private readonly log?: (line: string) => void,
  ) {}

  /**
   * The `github` field of a thread's start: the accounts and the active token, or why none comes, and in every
   * case this computer's git identity.
   */
  startFields(): GithubThreadOptions {
    const identity = gitIdentity(this.env);
    const who = identity ? { identity } : {};
    if (!useMyGitHubLogin(this.env)) return { github: { login: "not_carried", ...who } };
    const accounts = ghAccounts(this.env);
    if (!accounts) return { github: { login: "none", ...who } };
    const token = activeToken(accounts);
    return { github: { ...(token ? { token } : {}), accounts, ...who } };
  }

  /** A read of the start's `github` field begun ahead of the start, and when: kept in this process only. */
  private ahead: { at: number; carried: boolean; fields: Promise<GithubThreadOptions> } | undefined;

  private async readFields(carried = useMyGitHubLogin(this.env)): Promise<GithubThreadOptions> {
    const [identity, accounts] = await Promise.all([gitIdentitySoon(this.env), carried ? ghAccountsSoon(this.env) : undefined]);
    const who = identity ? { identity } : {};
    if (!carried) return { github: { login: "not_carried", ...who } };
    if (!accounts) return { github: { login: "none", ...who } };
    const token = activeToken(accounts);
    return { github: { ...(token ? { token } : {}), accounts, ...who } };
  }

  /**
   * Begins reading what `startFields` answers, so a start that follows within `FIELDS_FRESH_MS` does not wait
   * for `gh`: called when a chat opens, before anything is typed. Nothing is sent and nothing is written.
   */
  warm(now = Date.now()): void {
    if (this.ahead && now - this.ahead.at < FIELDS_FRESH_MS) return;
    const carried = useMyGitHubLogin(this.env);
    const fields = this.readFields(carried);
    fields.catch(() => {});
    this.ahead = { at: now, carried, fields };
  }

  /**
   * `startFields` without holding the bridge still: the read `warm` began when it is fresh, else a new one. The
   * setting is read again now: a login turned off since the chat opened is not carried, whatever was read ahead.
   * A login changed on this computer since (`gh auth switch`, a new token) reaches the thread with its next
   * prompt (`refresh`), as it does for any change made after a start.
   */
  startFieldsSoon(now = Date.now()): Promise<GithubThreadOptions> {
    const ahead = this.ahead;
    this.ahead = undefined;
    const carried = useMyGitHubLogin(this.env);
    return ahead && ahead.carried === carried && now - ahead.at < FIELDS_FRESH_MS ? ahead.fields.catch(() => this.readFields(carried)) : this.readFields(carried);
  }

  /** After the thread started with `fields`: remember what it has. */
  started(threadId: string, fields: GithubThreadOptions) {
    const a = fields.github?.accounts;
    this.sent.set(threadId, a?.length ? accountsPrint(a) : fields.github?.token ? fingerprint(fields.github.token) : "");
    this.sentIdentity.set(threadId, identityPrint(fields.github?.identity));
    const mark = a?.length ? ghAccountsMark(this.env) : undefined;
    if (mark) this.compared.set(threadId, { at: Date.now(), mark });
  }

  private body(accounts: GithubAccount[]) {
    const token = activeToken(accounts);
    const identity = gitIdentity(this.env);
    return { ...(token ? { token } : {}), accounts, ...(identity ? { identity } : {}) };
  }

  /** The identity alone, when it changed here or this process has not sent it (a login is not needed for it). */
  private async refreshIdentity(threadId: string): Promise<void> {
    const identity = await gitIdentitySoon(this.env);
    if (!identity || this.sentIdentity.get(threadId) === identityPrint(identity)) return;
    this.note(threadId, await this.client.call<GithubThreadStatus>("PUT", `/v1/github/threads/${threadId}/login`, { identity }));
    this.sentIdentity.set(threadId, identityPrint(identity));
  }

  /**
   * Before a later prompt: carry the login again when it changed here, when this process has
   * not sent it (the control plane keeps it in memory only), or forget it when the setting went off.
   */
  async refresh(threadId: string): Promise<void> {
    try {
      if (!useMyGitHubLogin(this.env)) {
        if (this.sent.get(threadId) !== "") {
          await this.client.call("DELETE", `/v1/github/threads/${threadId}/login`);
          this.sent.set(threadId, "");
        }
        await this.refreshIdentity(threadId);
        return;
      }
      // gh takes about half a second a call and this runs before every prompt: while its own file is as it was
      // when the thread's accounts were last compared, they are not read again.
      const mark = ghAccountsMark(this.env);
      const before = this.compared.get(threadId);
      if (mark && before && before.mark === mark && this.sent.has(threadId) && Date.now() - before.at < GH_UNCHANGED_MS) return await this.refreshIdentity(threadId);
      const accounts = await ghAccountsSoon(this.env);
      const same = () => mark && this.compared.set(threadId, { at: Date.now(), mark });
      if (!accounts || this.sent.get(threadId) === accountsPrint(accounts)) {
        if (accounts) same();
        return await this.refreshIdentity(threadId);
      }
      const identity = await gitIdentitySoon(this.env);
      const token = activeToken(accounts);
      const body = { ...(token ? { token } : {}), accounts, ...(identity ? { identity } : {}) };
      this.note(threadId, await this.client.call<GithubThreadStatus>("PUT", `/v1/github/threads/${threadId}/login`, body));
      this.sent.set(threadId, accountsPrint(accounts));
      this.sentIdentity.set(threadId, identityPrint(body.identity));
      same();
    } catch (e) {
      // GitHub is not what the prompt waits for: a control plane without the feature, or a refused token, says so in `status`.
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

  /** Carry this computer's login now, whatever was sent before (the card's "use my GitHub login"). */
  async carry(threadId: string): Promise<GithubMeta> {
    if (!useMyGitHubLogin(this.env)) throw new Error(`${GITHUB_LOGIN_SETTING} is off in cmux Settings`);
    const accounts = ghAccounts(this.env);
    if (!accounts) throw new Error("this computer has no GitHub login (run `gh auth login`)");
    const m = this.note(threadId, await this.client.call<GithubThreadStatus>("PUT", `/v1/github/threads/${threadId}/login`, this.body(accounts)));
    this.sent.set(threadId, accountsPrint(accounts));
    return m;
  }

  async forget(threadId: string): Promise<GithubMeta> {
    this.sent.set(threadId, "");
    return this.note(threadId, await this.client.call<GithubThreadStatus>("DELETE", `/v1/github/threads/${threadId}/login`));
  }

  /** The last status read for a thread, for the chat's `_meta`. */
  last(threadId: string | undefined): GithubMeta | undefined {
    return threadId ? this.statuses.get(threadId) : undefined;
  }
}
