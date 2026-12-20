import type { AgentKind } from "@cloud-ts/protocol";
import { MODEL_CREDENTIAL_NAMES, type ModelCredentials } from "@cloud-ts/protocol/ext/model-route";

// The person's own model login, sent with a Cloud start.
//
// The first Cloud carries it from the Mac: the app reads the chat's connection from this computer's agent daemon
// (`_acpmux/connections/credential {id, model}` -> `{family, kind, env, expires_at}`, the person's Keychain) and
// sends `credentials: { env }` with the agent's start, then a fresh one before a token that expires runs out
// (cmux-tui/crates/acpmux/src/agent_credentials.rs, CloudAgentCredentialRefresher.swift). The control plane here
// takes the same shape (`CreateThreadModelFields.credentials`, `PUT /v1/model-route/threads/:id/credentials`),
// keeps it in memory for the thread and never sends it to the machine.
//
// Where the login comes from, first that answers:
//   - the daemon, over the pipe it started this bridge on: it answers its own bundled bridge only
//     (hub/permissions.rs), which is what lets a chat started in the app carry the login with no command to run;
//   - a command (CMUX_CLOUD_V2_CREDENTIALS_COMMAND, a JSON argv) that prints the daemon's reply shape or
//     `{env: {NAME: value}, expires_at?}`: a script, a test, a computer with no daemon;
//   - this process's own environment (a `CLAUDE_CODE_OAUTH_TOKEN`, `ANTHROPIC_API_KEY`, `OPENAI_API_KEY` the
//     caller already runs on): the CLI only, since an agent that starts a Cloud chat has no pipe to the daemon.
//
// A value is never logged, never written to disk and never part of an error: only names are said. Nothing is sent
// to a control plane that is not https or this computer.

export type ModelLogin = ModelCredentials & {
  /** The connection it was read from, when a daemon named one: said in logs, never sent. */
  connection?: string;
};

/** `key` names the chat that asks (the daemon answers a request on a chat of its own). */
export type ModelLoginSource = (agent: AgentKind, model?: string, key?: string) => Promise<ModelLogin | undefined>;

/** The daemon's connection family for an agent: the two the control plane routes a model for. */
const FAMILY: Partial<Record<AgentKind, string>> = { claude: "claude", codex: "codex" };
/** The names an agent's family runs on. */
const NAMES: Record<string, readonly string[]> = {
  claude: ["CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_API_KEY"],
  codex: ["CMUX_CHATGPT_ACCESS_TOKEN", "OPENAI_API_KEY"],
};

type Json = Record<string, unknown>;
const obj = (v: unknown): Json | undefined => (v && typeof v === "object" && !Array.isArray(v) ? (v as Json) : undefined);

/** Whether a login may go to `baseUrl`: https, or this computer. */
export function loginMayGoTo(baseUrl: string): boolean {
  try {
    const u = new URL(baseUrl);
    if (u.protocol === "https:") return true;
    return u.protocol === "http:" && ["127.0.0.1", "localhost", "[::1]", "::1"].includes(u.hostname);
  } catch {
    return false;
  }
}

/** The ChatGPT account a ChatGPT access token names, from its unverified claims (agent_credentials.rs `token_account`). */
export function chatgptAccount(jwt: string): string | undefined {
  try {
    const part = jwt.split(".")[1];
    if (!part) return undefined;
    const claims = JSON.parse(Buffer.from(part, "base64url").toString("utf8")) as Json;
    const id = obj(claims["https://api.openai.com/auth"])?.chatgpt_account_id;
    return typeof id === "string" && /^[A-Za-z0-9-]{1,128}$/.test(id) ? id : undefined;
  } catch {
    return undefined;
  }
}

/**
 * A daemon's or a command's answer as the control plane takes it: only the names it accepts, only what serves
 * `agent`. A connection with an endpoint of its own (a custom base URL) is not one the model route can serve:
 * nothing is sent for it. `expires_at` is in seconds, as the daemon says it.
 */
export function loginOf(agent: AgentKind, reply: unknown): ModelLogin | undefined {
  const r = obj(reply);
  const env = obj(r?.env);
  const family = FAMILY[agent];
  if (!r || !env || !family || r.endpoint) return undefined;
  const out: Record<string, string> = {};
  for (const name of NAMES[family]!) {
    const v = env[name];
    if (typeof v === "string" && v && (MODEL_CREDENTIAL_NAMES as readonly string[]).includes(name)) out[name] = v;
  }
  if (!Object.keys(out).length) return undefined;
  const chatgpt = out.CMUX_CHATGPT_ACCESS_TOKEN;
  if (chatgpt) {
    const account = typeof env.CMUX_CHATGPT_ACCOUNT_ID === "string" && env.CMUX_CHATGPT_ACCOUNT_ID ? env.CMUX_CHATGPT_ACCOUNT_ID : chatgptAccount(chatgpt);
    if (account) out.CMUX_CHATGPT_ACCOUNT_ID = account;
  }
  const seconds = typeof r.expires_at === "number" && r.expires_at > 0 ? r.expires_at : undefined;
  return { env: out, ...(seconds ? { expiresAt: seconds * 1000 } : {}) };
}

type Connection = { id?: unknown; families?: unknown; enabled?: unknown; signed_in?: unknown; serves_cloud?: unknown; default_for?: unknown };

/**
 * The connection a Cloud chat on `family` starts on, of the daemon's ordered list: one that is on, signed in and
 * serves Cloud; the family's default when it is one of them, else the first.
 */
export function pickConnection(connections: unknown, family: string): string | undefined {
  const rows = (Array.isArray(connections) ? connections : []) as Connection[];
  const has = (list: unknown, v: string) => Array.isArray(list) && list.includes(v);
  const usable = rows.filter((c) => typeof c.id === "string" && c.id && c.enabled !== false && c.signed_in !== false && c.serves_cloud === true && has(c.families, family));
  return ((usable.find((c) => has(c.default_for, family)) ?? usable[0])?.id as string | undefined) ?? undefined;
}

/**
 * Why the daemon's list gave no login for `family`, for the debug log: ids and flags, never a value. A CLI
 * login (`claude-login`, `codex-login`) is signed in and still does not serve Cloud: the chat then starts
 * without one and the backend answers with its own setup refusal.
 */
export function noCloudConnection(connections: unknown, family: string): string {
  const rows = (Array.isArray(connections) ? connections : []) as Connection[];
  const mine = rows.filter((c) => typeof c.id === "string" && Array.isArray(c.families) && c.families.includes(family));
  const say = mine.map((c) => `${String(c.id).slice(0, 64)}${c.enabled === false ? " off" : c.signed_in === false ? " signed out" : c.serves_cloud === true ? "" : " does not serve Cloud"}`);
  return `model login: the daemon listed ${rows.length} connection(s), none serves Cloud for ${family}${say.length ? ` (${say.slice(0, 8).join("; ")})` : ""}`;
}

/** The daemon, asked over the bridge's own pipe: `ask` sends one request and answers its result. */
export function daemonLogin(ask: (method: string, params: Json) => Promise<unknown>, log: (line: string) => void = () => {}): ModelLoginSource {
  return async (agent, model, key) => {
    const on = key ? { sessionId: key } : {};
    const family = FAMILY[agent];
    if (!family) return undefined;
    const connections = obj(await ask("_acpmux/connections", { ...on }))?.connections;
    const id = pickConnection(connections, family);
    if (!id) {
      log(noCloudConnection(connections, family));
      return undefined;
    }
    const login = loginOf(agent, await ask("_acpmux/connections/credential", { ...on, id, ...(model ? { model } : {}) }));
    return login ? { ...login, connection: id } : undefined;
  };
}

/** A command's argv from its setting: a JSON array of strings (as the token command, auth.ts). */
export function credentialsCommand(text: string | undefined): string[] | undefined {
  if (!text) return undefined;
  try {
    const v: unknown = JSON.parse(text);
    return Array.isArray(v) && v.length > 0 && v.every((x) => typeof x === "string" && x) ? (v as string[]) : undefined;
  } catch {
    return undefined;
  }
}

export type RunCommand = (argv: string[], env: Record<string, string>) => Promise<string | undefined>;

const runCommand: RunCommand = async (argv, env) => {
  try {
    const p = Bun.spawn(argv, { stdin: "ignore", stdout: "pipe", stderr: "ignore", env: { ...process.env, ...env } });
    const timer = setTimeout(() => p.kill(), 15_000);
    const out = await new Response(p.stdout).text();
    const code = await p.exited;
    clearTimeout(timer);
    return code === 0 ? out : undefined;
  } catch {
    return undefined;
  }
};

/** A command that prints the login as JSON; it is told the agent and model (CMUX_CLOUD_V2_AGENT, CMUX_CLOUD_V2_MODEL). */
export function commandLogin(argv: string[], run: RunCommand = runCommand): ModelLoginSource {
  return async (agent, model) => {
    const out = (await run(argv, { CMUX_CLOUD_V2_AGENT: agent, ...(model ? { CMUX_CLOUD_V2_MODEL: model } : {}) }))?.trim();
    if (!out?.startsWith("{")) return undefined;
    try {
      return loginOf(agent, JSON.parse(out));
    } catch {
      return undefined;
    }
  };
}

/** The login this process itself runs on, from its environment: the agent's own names only. */
export function envLogin(env: Record<string, string | undefined>): ModelLoginSource {
  return async (agent) => {
    const family = FAMILY[agent];
    if (!family) return undefined;
    // One name, the first set: a login token before a key, as the agent itself prefers.
    const name = NAMES[family]!.find((n) => n !== "CMUX_CHATGPT_ACCESS_TOKEN" && env[n]);
    return name ? loginOf(agent, { env: { [name]: env[name] } }) : undefined;
  };
}

/** The first source that answers; one that throws (no daemon, a refusal) is passed over. */
export function firstLogin(sources: ModelLoginSource[], log: (line: string) => void = () => {}): ModelLoginSource {
  return async (agent, model, key) => {
    for (const source of sources) {
      try {
        const login = await source(agent, model, key);
        if (login) return login;
      } catch (e) {
        // A refusal's words name a connection at most, never a value.
        log(`model login: a source gave none (${(e as Error).message.slice(0, 160)})`);
      }
    }
    return undefined;
  };
}

/** A fresh login is read this long before the one a thread holds runs out, at the latest (the app's `lead`). */
const LEAD_MS = 600_000;

type Held = { threadId?: string; agent: AgentKind; model?: string; connection?: string; expiresAt?: number; since: number; timer?: ReturnType<typeof setTimeout> };

/**
 * The logins of this bridge's chats: read for a start, sent again before a later prompt (a control plane that
 * restarted keeps none), and replaced before one that expires runs out. Holds no value: each send reads again.
 */
export class ModelLogins {
  private readonly held = new Map<string, Held>();
  private closed = false;

  constructor(
    private readonly d: {
      source: ModelLoginSource;
      /** Sends a thread's login to the control plane. */
      put: (threadId: string, credentials: ModelCredentials) => Promise<unknown>;
      baseUrl: string;
      log?: (line: string) => void;
      now?: () => number;
      /** How long one read may take. */
      waitMs?: number;
      /**
       * Whether `model` is one the person's cmux plan includes for `agent`. A chat picked onto one runs on the plan:
       * the person's own login is not read or sent for it (it stays where it is, untouched), so the control plane
       * never pins the chat to it.
       */
      included?: (agent: AgentKind, model: string) => Promise<boolean>;
      /**
       * Optional Cloud v3 singleflight OAuth refresh coordinator (`POST /v1/cloud-v3/oauth/refresh-singleflight`).
       * Called during expiring-token refreshes when `runtimes.workspace.enabled` is active; returns refreshed
       * credentials or undefined to fall back to the ordinary source read.
       */
      refreshSingleflight?: (req: {
        agent: AgentKind;
        model?: string;
        threadId?: string;
        connection?: string;
        expiresAt?: number;
      }) => Promise<ModelLogin | undefined>;
    },
  ) {}

  private now(): number {
    return (this.d.now ?? Date.now)();
  }

  private async read(key: string, agent: AgentKind, model: string | undefined): Promise<ModelLogin | undefined> {
    if (this.closed || !loginMayGoTo(this.d.baseUrl)) return undefined;
    if (model && this.d.included && (await this.d.included(agent, model).catch(() => false))) {
      this.d.log?.(`model login: not sent (${model.slice(0, 80)} is a model the plan includes)`);
      return undefined;
    }
    try {
      // A source that never answers (a daemon mid-restart) must not hold a start: the chat goes on without.
      let timer: ReturnType<typeof setTimeout> | undefined;
      const late = new Promise<undefined>((resolve) => {
        timer = setTimeout(() => resolve(undefined), this.d.waitMs ?? 10_000);
      });
      try {
        return await Promise.race([this.d.source(agent, model, key), late]);
      } finally {
        if (timer) clearTimeout(timer);
      }
    } catch (e) {
      this.d.log?.(`model login: not read (${(e as Error).message.slice(0, 160)})`);
      return undefined;
    }
  }

  /** The login to send with `key`'s start, or none: the chat then runs on what its machine has. */
  async forStart(key: string, agent: AgentKind, model?: string): Promise<ModelCredentials | undefined> {
    const login = await this.read(key, agent, model);
    if (!login) return undefined;
    this.d.log?.(`model login: sent with the start (${Object.keys(login.env).join(", ")}${login.connection ? `, connection ${login.connection}` : ""})`);
    this.hold(key, { agent, model, connection: login.connection, expiresAt: login.expiresAt, since: this.now() });
    return { env: login.env, ...(login.expiresAt ? { expiresAt: login.expiresAt } : {}) };
  }

  /** `key`'s chat is `threadId` from here on: a login that expires is kept fresh on it. */
  started(key: string, threadId: string) {
    const h = this.held.get(key);
    if (!h) return;
    h.threadId = threadId;
    this.schedule(key, h);
  }

  /** Sends `threadId` its login again, before a prompt: whether one was sent. Never throws. */
  async deliver(key: string, threadId: string, agent: AgentKind, model?: string): Promise<boolean> {
    const login = await this.read(key, agent, model);
    if (!login) return false;
    try {
      await this.d.put(threadId, { env: login.env, ...(login.expiresAt ? { expiresAt: login.expiresAt } : {}) });
    } catch (e) {
      // A control plane without the model route, or a thread it no longer has: the prompt says what is wrong.
      this.d.log?.(`model login: not delivered to ${threadId} (${(e as Error).message.slice(0, 160)})`);
      return false;
    }
    this.hold(key, { threadId, agent, model, connection: login.connection, expiresAt: login.expiresAt, since: this.now() });
    return true;
  }

  private hold(key: string, h: Held) {
    const before = this.held.get(key);
    if (before?.timer) clearTimeout(before.timer);
    const next = { ...h, threadId: h.threadId ?? before?.threadId };
    this.held.set(key, next);
    this.schedule(key, next);
  }

  /** When a fresh login is read: half the life it was sent with spent, and `LEAD_MS` before it ends at the latest. */
  private schedule(key: string, h: Held) {
    if (h.timer) clearTimeout(h.timer);
    h.timer = undefined;
    if (this.closed || !h.threadId || !h.expiresAt) return;
    const due = h.expiresAt - Math.max(LEAD_MS, (h.expiresAt - h.since) / 2);
    h.timer = setTimeout(() => void this.refresh(key), Math.max(due - this.now(), 30_000));
    (h.timer as { unref?: () => void }).unref?.();
  }

  /** Refreshes `key`'s expiring login on its thread (using Cloud v3 singleflight when configured). */
  async refresh(key: string): Promise<boolean> {
    const h = this.held.get(key);
    if (!h?.threadId || this.closed) return false;
    let sent = false;
    if (this.d.refreshSingleflight && loginMayGoTo(this.d.baseUrl)) {
      try {
        const coordinated = await this.d.refreshSingleflight({
          agent: h.agent,
          model: h.model,
          threadId: h.threadId,
          connection: h.connection,
          expiresAt: h.expiresAt,
        });
        if (coordinated && Object.keys(coordinated.env).length > 0) {
          await this.d.put(h.threadId, {
            env: coordinated.env,
            ...(coordinated.expiresAt ? { expiresAt: coordinated.expiresAt } : {}),
          });
          this.hold(key, {
            threadId: h.threadId,
            agent: h.agent,
            model: h.model,
            connection: coordinated.connection ?? h.connection,
            expiresAt: coordinated.expiresAt,
            since: this.now(),
          });
          sent = true;
        }
      } catch (e) {
        this.d.log?.(`model login: singleflight refresh fallback (${(e as Error).message.slice(0, 160)})`);
      }
    }
    if (!sent) {
      sent = await this.deliver(key, h.threadId, h.agent, h.model);
    }
    // Not read this time (the daemon is restarting): asked again in a while, until the token has run out.
    const again = this.held.get(key);
    if (!sent && again && again.expiresAt && again.expiresAt > this.now()) {
      again.timer = setTimeout(() => void this.refresh(key), 60_000);
      (again.timer as { unref?: () => void }).unref?.();
    }
    return sent;
  }

  drop(key: string) {
    const h = this.held.get(key);
    if (h?.timer) clearTimeout(h.timer);
    this.held.delete(key);
  }

  close() {
    this.closed = true;
    for (const h of this.held.values()) if (h.timer) clearTimeout(h.timer);
    this.held.clear();
  }
}
