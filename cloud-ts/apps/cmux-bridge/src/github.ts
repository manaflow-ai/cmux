import { existsSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import type { CloudClient } from "@cloud-ts/client";
import type {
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

/** The token of the active github.com account: the session's login for git. */
export const activeToken = (accounts: GithubAccount[] | undefined) =>
  (accounts?.find((a) => a.host === "github.com" && a.active) ?? accounts?.find((a) => a.host === "github.com"))?.token;

const fingerprint = (token: string) => new Bun.CryptoHasher("sha256").update(token).digest("hex").slice(0, 16);
const accountsPrint = (accounts: GithubAccount[]) =>
  fingerprint(JSON.stringify([...accounts].sort((a, b) => `${a.host}/${a.user}`.localeCompare(`${b.host}/${b.user}`))));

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

export class GithubLogin {
  /** What each thread was last sent, as a fingerprint: the token itself is never kept. */
  private readonly sent = new Map<string, string>();
  private readonly statuses = new Map<string, GithubMeta>();
  private readonly devices = new Map<string, GithubDeviceStart & { state: GithubDevicePoll["state"] }>();

  constructor(
    private readonly client: CloudClient,
    private readonly env: Env = process.env,
    private readonly log?: (line: string) => void,
  ) {}

  /** The `github` field of a thread's start: the accounts and the active token, or why none comes. */
  startFields(): GithubThreadOptions {
    if (!useMyGitHubLogin(this.env)) return { github: { login: "not_carried" } };
    const accounts = ghAccounts(this.env);
    if (!accounts) return { github: { login: "none" } };
    const token = activeToken(accounts);
    return { github: { ...(token ? { token } : {}), accounts } };
  }

  /** After the thread started with `fields`: remember what it has. */
  started(threadId: string, fields: GithubThreadOptions) {
    const a = fields.github?.accounts;
    this.sent.set(threadId, a?.length ? accountsPrint(a) : fields.github?.token ? fingerprint(fields.github.token) : "");
  }

  private body(accounts: GithubAccount[]) {
    const token = activeToken(accounts);
    return { ...(token ? { token } : {}), accounts };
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
        return;
      }
      const accounts = ghAccounts(this.env);
      if (!accounts || this.sent.get(threadId) === accountsPrint(accounts)) return;
      this.note(threadId, await this.client.call<GithubThreadStatus>("PUT", `/v1/github/threads/${threadId}/login`, this.body(accounts)));
      this.sent.set(threadId, accountsPrint(accounts));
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
