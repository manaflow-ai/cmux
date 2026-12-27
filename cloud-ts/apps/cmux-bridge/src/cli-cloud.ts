import { timing } from "./timing.ts";
import { existsSync, realpathSync, statSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { CloudClient, CloudError } from "@cloud-ts/client";
import {
  isInferenceMode,
  type AgentKind,
  newId,
  type MachineSize,
  NEW_INFERENCE_CHAT,
  type MachineInfo,
} from "@cloud-ts/protocol";
import type { Capabilities } from "@cloud-ts/protocol/ext/capabilities";
import { MODEL_LOGIN_EVENT, MODEL_ROUTE_ACCOUNT_HEADER } from "@cloud-ts/protocol/ext/model-route";
import type { InferenceRetentionChange, InferenceStatus } from "@cloud-ts/protocol/ext/model-route";
import { CREDIT_KINDS, CREDIT_PACKS, MACHINE_MINUTE_PACKS } from "@cloud-ts/protocol/ext/pricing";
import { FolderError } from "../../../packages/client/src/folder.ts";
import { MCP_PROTOCOL_VERSIONS, handleMcp } from "../../../packages/client/src/mcp.ts";
import { MoveError } from "../../../packages/client/src/move-git.ts";
import { EXIT, OpError, Ops, toOpError, TOOL_RESUME_WAIT_S } from "../../../packages/client/src/ops.ts";
import { type AccountAuth, accountAuth } from "./auth.ts";
import type { BridgeOptions } from "./bridge.ts";
import { optionsFromEnv } from "./config.ts";
import { folderStart, resumeProjections } from "./folders.ts";
import { GithubLogin, defaultMachineSize, gitIdentity } from "./github.ts";
import { Prewarmer } from "./prewarm.ts";
import { type ModelLoginSource, carriesHistory, commandLogin, envLogin, firstLogin, isParticleModel, loginMayGoTo, sharedDefault } from "./model-login.ts";
import { MoveRegistry, movePaths } from "./moves.ts";

// Cloud v2 without the app's window: the commands an agent or a Chief runs to start a chat on a
// machine, talk to it, run a command there and put the machine away, and the same operations as
// MCP tools. One table (`CLOUD_OPS`) is both: a command's flags are its tool's arguments.
//
//   cmux-cloud-v2-bridge cloud <command> [--flag value ...] [--json]
//   cmux-cloud-v2-bridge mcp [--all]
//
// Signing in, the backend and the team are the bridge's own (config.ts, auth.ts): the same
// environment, the same token command, the same headers. Nothing here keeps a config of its own.

type Env = Record<string, string | undefined>;
type Json = Record<string, unknown>;
type Prop = { type: "string" | "integer" | "boolean" | "array"; description: string; enum?: string[]; flags?: string[]; items?: { type: "string" } };

export type CloudContext = {
  ops: Ops;
  client: CloudClient;
  opts: BridgeOptions;
  env: Env;
  auth: AccountAuth;
  /** `--no-model-login` on this command: no login is sent, at the start or when the backend asks again. */
  noModelLogin?: boolean;
  /** Set once this command handed the account's token to the model route: each fresh token follows (handAccount). */
  handsAccount?: boolean;
  /** Lines the work says on the way (a folder's packing, a projection): stderr for the CLI, nothing for MCP. */
  log: (line: string) => void;
};

export type CloudOp = {
  /** The MCP tool's name. */
  tool: string;
  /** The command's words after `cloud`; the first is canonical, the rest are other spellings (cmux's v1 verbs). */
  cli: string[][];
  summary: string;
  props: Record<string, Prop>;
  required?: string[];
  /** Arguments bare words fill, in order. */
  positional?: string[];
  /** The array argument that takes every word after `--`. */
  rest?: string;
  kind: "read" | "write" | "destroy";
  /** `asTool`: an agent called it as an MCP tool, and may give up on the call after a minute. */
  run: (c: CloudContext, a: Json, asTool?: boolean) => Promise<Json>;
};

const s = (description: string, extra: Partial<Prop> = {}): Prop => ({ type: "string", description, ...extra });
const n = (description: string, extra: Partial<Prop> = {}): Prop => ({ type: "integer", description, ...extra });
const b = (description: string, extra: Partial<Prop> = {}): Prop => ({ type: "boolean", description, ...extra });

const chat = s("The chat: thread_id (th_…) or session_id, as start-chat answered it.", { flags: ["thread", "id"] });
const machine = s("The machine: its id (m_…), a unique id prefix, or its name.", { flags: ["id"] });
const wait = b("Wait for the agent's reply and answer it (`reply`, `state`).");
const timeout = n("With wait: the longest to wait, in seconds (default 900). A wait that runs out answers timed_out: true and exit 3.");

const str = (a: Json, k: string) => (typeof a[k] === "string" && a[k] ? (a[k] as string) : undefined);

/** Doctor's lines for the plan's machine cap: how many are held, the cap, and whether a start is at it. Empty: no cap known. */
export function machineRoom(plan: Capabilities["plan"]): { machines?: { held: number; max: number }; at_machine_limit?: boolean } {
  const m = plan.machines;
  return m ? { machines: { held: m.held, max: m.max }, at_machine_limit: m.held >= m.max } : {};
}

/** Whether a start of `size` would be let in now; a backend with no plans lets everything in. */
async function admit(c: CloudContext, body: Json) {
  try {
    await c.client.call("POST", "/v1/plan/admit", body);
  } catch (e) {
    if (e instanceof CloudError && e.noRoute) return;
    throw toOpError(e, "start");
  }
}

/**
 * The model login a command sends for a chat: what CMUX_CLOUD_V2_CREDENTIALS_COMMAND prints, else the login this
 * process itself runs on (model-login.ts). A command has no pipe to cmux's agent daemon, which is where a chat
 * started in the app gets the person's connection. Names only are ever said.
 */
function modelLogin(c: CloudContext): ModelLoginSource {
  if (!loginMayGoTo(c.opts.baseUrl)) return async () => undefined;
  return firstLogin([...(c.opts.credentialsCommand ? [commandLogin(c.opts.credentialsCommand)] : []), envLogin(c.env)], c.log);
}

/** Sends a chat its model login (again): a backend that restarted holds none for it. Never throws. */
async function putLogin(c: CloudContext, chat: string): Promise<void> {
  if (c.noModelLogin) return;
  try {
    const t = await c.ops.thread(chat);
    // A pinned included route never uses a person's BYO credential, including when this
    // CLI is a fresh process after the control plane restarted.
    if (t.inferenceMode !== undefined || isParticleModel(t.agent, t.model ?? undefined)) return;
    const login = await modelLogin(c)(t.agent, t.model ?? undefined);
    if (login) await c.client.call("PUT", `/v1/model-route/threads/${t.id}/credentials`, { env: login.env, ...(login.expiresAt ? { expiresAt: login.expiresAt } : {}) });
  } catch {
    // No such chat, or a backend without the model route: the command itself says what is wrong.
  }
}

/** Hands one account token to the model route. Never throws: a backend without included models has no such route. */
async function putAccount(c: CloudContext, token: string): Promise<void> {
  await c.client.call("PUT", "/v1/model-route/account", undefined, { [MODEL_ROUTE_ACCOUNT_HEADER]: token }).catch(() => undefined);
}

/**
 * The cmux account's token goes to the model route before a chat's start or prompt, as it does from the app's bridge
 * (`account.token`): a chat with no model login of its own runs on the models the person's plan includes, and the
 * router takes those calls only as the person. Only a token minted as the account, never a fixed one.
 */
async function handAccount(c: CloudContext): Promise<void> {
  if (!c.auth.byCommand) return;
  await c.auth.ready(5_000);
  c.handsAccount = true;
  if (c.opts.token) await putAccount(c, c.opts.token);
}

/**
 * A follow-up prompt, to the thread the chat is on now when it moved here from this computer. The chat's model login
 * goes first, since a backend that restarted holds none for it.
 */
async function send(c: CloudContext, a: Json): Promise<Json> {
  const thread = new MoveRegistry(movePaths(c.opts.statePath).registry).threadOf(a.chat as string);
  if (a.model_login === false) c.noModelLogin = true;
  await Promise.all([putLogin(c, thread), handAccount(c)]);
  return c.ops.chatSend({ thread, text: a.prompt as string, steer: a.steer === true, wait: a.wait === true, timeout_s: a.timeout as number | undefined });
}

/** Resolve a fresh chat while the account's selection is known. The control plane cannot infer sharing
 * later from an unmarked thread, which could have been created on a different privacy setting. */
async function startOffer(c: CloudContext, agent: AgentKind, model: string | undefined, prompt: string) {
  if (agent !== "claude" || (model && !model.includes("/"))) return;
  const status = await asAccount<InferenceStatus>(c, "GET", "/v1/model-route/inference").catch(() => undefined);
  const offer = status?.state === "included" && Array.isArray(status.offer)
    ? status.offer.find((o) => o.agent === agent && (model ? o.model === model : o.preselect === "no_login"))
    : undefined;
  if (!offer || status?.state !== "included" || !isInferenceMode(offer.inference_mode)) {
    // A failed catalog read must not turn an explicit Particle selection into a request on a personal login.
    if (isParticleModel(agent, model))
      throw new OpError("inference.unavailable", "This model is unavailable. Check cmux cloud inference status before starting a chat.", EXIT.unavailable);
    return;
  }
  if (offer.credits_required) {
    if (!model) return;
    throw new OpError("inference.credits_required", "This model requires prepaid credits. Choose --inference-mode zdr to use them.", EXIT.usage);
  }
  if (offer.inference_mode === "free") {
    if (carriesHistory(prompt)) throw new OpError("inference.new_chat", NEW_INFERENCE_CHAT, EXIT.usage);
    if (status.retention?.active !== true)
      throw new OpError("inference.consent_needed", "Check your team's sharing setting and review cmux cloud inference consent before starting a shared-data chat.");
    if (!model && !sharedDefault(status, offer)) return;
  } else if (offer.inference_mode === "zdr" && !model) return; // A paid default stays on the plan-only route.
  return offer;
}

// Recheck by id after preparing the start. A name or prefix may now belong to another machine.
// A thread can be accepted before placement finishes, so a missing machine must fail before submission.
async function selectedMachine(c: CloudContext, id: string): Promise<MachineInfo> {
  const reply = await c.client.call<{ machine: MachineInfo }>("GET", `/v1/machines/${encodeURIComponent(id)}`).catch((e) => {
    if (e instanceof CloudError && !e.refusal && !e.noRoute && (e.status === 404 || e.status === 410)) return undefined;
    throw e;
  });
  if (reply?.machine?.id !== id || reply.machine.state === "deleted") {
    throw new OpError("machine.not_found", `no machine ${id}`, EXIT.notFound);
  }
  return reply.machine;
}

async function startChat(c: CloudContext, a: Json): Promise<Json> {
  const folderArg = str(a, "folder");
  const repo = str(a, "repo");
  const environment = str(a, "environment");
  if (folderArg && repo) throw new OpError("usage", "--folder and --repo do not go together", EXIT.usage);
  let folderPath: string | undefined;
  if (folderArg) {
    const p = resolve(folderArg);
    if (!existsSync(p) || !statSync(p).isDirectory()) throw new OpError("folder.not_found", `no folder ${p} on this computer`, EXIT.notFound);
    folderPath = realpathSync(p);
  }
  const machineSel = str(a, "machine");
  const inferenceMode = a.inference_mode;
  if (inferenceMode !== undefined && !isInferenceMode(inferenceMode))
    throw new OpError("usage", "--inference-mode is one of free, free_zdr, zdr", EXIT.usage);
  // CLI and MCP starts carry no previous chat's verified sharing choice.
  if (inferenceMode === "free" && carriesHistory(str(a, "prompt") ?? ""))
    throw new OpError("inference.new_chat", NEW_INFERENCE_CHAT, EXIT.usage);
  // With CMUX_CLOUD_V2_TIMING=1: where this command's own seconds go, one line per step on stderr (timing.ts).
  const t = timing(c.env);
  t.mark("cli.start");
  const size = str(a, "size") ?? defaultMachineSize(c.env) ?? c.opts.size;
  // Asked before anything is read or sent: a start the plan refuses brings no folder and makes no thread.
  // What this computer reads for the start (its `gh` login, its git name: a second or two of `gh` and `git`) is read
  // while the plan is asked, not after it: nothing of it is sent before the plan says yes.
  const github = a.github_login !== false ? t.span("cli.github_login", () => new GithubLogin(c.client, c.env, c.log).startFieldsSoon()) : undefined;
  github?.catch(() => {});
  const machineId = await t.span("cli.admit", async () => {
    const picked = machineSel ? await c.ops.machine(machineSel) : undefined;
    await admit(c, picked ? { machineId: picked.id } : { size });
    return picked?.id;
  });

  const extra: Json = { clientRef: newId("cli") };
  // This computer's GitHub login rides to the machine as it does from the composer (`gh auth status` works there).
  if (github) Object.assign(extra, await github);
  else {
    // The login stays here; who the commits are by still goes (it is no secret).
    const identity = gitIdentity(c.env);
    Object.assign(extra, { github: { login: "not_carried", ...(identity ? { identity } : {}) } });
  }
  // An environment by id or name where this backend lists them; a backend that does not takes the id as given.
  let envSel = environment;
  if (environment) {
    try {
      extra.environmentId = (await c.ops.environmentGet({ environment })).environment_id ?? environment;
    } catch (e) {
      if (!(e instanceof OpError) || e.code !== "server.unavailable") throw e;
      extra.environmentId = environment;
    }
    envSel = undefined;
    if (str(a, "ref") && !repo) extra.repo = { ref: str(a, "ref") };
  }
  // The model login rides with the start as it does from the composer: the chat answers where no team route does.
  // Ops.chatStart also accepts --agent <agent>/<model>. Resolve it before choosing a credential.
  const spec = str(a, "agent") ?? c.opts.agent;
  const slash = spec.indexOf("/");
  const agent = (slash < 0 ? spec : spec.slice(0, slash)) as AgentKind;
  const model = str(a, "model") ?? (slash < 0 ? undefined : spec.slice(slash + 1));
  if (a.model_login === false) c.noModelLogin = true;
  // A named included model takes priority over a personal login. An unnamed chat uses that
  // login first and considers the account's free default only when it has no login of its own.
  const offered = () => startOffer(c, agent, model, str(a, "prompt") ?? "");
  let offer = model && inferenceMode === undefined ? await offered() : undefined;
  const login = a.model_login !== false && inferenceMode === undefined && !offer ? await t.span("cli.model_login", () => modelLogin(c)(agent, model)) : undefined;
  if (!login && !model && inferenceMode === undefined) offer = await offered();
  if (login) extra.credentials = { env: login.env, ...(login.expiresAt ? { expiresAt: login.expiresAt } : {}) };
  const selected = inferenceMode ?? offer?.inference_mode;
  if (selected) extra.inferenceMode = selected;
  // With no login of its own the chat runs on the plan's included models, which are called as the person.
  await handAccount(c);
  let folder: Awaited<ReturnType<typeof folderStart>> | undefined;
  const said: string[] = [];
  if (folderPath) {
    try {
      const path = folderPath;
      folder = await t.span("cli.folder_prepare", () =>
        folderStart(
          c.client,
          path,
          (l) => {
            said.push(l);
            c.log(l);
          },
          { statePath: c.opts.statePath, env: c.env },
        ),
      );
    } catch (e) {
      if (e instanceof FolderError || e instanceof MoveError) throw new OpError(`folder.${e.code}`, e.message, EXIT.failed);
      throw e;
    }
    extra.folder = folder.field;
  }
  let machine: MachineInfo | undefined;
  if (machineId) {
    try {
      machine = await selectedMachine(c, machineId);
    } catch (e) {
      folder?.discard();
      throw e;
    }
    extra.machineId = machine.id;
  }
  let sent: Promise<void> | undefined;
  const tStart = performance.now();
  const out = await c.ops.chatStart({
    prompt: str(a, "prompt"),
    agent,
    model: model ?? offer?.model,
    effort: str(a, "effort"),
    // Nobody sits at a permission card of a chat started here: the agent acts on its own unless told otherwise.
    mode: str(a, "mode") === "default" ? undefined : (str(a, "mode") ?? "bypassPermissions"),
    repo,
    ref: repo ? str(a, "ref") : undefined,
    environment: envSel,
    size: machine ? undefined : size,
    title: str(a, "title"),
    wait: a.wait === true,
    timeout_s: typeof a.timeout === "number" ? a.timeout : undefined,
    extra,
    onCreated: () => {
      t.mark(`cli.thread_made.${Math.round(performance.now() - tStart)}ms`);
      const made = folder?.send();
      sent = made && t.span("cli.folder_sent", () => made);
    },
  });
  if (machine?.name) out.machine_name = machine.name;
  t.mark(`cli.${a.wait === true ? "reply" : "started"}.${Math.round(performance.now() - tStart)}ms`);
  await sent;
  // What the start could not do and went on without (an environment's secrets the vault would not grant, say): the
  // chat's own start steps say it, and a caller that reads only this answer is told too.
  if (a.wait === true && typeof out.thread_id === "string") {
    const notes = startNotes(out.thread_id, await c.client.events(out.thread_id).catch(() => []));
    if (notes.length) {
      out.notes = notes;
      for (const n of notes) c.log(`note: ${n.title}: ${n.detail}`);
    }
  }
  // Which names went with the start, never a value.
  if (login) out.model_login = Object.keys(login.env);
  if (folder && folderPath) {
    const projected = folder.field.projected === true;
    // With wait, the machine has said how it mounted a projected folder (`transport`: 9p or nfs4); without, `cloud status` says it once it has.
    const there = out.folder && typeof out.folder === "object" ? (out.folder as { transport?: string | null }) : undefined;
    out.folder = {
      path: folderPath,
      name: folder.field.name,
      mode: projected ? "projected" : "copied",
      ...(projected ? { transport: there?.transport ?? null } : {}),
      ...(said.length ? { detail: said.at(-1) } : {}),
      // A projected folder is read from this computer as the machine goes: only while a bridge (or `cloud serve`) runs here.
      ...(projected ? { served_while: "a cmux Cloud v2 bridge or `cloud serve` runs on this computer" } : {}),
    };
  }
  return out;
}

/**
 * The start's own steps that failed while the chat went on, in their words: the control plane writes them as tool
 * rows named after the thread (`env-<thread>`, `repo-<thread>`), which no agent's tool call is.
 */
export function startNotes(threadId: string, events: readonly { ev: { t: string; id?: string; title?: string; status?: string; detail?: string } }[]): { title: string; detail: string }[] {
  const last = new Map<string, { title: string; detail: string } | null>();
  for (const { ev } of events) {
    if (ev.t !== "tool" || typeof ev.id !== "string" || !ev.id.endsWith(threadId)) continue;
    last.set(ev.id, ev.status === "failed" && ev.detail ? { title: ev.title ?? "", detail: ev.detail } : null);
  }
  return [...last.values()].filter((n) => n !== null);
}

async function doctor(c: CloudContext, a: Json): Promise<Json> {
  const url = c.opts.baseUrl;
  const out: Json = {
    ok: false,
    backend_url: url,
    build_space: c.opts.space ?? null,
    auth: c.opts.token ? "token" : c.opts.tokenCommand ? "command" : "none",
    reachable: false,
    signed_in: false,
    user_id: null,
    team_id: null,
    team_sent: c.opts.team ?? null,
    plan: null,
    admitted: null,
  };
  const fail = (code: string, error: string, exit: number) => ({ ...out, code, error, exit });
  try {
    const r = await fetch(`${url}/v1/health`, { signal: AbortSignal.timeout(10_000) });
    out.reachable = r.ok;
    if (!r.ok) return fail("server.unreachable", `the backend answered ${r.status} to /v1/health`, EXIT.unreachable);
  } catch (e) {
    return fail("server.unreachable", `cannot reach ${url}: ${(e as Error).message}`, EXIT.unreachable);
  }
  try {
    const me = await c.ops.whoami();
    Object.assign(out, { signed_in: me.signed_in, user_id: me.user_id, team_id: me.team_id, ...(me.team_name ? { team_name: me.team_name } : {}), ...(me.email ? { email: me.email } : {}) });
    out.team_sent = c.opts.team ?? null;
    if (!me.signed_in) return fail("auth.required", c.auth.byCommand && c.auth.signedOut ? "cmux is signed out: the token command gave no token" : "the backend took no account for this token", EXIT.auth);
  } catch (e) {
    const r = refusalOf(e, "account");
    out.team_sent = c.opts.team ?? null;
    return fail(r.code, c.auth.byCommand && c.auth.signedOut ? "cmux is signed out: the token command gave no token" : r.error, r.exit);
  }
  const size = str(a, "size") ?? defaultMachineSize(c.env) ?? c.opts.size;
  try {
    const plan = await c.client.call<{ enforced?: boolean; planId?: string | null }>("GET", "/v1/plan");
    out.plan = plan.enforced === false ? "not enforced" : (plan.planId ?? null);
  } catch (e) {
    if (!(e instanceof CloudError && e.noRoute)) out.plan = "unknown";
    else out.plan = "no plans on this backend";
  }
  // What the backend offers this person, as the backend says it: nothing here carries a table of sizes or limits.
  try {
    const caps = await c.client.call<Capabilities>("GET", "/v1/capabilities");
    out.capabilities = {
      sizes: caps.sizes.filter((x) => x.allowed).map((x) => x.id),
      default_size: caps.defaultSize,
      largest_size: caps.largestSize,
      agents: caps.harnesses.map((h) => h.id),
      caps: caps.caps,
      features: caps.features,
    };
    if (caps.plan.enforced) out.plan = caps.plan.planId ?? (caps.plan.cloud ? "cloud" : "no cloud machines");
    // The plan's machine cap, where the backend says it: a start at the cap is refused (`cloud_machine_limit`).
    Object.assign(out, machineRoom(caps.plan));
  } catch {
    // A backend without the route: the plan and admission lines below say what is known.
  }
  // Included models: the data tier in use and the providers of the other one (`cloud inference status` has the quotas).
  try {
    const st = await inferenceStatus(c);
    const kept = st.retained as { providers?: string[]; active?: boolean; agreed?: boolean } | null | undefined;
    out.inference = st.ok
      ? { state: st.state, tier: st.tier, retained: kept ? { providers: kept.providers ?? [], agreed: !!kept.agreed, active: !!kept.active } : null }
      : { state: "unavailable", reason: st.code };
  } catch {
    // A backend without included models says nothing of them.
  }
  try {
    await admit(c, { size });
    out.admitted = true;
    out.size = size;
  } catch (e) {
    const r = refusalOf(e, "start");
    out.admitted = false;
    out.size = size;
    return fail(r.code, r.error, r.exit);
  }
  return { ...out, ok: true, exit: EXIT.ok };
}

/**
 * One model-route call as the person. A command that signs in as the cmux account hands that same token on (the
 * model router takes only an account token, never a fixed API one); with a fixed token the control plane uses the
 * one the person's cmux app handed it, if any.
 */
async function asAccount<T>(c: CloudContext, method: string, path: string, body?: unknown): Promise<T> {
  if (c.auth.byCommand) await c.auth.ready(5_000);
  const token = c.auth.byCommand ? c.opts.token : undefined;
  try {
    return await c.client.call<T>(method, path, body, token ? { [MODEL_ROUTE_ACCOUNT_HEADER]: token } : undefined);
  } catch (e) {
    if (e instanceof CloudError && e.noRoute) throw new OpError("inference.unavailable", "this Cloud backend has no included models", EXIT.unavailable);
    throw toOpError(e, "account");
  }
}

/** `cloud inference status`: what is included, the data tier a call would use now, and how much of each quota is used. */
async function inferenceStatus(c: CloudContext): Promise<Json> {
  const st = await asAccount<InferenceStatus>(c, "GET", "/v1/model-route/inference");
  if (st.state === "unavailable") {
    const why = { not_configured: "this Cloud backend has no included models", signed_out: "sign in to cmux: included models are read as your cmux account", upstream: "the cmux model router did not answer" }[st.reason];
    return { ok: false, state: st.state, code: `inference.${st.reason}`, error: why, exit: st.reason === "signed_out" ? EXIT.auth : EXIT.unavailable };
  }
  const r = st.retention;
  const inc = st.included;
  return {
    ok: true,
    state: st.state,
    tier: st.tier,
    ...(st.default ? { default: st.default } : {}),
    offer: st.offer,
    ...(st.zdr_trial ? { zdr_trial: st.zdr_trial } : {}),
    plan: "plan" in inc ? inc.plan : null,
    // Said only where the deployment's zero data retention route runs on another kind of key for now.
    ..."zdr_key" in inc && inc.zdr_key ? { zdr_key: inc.zdr_key } : {},
    zdr: "monthly_usd" in inc ? { used_usd: inc.used_usd, monthly_usd: inc.monthly_usd, used_today_usd: inc.used_today_usd, daily_usd: inc.daily_usd, resets_at: inc.resets_at } : null,
    retained: r
      ? { available: r.available, ...(r.free ? { free: true } : {}), providers: r.providers, models: r.models.map((m) => m.id), agreed: r.consented_at !== null, agreed_at: r.consented_at, team_required: r.team_required, team_enabled: r.team_enabled, active: r.active, quota: r.quota }
      : null,
    overage: r?.overage ?? null,
    exit: EXIT.ok,
  };
}

/**
 * `cloud inference consent`: the person's own agreement to the retained tier, or its revocation. Agreeing takes
 * `--yes`: without it the command says what is agreed to and changes nothing.
 */
async function inferenceConsent(c: CloudContext, a: Json): Promise<Json> {
  const revoke = a.revoke === true;
  if (revoke && a.yes === true) throw new OpError("usage", "--yes and --revoke do not go together", EXIT.usage);
  const st = await asAccount<InferenceStatus>(c, "GET", "/v1/model-route/inference");
  const r = st.state === "unavailable" ? null : st.retention;
  if (!r?.available && !revoke) throw new OpError("inference.retention.unavailable", "Shared-data mode is unavailable for this account right now. Check your inference status and try again.", EXIT.unavailable);
  const providers = r?.providers.join(", ") || "the provider";
  if (!revoke && a.yes !== true)
    return {
      ok: false,
      code: "inference.consent.unconfirmed",
      error: `In shared-data mode, cmux and ${providers} may retain your prompts and outputs and use them to train and improve models. This applies to ${r?.models.map((m) => m.name).join(", ")}.${r?.free ? " Shared-data usage is free within your account limits." : ""} Agree with --yes or withdraw consent with --revoke.`,
      providers: r?.providers ?? [],
      exit: EXIT.usage,
    };
  const after = await asAccount<{ consented_at: number | null; active: boolean; team_required: boolean; team_enabled: boolean }>(c, "PUT", "/v1/model-route/retention", { consent: !revoke } satisfies InferenceRetentionChange);
  return { ok: true, agreed: after.consented_at !== null, agreed_at: after.consented_at, active: after.active, team_required: after.team_required, team_enabled: after.team_enabled, exit: EXIT.ok };
}

/** `cloud inference team` and `cloud inference cap`: an admin's switch for a shared team, the person's own spend cap. */
async function inferenceChange(c: CloudContext, change: InferenceRetentionChange): Promise<Json> {
  const after = await asAccount<{ team_enabled: boolean; active: boolean; overage: { cap_usd: number; default_cap_usd: number; max_cap_usd: number } }>(c, "PUT", "/v1/model-route/retention", change);
  return { ok: true, team_enabled: after.team_enabled, active: after.active, overage: after.overage, exit: EXIT.ok };
}

/** The machine a command names: by `machine`, or the one a `chat` runs on. */
async function machineOf(c: CloudContext, a: Json): Promise<{ id: string; cwd?: string }> {
  const chatSel = str(a, "chat");
  if (chatSel) {
    const t = await c.ops.thread(chatSel);
    if (!t.machineId) throw new OpError("chat.no_machine", `chat ${t.id} has no machine yet`, EXIT.notFound);
    return { id: t.machineId, cwd: t.cwd ?? undefined };
  }
  const m = str(a, "machine");
  if (!m) throw new OpError("usage", "name the machine: --chat ID or --machine ID", EXIT.usage);
  return { id: (await c.ops.machine(m)).id };
}

export const CLOUD_OPS: readonly CloudOp[] = [
  {
    tool: "cloud_doctor",
    cli: [["doctor"]],
    summary: "Whether Cloud v2 is usable from here: backend reachable, signed in, the team, the plan and whether a start would be let in. Names the backend URL and build space; never a token.",
    props: { size: s("The machine size to ask the plan about (default: the default size).", { enum: ["sm", "md", "lg", "xl", "2xl"] }) },
    kind: "read",
    run: doctor,
  },
  {
    tool: "cloud_start_chat",
    cli: [["start-chat"], ["start"]],
    summary:
      "Start a Cloud chat on a machine: on a folder of this computer (copied, or projected when the copy cannot take it), on a GitHub repository (cloned on the machine), on an environment, or on nothing. With wait, answers the agent's reply.",
    props: {
      prompt: s("The first prompt.", { flags: ["p"] }),
      folder: s("A folder of this computer to bring as the chat's working folder (absolute, or relative to where the command runs).", { flags: ["from-folder", "cwd"] }),
      repo: s("A GitHub repository to clone on the machine: OWNER/NAME, OWNER/NAME@REF or a clone URL."),
      ref: s("The branch, tag or commit of the repository (or of the environment's repository)."),
      environment: s("An environment from `cmux env`: its id or name."),
      size: s("Machine size (default: the person's default size setting, else sm).", { enum: ["sm", "md", "lg", "xl", "2xl"] }),
      agent: s("The agent (harness) to run: claude, codex, ... (default: claude)."),
      model: s("The agent's model."),
      effort: s("Reasoning effort, as the agent names it."),
      mode: s("Permission mode (default bypassPermissions: nobody answers a permission card here; `default` is the agent's own)."),
      inference_mode: s("Use free for shared data after consent, free_zdr for the private trial, or zdr for zero data retention with your plan or prepaid credits.", { enum: ["free", "free_zdr", "zdr"] }),
      machine: s("Start on this machine of yours instead of a new one: its id or name."),
      title: s("The chat's title.", { flags: ["chat-name"] }),
      github_login: b("Carry this computer's gh login to the machine (default true; --no-github-login leaves it here)."),
      model_login: b("Send the agent's model login with the start, from CMUX_CLOUD_V2_CREDENTIALS_COMMAND or this process's own environment (default true; kept in the backend's memory for the chat, never on the machine)."),
      wait,
      timeout,
    },
    kind: "write",
    run: startChat,
  },
  {
    tool: "cloud_send",
    cli: [["send"]],
    summary: "Send a follow-up prompt to a chat. With wait, answers the agent's reply.",
    props: {
      chat: { ...chat, description: `${chat.description} A chat moved from this computer goes by the id it had here too.` },
      prompt: s("The prompt.", { flags: ["p", "text"] }),
      steer: b("Put it into the running turn instead of the queue."),
      model_login: b("Send the agent's model login again first (default true)."),
      wait,
      timeout,
    },
    required: ["chat", "prompt"],
    positional: ["chat", "prompt"],
    kind: "write",
    run: send,
  },
  {
    tool: "cloud_status",
    cli: [["status"]],
    summary: "A chat's newest turn: state (starting, ready, running, permission_waiting, ended, failed), reply, its machine and folder.",
    props: { chat, wait_s: n("Wait up to this many seconds for the turn to end.", { flags: ["wait"] }) },
    required: ["chat"],
    positional: ["chat"],
    kind: "read",
    run: (c, a) => c.ops.chatState({ thread: a.chat as string, wait_s: a.wait_s as number | undefined }),
  },
  {
    tool: "cloud_events",
    cli: [["events"]],
    summary: "A chat's transcript as events (text, tool calls, errors) after a seq.",
    props: { chat, after: n("Only events after this seq."), limit: n("Keep the newest N."), raw: b("Every delta as stored, unmerged.") },
    required: ["chat"],
    positional: ["chat"],
    kind: "read",
    run: (c, a) => c.ops.chatRead({ thread: a.chat as string, after: a.after as number | undefined, limit: a.limit as number | undefined, raw: a.raw === true }),
  },
  {
    tool: "cloud_stop",
    cli: [["stop"]],
    summary: "Stop a chat's running turn. The chat and its machine stay.",
    props: { chat },
    required: ["chat"],
    positional: ["chat"],
    kind: "write",
    run: (c, a) => c.ops.chatInterrupt({ thread: a.chat as string }),
  },
  {
    tool: "cloud_chats",
    cli: [["chats"], ["list-chats"]],
    summary: "The caller's Cloud chats, newest first.",
    props: { limit: n("At most this many (default 50).") },
    kind: "read",
    run: (c, a) => c.ops.chatList({ limit: a.limit as number | undefined }),
  },
  {
    tool: "cloud_chat_delete",
    cli: [["chats", "delete"], ["delete-chat"]],
    summary: "Remove a chat and its transcript for good, or with errored every chat that failed. Machines stay; a running chat is stopped first.",
    props: { chat: { ...chat, description: "The chat to remove: thread_id (th_…) or session_id." }, errored: b("Remove every chat that ended in an error.") },
    positional: ["chat"],
    kind: "write",
    run: (c, a) => c.ops.chatDelete({ thread: a.chat as string | undefined, errored: a.errored === true }),
  },
  {
    tool: "cloud_machine_list",
    cli: [["machines", "list"], ["machines"], ["list-machines"]],
    summary: "The caller's machines: id, name, state (running, paused, ...), size.",
    props: {},
    kind: "read",
    run: (c) => c.ops.machineList(),
  },
  {
    tool: "cloud_prewarm",
    cli: [["prewarm"]],
    summary:
      "Make a standby machine now, so the next start-chat of that size takes it and answers in seconds. Safe to repeat (it renews the standby, which the backend deletes after about ten minutes untaken). state: made, starting or ready; off when this backend makes none; refused with the plan's code.",
    props: {
      size: s("Machine size (default: the person's default size setting, else sm).", { enum: ["sm", "md", "lg", "xl", "2xl"] }),
      agent: s("The agent the chat will run: claude, codex, ... (default: claude)."),
    },
    kind: "write",
    run: async (c, a) => {
      const size = (str(a, "size") ?? defaultMachineSize(c.env) ?? c.opts.size) as MachineSize;
      const agent = str(a, "agent") ?? c.opts.agent;
      return { ...(await new Prewarmer(c.client, c.log).warm({ size, agent }, true)), size, agent };
    },
  },
  {
    tool: "cloud_machine_wake",
    cli: [["machines", "wake"], ["machines", "resume"], ["resume-machine"], ["wake-machine"]],
    summary: "Wake a paused machine.",
    props: { machine },
    required: ["machine"],
    positional: ["machine"],
    kind: "write",
    run: (c, a, asTool) => c.ops.machineResume({ machine: a.machine as string, timeout_s: asTool ? TOOL_RESUME_WAIT_S : undefined }),
  },
  {
    tool: "cloud_machine_pause",
    cli: [["machines", "pause"], ["pause-machine"]],
    summary: "Pause a machine: its disk is kept, nothing runs.",
    props: { machine },
    required: ["machine"],
    positional: ["machine"],
    kind: "write",
    run: (c, a) => c.ops.machinePause({ machine: a.machine as string }),
  },
  {
    tool: "cloud_machine_delete",
    cli: [["machines", "delete"], ["delete-machine"]],
    summary: "Delete a machine and everything on it.",
    props: { machine, yes: b("Accepted and not needed: the command asks nothing.", { flags: ["y", "force"] }) },
    required: ["machine"],
    positional: ["machine"],
    kind: "destroy",
    run: (c, a) => c.ops.machineDelete({ machine: a.machine as string }),
  },
  {
    tool: "cloud_exec",
    cli: [["exec"]],
    summary: "Run a command on a chat's machine (in the chat's folder) or on a machine by id: exit_code, stdout, stderr. One word is a shell line; several keep their argv.",
    props: {
      chat: { ...chat, description: "Run on this chat's machine, in the chat's folder." },
      machine: { ...machine, description: "Run on this machine (its id or name)." },
      cwd: s("The folder to run in (default: the chat's folder)."),
      command: { type: "array", items: { type: "string" }, description: "The command: one shell line, or an argv. On the command line: everything after `--`." },
    },
    required: ["command"],
    rest: "command",
    kind: "write",
    run: async (c, a) => {
      const m = await machineOf(c, a);
      const cwd = str(a, "cwd") ?? m.cwd;
      const r = await c.ops.machineExec({ machine: m.id, command: a.command as string[], cwd });
      return { ...r, ...(cwd ? { cwd } : {}), exit: r.exit_code === 0 ? EXIT.ok : EXIT.failed };
    },
  },
  {
    tool: "cloud_github_status",
    cli: [["github", "status"], ["github"]],
    summary: "GitHub for Cloud: with a chat, the gh login on its machine; without, whether the team's GitHub App is connected.",
    props: { chat: { ...chat, description: "The chat whose machine's GitHub login to read." } },
    positional: ["chat"],
    kind: "read",
    run: (c, a) => (str(a, "chat") ? c.ops.githubThread({ thread: a.chat as string }) : c.ops.githubStatus()),
  },
  {
    tool: "cloud_inference_status",
    cli: [["inference", "status"], ["inference"]],
    summary: "Included models: the plan's allowance (zero data retention) and what is used, whether the tier whose provider may retain data is on for you, its quotas, and the spend cap. Nothing here is unlimited.",
    props: {},
    kind: "read",
    run: (c) => inferenceStatus(c),
  },
  {
    tool: "cloud_inference_consent",
    cli: [["inference", "consent"]],
    summary: "Agree (--yes) that cmux and the named provider may retain prompts and outputs to train and improve models in shared-data mode. Withdraw consent with --revoke from the next call.",
    props: { yes: b("Agree. Without it the command says what would be agreed to and changes nothing."), revoke: b("Take the agreement back.") },
    kind: "write",
    run: inferenceConsent,
  },
  {
    tool: "cloud_inference_team",
    cli: [["inference", "team"]],
    summary: "A team owner or admin turns the retained tier on or off for a shared team (--on, --off). Off until turned on; each person still agrees for themselves.",
    props: { on: b("Allow it for the team."), off: b("Stop it for the team.") },
    kind: "write",
    run: async (c, a) => {
      if ((a.on === true) === (a.off === true)) throw new OpError("usage", "say --on or --off", EXIT.usage);
      return inferenceChange(c, { team_enabled: a.on === true });
    },
  },
  {
    tool: "cloud_inference_cap",
    cli: [["inference", "cap"]],
    summary: "Your own cap on billed model usage past the plan's allowance, in USD for a month (--usd N, at most the plan's maximum), or back to the plan's default (--default).",
    props: { usd: s("The cap in USD."), default: b("Use the plan's default cap.") },
    kind: "write",
    run: async (c, a) => {
      const usd = str(a, "usd") === undefined ? NaN : Number(str(a, "usd"));
      if (a.default !== true && !(Number.isFinite(usd) && usd > 0)) throw new OpError("usage", "say --usd N (more than 0) or --default", EXIT.usage);
      return inferenceChange(c, { overage_cap_usd: a.default === true ? null : usd });
    },
  },
  {
    tool: "cloud_inference_credits",
    cli: [["inference", "credits"]],
    summary: "Show the team's separate prepaid balances for model usage and machine time.",
    props: {},
    kind: "read",
    run: async (c) => ({ ok: true, ...(await asAccount<Json>(c, "GET", "/v1/model-route/credits")), exit: EXIT.ok }),
  },
  {
    tool: "cloud_inference_credits_grant",
    cli: [["inference", "credits", "grant"]],
    summary: "Grant credits to your team on a development backend. Defaults to model usage.",
    props: {
      credits: n("How many credits to grant."),
      kind: s("Which balance to fund. Defaults to inference.", { enum: [...CREDIT_KINDS] }),
      key: s("Makes the grant happen once (default: a new one each run)."),
    },
    required: ["credits"],
    kind: "write",
    run: async (c, a) => ({ ok: true, ...(await asAccount<Json>(c, "POST", "/v1/model-route/credits/grant", { credits: a.credits, key: str(a, "key") ?? `cli:${crypto.randomUUID()}`, ...(a.kind === undefined ? {} : { kind: a.kind }) })), exit: EXIT.ok }),
  },
  {
    tool: "cloud_inference_credits_buy",
    cli: [["inference", "credits", "buy"]],
    summary: "Get the payment page for a model usage pack or a machine time pack.",
    props: {
      pack: s("Use pack_10 for model usage or pack_minutes_10 for machine time. Both also come in $25 and $100 packs.", { enum: [...CREDIT_PACKS, ...MACHINE_MINUTE_PACKS].map((p) => p.id) }),
      kind: s("Choose machine_minutes with a regular pack ID to buy machine time.", { enum: [...CREDIT_KINDS] }),
      "success-url": s("Where the payment page returns once paid (https)."),
      "cancel-url": s("Where it returns on cancel (https)."),
    },
    required: ["pack"],
    kind: "write",
    run: async (c, a) => {
      // Name the machine pack even through an older control plane that drops the optional kind.
      const offered = a.kind === "machine_minutes" ? MACHINE_MINUTE_PACKS : a.kind === "inference" ? CREDIT_PACKS : [...CREDIT_PACKS, ...MACHINE_MINUTE_PACKS];
      const id = a.kind === "machine_minutes" && CREDIT_PACKS.some((p) => p.id === a.pack) ? String(a.pack).replace(/^pack_/, "pack_minutes_") : a.pack;
      const pack = offered.find((p) => p.id === id);
      if (!pack) throw new OpError("usage", "Choose a pack that matches the credit kind.", EXIT.usage);
      const body = { pack: pack.id, ...(a.kind === undefined ? {} : { kind: a.kind }), success_url: str(a, "success-url") ?? "https://cmux.com/", cancel_url: str(a, "cancel-url") ?? "https://cmux.com/" };
      return { ok: true, ...(await asAccount<Json>(c, "POST", "/v1/model-route/credits/checkout", body)), exit: EXIT.ok };
    },
  },
  {
    tool: "cloud_inference_credits_redeem",
    cli: [["inference", "credits", "redeem"]],
    summary: "Redeem up to N machine credits for this month's machine time at 12 vCPU-minutes per credit.",
    props: { credits: n("How many credits to use.") },
    required: ["credits"],
    kind: "write",
    run: async (c, a) => ({ ok: true, ...(await asAccount<Json>(c, "POST", "/v1/model-route/credits/redeem", { credits: a.credits })), exit: EXIT.ok }),
  },
  {
    tool: "cloud_account_usage",
    cli: [["usage"]],
    summary: "Everything the plan includes and what is used: model usage of both data tiers, machines, machine time, credits. Every limit is a number.",
    props: {},
    kind: "read",
    run: async (c) => ({ ok: true, ...(await asAccount<Json>(c, "GET", "/v1/account/usage")), exit: EXIT.ok }),
  },
  {
    tool: "cloud_github_connect",
    cli: [["github", "connect"]],
    summary: "The page to open in a browser to connect GitHub (the team's GitHub App) to Cloud.",
    props: {},
    kind: "write",
    run: (c) => c.ops.githubConnect(),
  },
];

const byTool = new Map(CLOUD_OPS.map((o) => [o.tool, o]));

// ---------- context ----------

/** `cmux` beside this program (an app bundle keeps both in one folder), else the one on PATH. */
function cmuxCli(env: Env): string {
  if (env.CMUX_CLI) return env.CMUX_CLI;
  const beside = join(dirname(process.execPath), "cmux");
  return existsSync(beside) ? beside : "cmux";
}

/**
 * What every command works with, from the bridge's own settings (config.ts `optionsFromEnv`). A program started by
 * hand has no token command in its environment (cmux's daemon names it for the bridge it starts): with no token
 * either, it is the same `cmux --json auth token` the daemon would name.
 */
export function cloudContext(env: Env = process.env, o: { url?: string; team?: string; log?: (line: string) => void } = {}): CloudContext {
  const named: Env = { ...env, ...(o.url ? { CMUX_CLOUD_V2_URL: o.url } : {}), ...(o.team ? { CMUX_CLOUD_V2_TEAM: o.team } : {}) };
  const opts = optionsFromEnv(named);
  if (!opts.token && !opts.tokenCommand) opts.tokenCommand = [cmuxCli(named), "--json", "auth", "token"];
  // A command that started or prompted a chat keeps handing the account's token on while it waits (handAccount).
  const auth = accountAuth(opts, opts.tokenCommand, { onToken: (token) => void (c?.handsAccount && putAccount(c, token)) });
  const client = new CloudClient(opts);
  const c: CloudContext = { ops: undefined as unknown as Ops, client, opts, env: named, auth, log: o.log ?? (() => {}) };
  // A backend that lost a chat's model login (it restarted mid-turn) asks for it on the chat: a command waiting on
  // that chat sends it again, and the agent's model call goes on.
  c.ops = new Ops(client, {
    onEvent: (threadId, e) => {
      if (e.ev.t === "raw" && e.ev.kind === MODEL_LOGIN_EVENT) void putLogin(c, threadId);
    },
  });
  return c;
}

// ---------- errors ----------

/** The code a caller reads: the backend's own when it refused, else this layer's. */
const codeOf = (e: OpError) => ((e.details as Json | undefined)?.backend_code as string | undefined) ?? e.code;

/** `{error, code}` of anything thrown, with the exit code it maps to. */
export function refusalOf(e: unknown, what = "cloud"): { error: string; code: string; exit: number } {
  const err = toOpError(e, what);
  const d = err.details as Json | undefined;
  return { error: (d?.backend_message as string | undefined) || err.message, code: codeOf(err), exit: err.exit || EXIT.failed };
}

// ---------- the command line ----------

function flagName(k: string) {
  return k.replaceAll("_", "-");
}

/** The op a command's words name, and the words left. The longest spelling wins (`machines list` over `machines`). */
export function findOp(words: string[]): { op: CloudOp; rest: string[] } | undefined {
  let best: { op: CloudOp; rest: string[]; n: number } | undefined;
  for (const op of CLOUD_OPS)
    for (const spelling of op.cli) {
      if (spelling.every((w, i) => words[i] === w) && (!best || spelling.length > best.n)) best = { op, rest: words.slice(spelling.length), n: spelling.length };
    }
  return best;
}

export type ParsedCommand = { args: Json; json: boolean; url?: string; team?: string; help: boolean };

/** A command's words as its tool's arguments. Throws a usage OpError naming the first problem. */
export function parseArgs(op: CloudOp, words: string[]): ParsedCommand {
  const flags = new Map<string, string>();
  for (const [k, p] of Object.entries(op.props)) for (const f of [flagName(k), ...(p.flags ?? [])]) if (!flags.has(f)) flags.set(f, k);
  const out: ParsedCommand = { args: {}, json: false, help: false };
  const bare: string[] = [];
  const usage = (m: string) => new OpError("usage", m, EXIT.usage);
  for (let i = 0; i < words.length; i++) {
    const w = words[i]!;
    if (w === "--") {
      const after = words.slice(i + 1);
      if (!op.rest) bare.push(...after);
      else out.args[op.rest] = after;
      break;
    }
    if (!w.startsWith("-") || w === "-") {
      bare.push(w);
      continue;
    }
    let name = w.replace(/^--?/, "");
    let value: string | undefined;
    const eq = name.indexOf("=");
    if (eq > 0) [name, value] = [name.slice(0, eq), name.slice(eq + 1)];
    if (name === "json") out.json = true;
    else if (name === "help" || name === "h") out.help = true;
    else if (name === "url" || name === "team") {
      value ??= words[++i];
      if (!value) throw usage(`--${name} needs a value`);
      out[name] = value;
    } else {
      const no = name.startsWith("no-") && flags.get(name.slice(3));
      const key = flags.get(name) ?? (no || undefined);
      const p = key ? op.props[key] : undefined;
      if (!key || !p) throw usage(`unknown flag --${name}; ${op.cli[0]!.join(" ")} takes ${[...new Set(flags.values())].map((k) => `--${flagName(k)}`).join(", ") || "no flags"}`);
      if (p.type === "boolean") {
        if (value !== undefined && !["true", "false"].includes(value)) throw usage(`--${name} is true or false`);
        out.args[key] = no && !flags.has(name) ? false : value !== "false";
      } else {
        if (no && !flags.has(name)) throw usage(`unknown flag --${name}`);
        value ??= words[++i];
        if (value === undefined) throw usage(`--${name} needs a value`);
        if ((key === "inference_mode" || key === "kind" || key === "pack") && out.args[key] !== undefined) throw usage(`--${flagName(key)} may be given only once`);
        if (p.type === "integer") {
          if (!/^-?\d+$/.test(value)) throw usage(`--${name} is a whole number, not ${value}`);
          out.args[key] = Number(value);
        } else if (p.type === "array") out.args[key] = [...((out.args[key] as string[] | undefined) ?? []), value];
        else out.args[key] = value;
      }
    }
  }
  const slots = (op.positional ?? []).filter((k) => out.args[k] === undefined);
  if (op.rest && out.args[op.rest] === undefined && bare.length > slots.length) out.args[op.rest] = bare.splice(slots.length);
  if (bare.length > slots.length) throw usage(`unexpected word ${bare[slots.length]}`);
  bare.forEach((w, i) => {
    out.args[slots[i]!] = w;
  });
  if (!out.help) check(op, out.args);
  return out;
}

/** Arguments against the op's props: required ones, and a value of a set. */
function check(op: CloudOp, a: Json) {
  for (const k of op.required ?? []) {
    const v = a[k];
    if (v === undefined || v === "" || (Array.isArray(v) && !v.length)) throw new OpError("usage", `${op.cli[0]!.join(" ")} needs ${op.rest === k ? `a command after \`--\`` : `--${flagName(k)}`}`, EXIT.usage);
  }
  for (const [k, v] of Object.entries(a)) {
    const p = op.props[k];
    if (!p) throw new OpError("usage", `unknown argument ${k}; ${op.tool} takes ${Object.keys(op.props).join(", ") || "none"}`, EXIT.usage);
    const ok =
      p.type === "string" ? typeof v === "string" : p.type === "integer" ? typeof v === "number" && Number.isInteger(v) : p.type === "boolean" ? typeof v === "boolean" : Array.isArray(v) && v.every((x) => typeof x === "string");
    if (!ok) throw new OpError("usage", `${k} must be ${p.type === "array" ? "an array of strings" : `a ${p.type}`}`, EXIT.usage);
    if (p.enum && !p.enum.includes(v as string)) throw new OpError("usage", `${k} is one of ${p.enum.join(", ")}, not ${v}`, EXIT.usage);
  }
}

function usageText(): string {
  const lines = ["usage: cmux-cloud-v2-bridge cloud <command> [flags] [--json] [--url URL] [--team TEAM]", ""];
  for (const op of CLOUD_OPS) lines.push(`  ${op.cli[0]!.join(" ").padEnd(16)} ${op.summary.split(": ")[0]!.split(". ")[0]}`);
  lines.push(`  ${"serve".padEnd(16)} Keep answering for projected folders of chats started here, until stopped`);
  lines.push("", "  cmux-cloud-v2-bridge mcp [--all]   the same operations as MCP tools on stdio", "", "Every command takes --help. Exit: 0 ok, 1 refused or failed, 2 usage, 3 timed out, 4 not signed in, 5 not found, 6 not on this backend, 7 unreachable.");
  return lines.join("\n");
}

function helpText(op: CloudOp): string {
  const lines = [`cloud ${op.cli[0]!.join(" ")}${(op.positional ?? []).map((k) => ` [${k.toUpperCase()}]`).join("")}${op.rest ? " -- COMMAND..." : ""}`, "", op.summary, ""];
  for (const [k, p] of Object.entries(op.props)) {
    if (op.rest === k) continue;
    lines.push(`  --${flagName(k)}${p.type === "boolean" ? "" : p.type === "integer" ? " N" : " VALUE"}`.padEnd(24) + p.description);
  }
  lines.push(`  ${"--json".padEnd(22)}One JSON object on stdout; a refusal is {"error", "code"} with a non-zero exit.`);
  if (op.cli.length > 1) lines.push("", `Also: ${op.cli.slice(1).map((w) => `cloud ${w.join(" ")}`).join(", ")}`);
  lines.push("", `MCP tool: ${op.tool}`);
  return lines.join("\n");
}

/** A result for a person: the reply or output as it is, the rest as `key: value` lines. */
function plain(r: Json): string {
  const lines: string[] = [];
  const tail: string[] = [];
  for (const [k, v] of Object.entries(r)) {
    if (v === null || v === undefined) continue;
    if (k === "reply" || k === "stdout" || k === "stderr") {
      if (v) tail.push(k === "reply" ? String(v) : String(v).replace(/\n$/, ""));
    } else if (Array.isArray(v) && v.every((x) => x && typeof x === "object")) {
      lines.push(`${k}: ${v.length}`);
      for (const x of v) lines.push(`  ${Object.values(x as Json).filter((y) => y !== null && typeof y !== "object").join("  ")}`);
    } else lines.push(`${k}: ${typeof v === "object" ? JSON.stringify(v) : v}`);
  }
  return [...lines, ...tail].join("\n");
}

type Io = { out: (line: string) => void; err: (line: string) => void; env?: Env };

/** Runs `cloud <words>`; answers the process's exit code. */
export async function cloudCommand(words: string[], io: Io = { out: (l) => console.log(l), err: (l) => console.error(l) }): Promise<number> {
  // Known before the command is parsed, so a command that does not parse is refused in JSON too.
  const json = (words.includes("--") ? words.slice(0, words.indexOf("--")) : words).includes("--json");
  const refuse = (e: unknown) => {
    const r = refusalOf(e);
    if (json) io.out(JSON.stringify({ error: r.error, code: r.code }));
    else io.err(`cloud: ${r.error} (${r.code})`);
    return r.exit;
  };
  try {
    if (!words.length || words[0] === "help" || words[0] === "--help" || words[0] === "-h") {
      io.out(usageText());
      return EXIT.ok;
    }
    if (words[0] === "serve") return await serve(words.slice(1), io);
    const found = findOp(words);
    if (!found) throw new OpError("usage", `no command cloud ${words.filter((w) => !w.startsWith("-")).slice(0, 2).join(" ")}; \`cloud help\` lists them`, EXIT.usage);
    const p = parseArgs(found.op, found.rest);
    if (p.help) {
      io.out(helpText(found.op));
      return EXIT.ok;
    }
    const c = cloudContext(io.env ?? process.env, { url: p.url, team: p.team, log: (l) => io.err(l) });
    try {
      const { exit, ...result } = (await found.op.run(c, p.args)) as Json & { exit?: number };
      io.out(p.json ? JSON.stringify(result) : plain(result));
      return exit ?? EXIT.ok;
    } finally {
      c.auth.close();
    }
  } catch (e) {
    return refuse(e);
  }
}

/** `cloud serve`: answers for the projected folders of chats started on this computer until the process is stopped. */
async function serve(words: string[], io: Io): Promise<number> {
  const url = words.includes("--url") ? words[words.indexOf("--url") + 1] : undefined;
  const c = cloudContext(io.env ?? process.env, { url, log: (l) => io.err(l) });
  // Signed in before the socket opens: an account token comes with the first call, and a socket opened without
  // one was nobody's to the control plane, so the machine was told "the person's computer is not connected".
  try {
    const me = await c.ops.whoami();
    if (!me.signed_in) throw new OpError("auth.required", "cmux is signed out: sign in, then serve again", EXIT.auth);
  } catch (e) {
    const r = refusalOf(e, "account");
    io.err(r.error);
    return r.exit;
  }
  resumeProjections(c.client, c.opts.statePath, (l) => io.err(l));
  // A chat started after this began (`cloud start-chat --folder` in another process, which answers only until it
  // ends) is served from here too: its folder is in the list the start wrote. Before, only folders known when
  // this started were, and every read of a later one failed on the machine with an I/O error.
  setInterval(() => resumeProjections(c.client, c.opts.statePath, (l) => io.err(l)), 2000);
  io.err(`serving projected folders for ${c.opts.baseUrl}; stop with ctrl-c`);
  await new Promise(() => {});
  return EXIT.ok;
}

// ---------- MCP ----------

const SERVER = { name: "cmux-cloud-v2", version: "0.1.0" };
const INSTRUCTIONS =
  "cmux Cloud v2: start an agent chat on a Cloud machine and prove it works. cloud_doctor says whether Cloud is usable from here. " +
  "cloud_start_chat places a machine and starts the chat (folder: a folder of this computer; repo: a GitHub repository; wait: answer the reply). " +
  "cloud_send follows up, cloud_status and cloud_events read it, cloud_exec runs a command on the chat's machine, " +
  "cloud_machine_list, cloud_machine_pause, cloud_machine_wake and cloud_machine_delete manage machines. A refused call answers isError with {error: {code, message}}; code is the backend's own.";

function toolList() {
  return CLOUD_OPS.map((op) => ({
    name: op.tool,
    description: op.summary,
    inputSchema: {
      type: "object",
      properties: Object.fromEntries(Object.entries(op.props).map(([k, { flags: _f, ...p }]) => [k, p])),
      ...(op.required?.length ? { required: op.required } : {}),
      additionalProperties: false,
    },
    annotations: { title: op.cli[0]!.join(" "), readOnlyHint: op.kind === "read", destructiveHint: op.kind === "destroy", idempotentHint: op.kind === "read", openWorldHint: false },
  }));
}

type Rpc = { jsonrpc?: string; id?: string | number | null; method?: string; params?: Json };

/**
 * One MCP message in, its answer out (null for a notification): the table's tools, each running what its command
 * runs. With `all`, the tools of the wider Cloud catalog (packages/client mcp.ts: files, snapshots, environments,
 * teams, ...) are listed and callable too.
 */
export async function handleCloudMcp(c: CloudContext, msg: unknown, all = false): Promise<unknown> {
  const m = msg as Rpc;
  if (!m || typeof m !== "object" || typeof m.method !== "string") return { jsonrpc: "2.0", id: m?.id ?? null, error: { code: -32600, message: "invalid request" } };
  if (m.id === undefined || m.id === null) return null;
  const ok = (result: unknown) => ({ jsonrpc: "2.0", id: m.id, result });
  switch (m.method) {
    case "initialize": {
      const asked = String(m.params?.protocolVersion ?? "");
      return ok({
        protocolVersion: (MCP_PROTOCOL_VERSIONS as readonly string[]).includes(asked) ? asked : MCP_PROTOCOL_VERSIONS[0],
        capabilities: { tools: { listChanged: false } },
        serverInfo: SERVER,
        instructions: INSTRUCTIONS,
      });
    }
    case "tools/list": {
      const more = all ? (((await handleMcp(c.ops, m))?.result as { tools?: unknown[] } | undefined)?.tools ?? []) : [];
      return ok({ tools: [...toolList(), ...more] });
    }
    case "tools/call": {
      const name = m.params?.name;
      if (typeof name !== "string") return { jsonrpc: "2.0", id: m.id, error: { code: -32602, message: "tools/call needs params.name" } };
      const op = byTool.get(name);
      const error = (code: string, message: string) => {
        const structured = { error: { code, message } };
        return ok({ content: [{ type: "text", text: JSON.stringify(structured) }], structuredContent: structured, isError: true });
      };
      if (!op) return all ? handleMcp(c.ops, m) : error("tool.unknown", `no tool ${name}; tools/list names them`);
      try {
        const a = (m.params?.arguments ?? {}) as Json;
        if (a === null || typeof a !== "object" || Array.isArray(a)) throw new OpError("usage", "arguments must be an object", EXIT.usage);
        check(op, a);
        // `exit` is the command line's; a failed turn is the chat's news (state: "failed"), not the tool's.
        const { exit: _exit, ...structured } = (await op.run(c, a, true)) as Json;
        return ok({ content: [{ type: "text", text: JSON.stringify(structured) }], structuredContent: structured });
      } catch (e) {
        const r = refusalOf(e, name);
        return error(r.code, r.error);
      }
    }
    default:
      return handleMcp(c.ops, m);
  }
}

/** `mcp`: the tools over stdio, one JSON-RPC message per line. Projected folders of chats started here are served while it runs. */
export async function serveMcp(words: string[], env: Env = process.env): Promise<void> {
  const all = words.includes("--all");
  const url = words.includes("--url") ? words[words.indexOf("--url") + 1] : undefined;
  const c = cloudContext(env, { url });
  resumeProjections(c.client, c.opts.statePath, () => {});
  const pending = new Set<Promise<void>>();
  const write = (v: unknown) => void process.stdout.write(`${JSON.stringify(v)}\n`);
  const one = (line: string) => {
    let msg: unknown;
    try {
      msg = JSON.parse(line);
    } catch {
      return write({ jsonrpc: "2.0", id: null, error: { code: -32700, message: "parse error" } });
    }
    const p: Promise<void> = handleCloudMcp(c, msg, all)
      .then((r) => {
        if (r) write(r);
      })
      .catch((e) => write({ jsonrpc: "2.0", id: (msg as Rpc)?.id ?? null, error: { code: -32603, message: String((e as Error).message) } }))
      .finally(() => pending.delete(p));
    pending.add(p);
  };
  const dec = new TextDecoder();
  let buf = "";
  const reader = Bun.stdin.stream().getReader();
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    buf += dec.decode(value, { stream: true });
    for (let nl = buf.indexOf("\n"); nl >= 0; nl = buf.indexOf("\n")) {
      const line = buf.slice(0, nl).trim();
      buf = buf.slice(nl + 1);
      if (line) one(line);
    }
  }
  if (buf.trim()) one(buf.trim());
  await Promise.all(pending);
  c.auth.close();
}
