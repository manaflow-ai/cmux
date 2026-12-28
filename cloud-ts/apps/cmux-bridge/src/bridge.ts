import { readFileSync, statSync, mkdirSync, renameSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { CloudClient, CloudError, type LiveSocket } from "@cloud-ts/client";
import type {
  AgentKind,
  ChatEvent,
  CreateThreadRequest,
  Effort,
  FromControl,
  MachineSize,
  PermissionMode,
  RepoRef,
  StoredEvent,
  ThreadInfo,
  ConfigOption,
  HarnessInfo,
  PromptPart,
  QuestionField,
  SessionOptions,
  ToolContent,
} from "@cloud-ts/protocol";
import { changesInferenceMode, isInferenceMode, NEW_INFERENCE_CHAT, SIZES } from "@cloud-ts/protocol";
import { GITHUB_NS, type GithubProxyRequest } from "@cloud-ts/protocol/ext/github";
import {
  MODEL_LOGIN_EVENT,
  type AccountTokenUpdate,
  type InferenceStatus,
  MODEL_ROUTE_ACCOUNT_TOKEN,
  MODEL_ROUTE_NS,
} from "@cloud-ts/protocol/ext/model-route";
import type { Refusal } from "@cloud-ts/protocol/ext/plan";
import { type AccountAuth, accountAuth } from "./auth.ts";
import { SharedBrowser, type ProxyOwner } from "./browser-shared.ts";
import { BrowserProxy, type BrowserRoute, streamDial, egressAsk } from "./browser.ts";
import type { LocalChats } from "./acpmux.ts";
import { CLOUD, type ExtSession, Extras } from "./extras.ts";
import { bringsFolder, folderStart, resumeProjections } from "./folders.ts";
import { defaultMachineSize } from "./github.ts";
import { FolderError } from "../../../packages/client/src/folder.ts";
import { ModelLogins, type ModelLoginSource, carriesHistory, commandLogin, daemonLogin, firstLogin, isParticleModel, sharedDefault } from "./model-login.ts";
import { gateRefusal } from "./refusals.ts";
import { type Json, RpcError, type RpcPeer } from "./rpc.ts";
import { type SessionRecord, SessionStore } from "./state.ts";
import { type Timing, timing } from "./timing.ts";
import { keepHarnesses as keepRecentHarnesses, keptHarnesses as recentHarnesses } from "./harness-cache.ts";

// The cmux side of Cloud v2: an ACP agent whose sessions are Cloud v2 threads.
//
// cmux's agent daemon runs every chat as an ACP session of some harness process and the
// composer page renders that session. This process is such a harness. `session/new` makes a
// chat with no thread yet; the first `session/prompt` creates the thread with the prompt
// pipelined (one request, as the web client does); thread events come back on the live socket
// and leave as `session/update`; a permission event becomes `session/request_permission` and a
// question `elicitation/create`. The pickers are the harness's own (`GET /v1/harnesses` before
// the thread exists, the thread's `options` after), and a pick made mid-thread goes to the
// machine (`POST /v1/threads/:id/config`).
// `session/load` replays the thread's log, so a reopened chat or a restarted bridge shows it.
// The machine, its pause and its resume are the control plane's: a follow-up to a thread on a
// paused machine is one `prompt` call, which resumes it.

export type BridgeOptions = {
  baseUrl: string;
  /**
   * What the bridge signs in with, sent as `Authorization: Bearer` and as `?token=` on the
   * socket: a Cloud v2 API token (cmux_pat_...), the cmux account's JWT when the control plane
   * trusts its identity provider, or a local control plane's own token.
   */
  token?: string;
  /** The team to act in, for a credential that is not bound to one (an account JWT). */
  team?: string;
  /** A tagged dev build's data space (`dev:<slug>`), sent on every request and socket. */
  space?: string;
  /** With no `token`: the command that prints the cmux account's token (auth.ts). */
  tokenCommand?: string[];
  /** The Cloud browser's proxy as a process the computer's bridges share (browser-shared.ts): its state file and how it is started. None: this bridge's own. */
  sharedBrowser?: { file: string; start: (file: string) => void; owner?: ProxyOwner };
  /** The shell command that opens a thread's machine terminal, less its `--thread ID` (config.ts `terminalCommand`). */
  terminalCommand?: string;
  /** The same as a program and its arguments (config.ts `terminalArgv`), for a host that runs it as the tab's program. */
  terminalArgv?: string[];
  /** Harness a new chat runs on the machine unless the chat picks another. */
  agent: AgentKind;
  size: MachineSize;
  /** Where the chat-to-thread map is kept. */
  statePath: string;
  /** Model ids offered while the control plane reports no harness (it is unreachable, or no machine is linked). */
  models?: string[];
  /** How long a cancelled turn may go without its `turn_end` before the bridge ends it. */
  cancelGraceMs?: number;
  /** How long a pick sent to a running thread waits for the machine to say what is in effect. */
  configWaitMs?: number;
  /**
   * How long a chat being opened waits for Cloud (its thread, then its log), and how long a request
   * that may wake the chat's machine waits (a prompt, a pick). Past it the request fails in words:
   * cmux gives a start 90 s, and a bridge that waits for ever is a chat that never opens.
   */
  loadWaitMs?: number;
  /** How long a chat being reopened waits for cmux's sign-in (auth.ts `ready`). */
  signInWaitMs?: number;
  wakeWaitMs?: number;
  log?: (line: string) => void;
  /** The chats of this computer a move stops and resumes; default cmux's agent daemon (acpmux.ts). */
  localChats?: LocalChats;
  /** The environment extras.ts reads its settings from; default this process's. */
  env?: Record<string, string | undefined>;
  /** A command that prints the person's model login (model-login.ts), asked when the daemon gives none. */
  credentialsCommand?: string[];
  /** Where a chat's model login is read from; default the daemon over this bridge's pipe, then `credentialsCommand`. */
  modelLogin?: ModelLoginSource;
};

const MODES: { id: PermissionMode; name: string; description: string }[] = [
  { id: "default", name: "Default", description: "Asks before edits and commands" },
  { id: "acceptEdits", name: "Accept Edits", description: "Edits files without asking" },
  { id: "plan", name: "Plan", description: "Plans without changing anything" },
  { id: "bypassPermissions", name: "Bypass Permissions", description: "Never asks" },
];
/** Claude Code's Auto, which its adapter lists beside the four above: what a Cloud chat with no mode picked starts in
 * (the composer's Mode chip says so). Listed while no machine has reported Claude's own modes, so cmux can set it. */
const CLAUDE_AUTO = { id: "auto", name: "Auto", description: "Runs what looks safe, asks for the rest" };
const EFFORTS: Effort[] = ["low", "medium", "high", "xhigh", "max"];
/** What people call the agents a chat most often runs, for a harness no machine has named yet. */
const AGENT_NAMES: Partial<Record<AgentKind, string>> = { claude: "Claude Code", codex: "Codex" };

/** Where the harness lists this computer last heard are kept, beside the chat-to-thread map: one list per control plane. */
const harnessesPath = (statePath: string) => join(dirname(statePath), "cloud-v2-harnesses.json");

/** The harnesses a control plane last listed with their pickers (`keepHarnesses`); none when it never did. */
export function keptHarnesses(statePath: string, baseUrl: string): HarnessInfo[] {
  try {
    const all = JSON.parse(readFileSync(harnessesPath(statePath), "utf8")) as Record<string, HarnessInfo[]>;
    const list = all?.[baseUrl];
    return Array.isArray(list) ? list.filter((h) => h && typeof h.id === "string" && h.options) : [];
  } catch {
    return [];
  }
}

/**
 * `models` with the plan's included models of `agents` after them, each id `<agent>/<model>` and named as the offer
 * names it; one already listed stays as it is. The app keeps one list of models for this bridge and refuses a pick
 * that is not on it. Credit-only choices live in the separate inference picker until confirmed. sessionState
 * adds the selected model to this list once the person has chosen it.
 */
export function withIncludedModels<M extends { id: string; name: string }>(
  models: readonly M[],
  offers: readonly { agent: string; model: string; name?: string; creditsRequired?: boolean }[],
  agents: readonly string[],
): (M | { id: string; name: string })[] {
  const out: (M | { id: string; name: string })[] = [...models];
  for (const offer of offers) {
    const id = `${offer.agent}/${offer.model}`;
    if (offer.creditsRequired || !agents.includes(offer.agent) || out.some((m) => m.id === id)) continue;
    out.push({ id, name: offer.name ?? offer.model });
  }
  return out;
}

/** Keeps the harnesses that have pickers (id, name, installed, lists), for a start no machine is awake to answer. */
export function keepHarnesses(statePath: string, baseUrl: string, list: HarnessInfo[]) {
  const mine = list.filter((h) => h.options).map((h) => ({ id: h.id, name: h.name, available: h.available, options: h.options }));
  try {
    const path = harnessesPath(statePath);
    let all: Record<string, unknown> = {};
    try {
      all = JSON.parse(readFileSync(path, "utf8")) as Record<string, unknown>;
    } catch {}
    if (JSON.stringify(all?.[baseUrl]) === JSON.stringify(mine)) return;
    mkdirSync(dirname(path), { recursive: true });
    const tmp = `${path}.${process.pid}.tmp`;
    writeFileSync(tmp, JSON.stringify({ ...all, [baseUrl]: mine }));
    renameSync(tmp, path);
  } catch {}
}

/** `live` with each harness's kept pickers where the control plane has none for it now, and the kept ones it does not list. */
export function withKept(live: HarnessInfo[], kept: HarnessInfo[]): HarnessInfo[] {
  const by = new Map(kept.map((h) => [h.id, h]));
  const out = live.map((h) => (h.options || !by.get(h.id) ? h : { ...h, options: by.get(h.id)!.options }));
  for (const h of kept) if (!live.some((x) => x.id === h.id)) out.push(h);
  return out;
}
// Every harness id the protocol names (apps/machine/src/agents/registry.ts has the entries).
const AGENTS = Object.keys({
  echo: 1,
  claude: 1,
  codex: 1,
  gemini: 1,
  opencode: 1,
  pi: 1,
  cursor: 1,
  antigravity: 1,
  hermes: 1,
  openclaw: 1,
  muse: 1,
} satisfies Record<AgentKind, 1>) as AgentKind[];
const STOPS = new Set(["end_turn", "max_tokens", "max_turn_requests", "refusal", "cancelled"]);

/** Config option ids the bridge offers beside ACP's own mode and model. */
export const OPTION = { size: "cloud_machine_size", effort: "effort" } as const;

/** The settings a picker of its own shows (model, effort, mode); the rest of a harness's settings are listed by id. */
const PICKER_CATEGORIES = ["model", "thought_level", "mode"];

type OptionKey = "mode" | "model" | "effort" | "size" | "config";
const START_OPTIONS = new Set<string>([CLOUD.environment, CLOUD.snapshot, CLOUD.repo, CLOUD.env, CLOUD.envRefs, CLOUD.folder, CLOUD.machine, CLOUD.moveFrom]);

type Turn = {
  resolve: (r: Json) => void;
  reject: (e: Error) => void;
  cancelled: boolean;
  /** Cloud has the prompt: what its log says from here on is this turn's. */
  sent?: boolean;
  /**
   * The prompt's id in the thread's log: until it is known, no turn that runs is this one's. A start's is the first
   * prompt of its log. Any other's is Cloud's answer to it, and nothing else: another client can write in the chat
   * at the same moment, and its prompt can be logged first.
   */
  promptId?: string;
  /** This bridge created the thread and has not seen its first turn start yet. */
  starting?: boolean;
  /** A prompt for a chat that runs, and Cloud has not answered it yet. */
  asking: boolean;
  /** The prompts the log showed since this one was sent, and how each that ended did: its own end may be among them. */
  logged: Set<string>;
  ends: Map<string, string>;
  /** The machine's queue can empty both on Stop and when the next prompt is about to start. */
  queue?: { ids: string[]; state: "waiting" | "cleared" | "cancelled"; missingSeq?: number };
  /** An end whose start the bridge did not see. */
  loose?: string;
  /** A steer took over: the prompt ends with the steer's turn. */
  steered?: boolean;
  /** The machine went idle after the last turn ended: nothing follows it. */
  idle?: boolean;
  failed?: string;
  timer?: ReturnType<typeof setTimeout>;
  /** The stop of the last machine turn that ended under this prompt. */
  stop?: string;
  /** Steers sent as prompts of their own (cmux's shape): each is answered with the turn it rode in. */
  riders: { resolve: (r: Json) => void; reject: (e: Error) => void }[];
  /** The chat's machine is gone, and the chat said so under this prompt. */
  gone?: boolean;
  /** Token counts and adapter `_meta` of the turn, for the prompt's result. */
  usage?: Json;
  meta?: Json;
};

/** A pick sent to the machine, waiting for the `config` event that says what is in effect. */
type Configuring = {
  resolve: () => void;
  reject: (e: Error) => void;
  errors: string[];
  timer: ReturnType<typeof setTimeout>;
  // Events can arrive on the socket before the HTTP response identifies our request.
  modelPick?: { model: string; mid?: string; answers: Map<string, string | null> };
};

type Session = SessionRecord & {
  id: string;
  /** Last event seq sent on to cmux; anything at or below it is a repeat. */
  lastSeq: number;
  turn?: Turn;
  tools: Set<string>;
  /** Prompts sent as a steer that have not started a turn of their own. */
  steers: Set<string>;
  /** The id of the prompt whose turn is under way, when known. */
  running?: string;
  configuring?: Configuring;
  /** A `session/load` waiting for its snapshot. */
  loading?: { resolve: () => void; reject: (e: Error) => void; replay: boolean };
  subscribed: boolean;
  /** When the thread's first event, and its first text, reached this bridge (timing only). */
  firstEventAt?: number;
  firstTextAt?: number;
  /** The plan's answer for a start of `size`, asked when the chat opened so the start need not wait for it. */
  admitAhead?: { size: MachineSize; at: number; asked: Promise<string | undefined> };
  thread?: ThreadInfo;
  /** While the thread starts: the stage its start is in. */
  stage?: string;
  /** Why Cloud refused the last prompt (a plan gate, no sign-in), until the next prompt. Never stored. */
  refusal?: Refusal;
  /** The start passed the control plane's plan gates. Never stored: a thread says as much. */
  admitted?: boolean;
};

export class Bridge {
  private readonly client: CloudClient;
  private readonly auth: AccountAuth;
  /** What every call signs in with; `team` follows the app's own (auth.ts reads it with each token). */
  private readonly account: { team?: string };
  private live: LiveSocket | null = null;
  private readonly store: SessionStore;
  private readonly sessions = new Map<string, Session>();
  private readonly byThread = new Map<string, Session>();
  // A cancelled turn can end before its create request returns. Keep this guard
  // until the server answers, independently of the turn and the saved draft.
  private readonly starting = new WeakSet<Session>();
  private readonly draftPicks = new WeakMap<Session, Promise<void>>();
  private harnessCache: { at: number; list: HarnessInfo[] } | null = null;
  /** Where the harness list is kept between chats' bridges, and under which name (harness-cache.ts). */
  private readonly harnessFile: string;
  private readonly harnessKey: string;
  private readonly probed = new Set<string>();
  /** Whether cmux shows form questions (ACP `elicitation/create`). */
  private elicitation = false;
  /** Moves, GitHub, host calls and the start's Cloud options (extras.ts). */
  private readonly extras: Extras;
  /** The Cloud browser's proxy on this computer (browser.ts), and its port once it listens. */
  private readonly browser: BrowserProxy | SharedBrowser;
  private browserPort: number | undefined;
  private readonly browserAsked = new Set<string>();
  /** The cmux account's latest token (sendAccountToken). */
  private accountToken: string | undefined;
  /** The person's own model login, sent with a start and kept fresh (model-login.ts). */
  private readonly logins: ModelLogins;
  /** Where a start's time goes, said on stderr with CMUX_CLOUD_V2_TIMING=1 (timing.ts). */
  private readonly t: Timing;

  constructor(
    private readonly peer: RpcPeer,
    private readonly o: BridgeOptions,
  ) {
    this.t = timing(o.env ?? process.env);
    const opts = { baseUrl: o.baseUrl, token: o.token, team: o.team, space: o.space };
    this.account = opts;
    this.auth = accountAuth(opts, o.tokenCommand, { log: o.log, onToken: (token) => this.sendAccountToken(token) });
    this.client = new CloudClient(opts);
    const dial = streamDial(opts);
    const egress = egressAsk(() => this.client.call("GET", "/v1/capabilities"), dial);
    const own = new BrowserProxy(dial, (line) => this.log(line), undefined, egress);
    this.browser = o.sharedBrowser ? new SharedBrowser({ ...o.sharedBrowser, fallback: own, log: (line) => this.log(line) }) : own;
    this.store = new SessionStore(o.statePath);
    this.harnessFile = join(dirname(o.statePath), "harnesses.json");
    this.harnessKey = [o.baseUrl, o.space ?? "", o.team ?? ""].join("|");
    // The sign-in is asked for as the process starts, not by the first call that needs it.
    setTimeout(() => void this.t.span("warm.sign_in", () => this.auth.ready(0)).catch(() => {}), 0);
    this.logins = new ModelLogins({
      source:
        o.modelLogin ??
        firstLogin(
          [daemonLogin((method, params) => this.peer.request(method, params), (line) => this.log(line)), ...(o.credentialsCommand ? [commandLogin(o.credentialsCommand)] : [])],
          (line) => this.log(line),
        ),
      put: (threadId, credentials) => this.client.call("PUT", `/v1/model-route/threads/${threadId}/credentials`, credentials),
      baseUrl: o.baseUrl,
      log: (line) => this.log(line),
      included: (agent, model) => this.includedPick(agent, model),
    });
    // Folders too big to copy are served from this computer as their machines read them (folders.ts).
    resumeProjections(this.client, o.statePath, (line) => this.log(line));
    this.extras = new Extras(
      {
        client: this.client,
        store: this.store,
        statePath: o.statePath,
        size: o.size,
        defaultSize: () => this.defaultSize(),
        log: (line) => this.log(line),
        persist: (s) => this.persist(s as Session),
        busy: (s) => Boolean((s as Session).turn),
        bind: (s, thread, from) => {
          this.bindThread(s as Session, thread);
          return this.replay(s as Session, from);
        },
        announce: (s) => this.announce(s as Session),
        // A moved chat's login is the local chat's own connection, read as a start reads it.
        login: (key, agent, model) => this.logins.forStart(key, agent, model),
        registerGithubProxy: () => this.registerGithubProxies(),
      },
      o.env ?? process.env,
      o.localChats,
    );
    peer.onRequest = (method, params) => this.onRequest(method, params);
    peer.onNotify = (method, params) => this.onNotify(method, params);
    peer.onClose = () => this.close();
  }

  close() {
    this.auth.close();
    this.logins.close();
    this.live?.close();
    this.live = null;
    this.extras.close();
    for (const s of this.sessions.values()) {
      if (s.turn?.timer) clearTimeout(s.turn.timer);
      if (s.configuring) clearTimeout(s.configuring.timer);
    }
  }

  private log(line: string) {
    this.o.log?.(line);
  }

  /**
   * Hands the cmux account's fresh token to the control plane's model route (`account.token`), so a Claude chat with no
   * login of its own runs on the models the person's cmux plan includes. Only a token the bridge minted as the account
   * (never a fixed API token); sent on each mint and before each thread start, never awaited: a control plane without
   * the route answers nothing, and the token's next mint sends it again.
   */
  private sendAccountToken(token: string | undefined) {
    if (!token || !this.auth?.byCommand) return;
    this.accountToken = token;
    this.connect();
    void this.live!.ext(MODEL_ROUTE_NS, MODEL_ROUTE_ACCOUNT_TOKEN, { token } satisfies AccountTokenUpdate).catch(() => {});
  }

  // ---------- ACP: requests from cmux ----------

  private async onRequest(method: string, p: Json): Promise<unknown> {
    // Request bodies can contain prompts, credentials, file contents and tool results.
    this.log(`<- ${method}`);
    return this.t.span(method, () => this.route(method, p));
  }

  private async route(method: string, p: Json): Promise<unknown> {
    switch (method) {
      case "initialize":
        this.elicitation = Boolean(((p.clientCapabilities ?? {}) as Json).elicitation);
        return {
          protocolVersion: 1,
          agentCapabilities: {
            loadSession: true,
            // Images and files ride in the thread's prompt; a harness that takes none says so in the chat.
            promptCapabilities: { image: true, audio: false, embeddedContext: true },
            mcpCapabilities: { http: false, sse: false },
            // A fork stays on its parent's machine (`forkSession`), as a fork of a chat on a Cloud machine always did.
            sessionCapabilities: { resume: {}, fork: {} },
          },
          agentInfo: { name: "cmux-cloud-v2", title: "cmux Cloud v2", version: "0.1.0" },
          authMethods: [],
          // The steering extension claude-agent-acp and codex-acp have: `_session/steering`.
          _meta: {
            steering: { supported: true },
            // The daemon forwards `_meta.acpmux.inferenceMode` only to bridges that
            // explicitly advertise support. Keeping this on the actual ACP reply makes
            // mixed-version starts fail closed instead of silently changing the route.
            acpmux: { features: ["inferenceMode"] },
          },
        };
      case "authenticate":
        return {};
      case "session/new":
        return this.newSession(p);
      case "session/load":
        return this.loadSession(p, true);
      case "session/resume":
      case "session/unstable_resume":
        return this.loadSession(p, false);
      case "session/fork":
      case "session/unstable_fork":
        return this.forkSession(p);
      case "session/prompt":
        return this.prompt(p);
      case "_session/steering":
        return this.steer(p);
      case "session/set_mode":
        return this.setOption(p, "mode", String(p.modeId ?? ""));
      case "session/set_model":
      case "session/unstable_set_model":
        return this.setOption(p, "model", String(p.modelId ?? ""));
      case "session/set_config_option":
        return this.setConfigOption(p);
      default:
        throw new RpcError(-32601, `method not found: ${method}`);
    }
  }

  private onNotify(method: string, p: Json) {
    this.log(`<- (notify) ${method}`);
    if (method === "session/cancel") this.cancel(String(p.sessionId ?? ""));
  }

  private session(p: Json): Session {
    const s = this.sessions.get(String(p.sessionId ?? ""));
    if (!s) throw new RpcError(-32002, `no session ${String(p.sessionId)}`);
    return s;
  }

  /**
   * Every harness with what the machines report about it (`GET /v1/harnesses`): installed, its
   * models, efforts, modes and other settings. A harness no machine has started yet has no
   * lists; it is asked to start one (`probe`), and the answer is not kept so the next look finds them.
   */
  private async harnesses(agent: AgentKind): Promise<HarnessInfo[]> {
    const c = this.harnessCache;
    if (c && Date.now() - c.at < 3000) return c.list;
    if (!c && !this.harnessesAsked) {
      // This process's first look: the list another chat's bridge read a moment ago draws the pickers now, and
      // the fresh one is asked for at once (harness-cache.ts). A list without this agent's settings is not used.
      const recent = recentHarnesses(this.harnessFile, this.harnessKey);
      if (recent?.find((h) => h.id === agent)?.options) {
        this.harnessCache = { at: Date.now(), list: recent };
        const refresh = this.readHarnesses(agent, recent).catch(() => {});
        this.harnessRefresh = refresh;
        void refresh.finally(() => {
          if (this.harnessRefresh === refresh) this.harnessRefresh = null;
        });
        return recent;
      }
    }
    return this.readHarnesses(agent, c?.list);
  }

  private harnessesAsked = false;
  /** In-flight background `GET /v1/harnesses` started when `harnesses.json` served pickers immediately. */
  private harnessRefresh: Promise<unknown> | null = null;

  /** `GET /v1/harnesses` now; `otherwise` (else what this computer last heard) when Cloud does not answer. */
  private async readHarnesses(agent: AgentKind, otherwise: HarnessInfo[] | undefined): Promise<HarnessInfo[]> {
    this.harnessesAsked = true;
    const kept = keptHarnesses(this.o.statePath, this.o.baseUrl);
    let live: HarnessInfo[];
    try {
      live = await this.t.span("harnesses", () => this.client.harnesses(undefined, this.defaultSize()));
    } catch (e) {
      this.log(`harnesses: ${(e as Error).message}`);
      return otherwise ?? kept;
    }
    const mine = live.find((h) => h.id === agent);
    if (mine?.available && !mine.options && !this.probed.has(agent)) {
      this.probed.add(agent);
      void this.client.call("POST", `/v1/harnesses/${agent}/probe`, {}).catch(() => {});
    }
    // The control plane lists what its linked machines report: with every machine asleep it lists nothing, and a
    // harness none has started has no lists. What this computer last heard stands in, so the pickers stay the agent's.
    const list = withKept(live, kept);
    if (live.some((h) => h.options)) keepHarnesses(this.o.statePath, this.o.baseUrl, list);
    this.harnessCache = !mine || mine.options ? { at: Date.now(), list } : null;
    if (mine?.options) keepRecentHarnesses(this.harnessFile, this.harnessKey, list);
    return list;
  }

  /** A new chat's machine size: CMUX_CLOUD_V2_SIZE when set, else the person's setting, else the bridge's own. */
  private defaultSize(): MachineSize {
    const env = this.o.env ?? process.env;
    return env.CMUX_CLOUD_V2_SIZE ? this.o.size : ((defaultMachineSize(env) as MachineSize | undefined) ?? this.o.size);
  }

  private async newSession(p: Json) {
    const cwd = typeof p.cwd === "string" ? p.cwd : undefined;
    const id = `cv2_${crypto.randomUUID().replaceAll("-", "")}`;
    const explicitChat = explicitChatOf(p);
    const chat = explicitChat ?? this.chat;
    const inferenceMode = inferenceModeOf(p);
    const rec: SessionRecord = {
      agent: this.o.agent,
      ...(inferenceMode ? { inferenceMode } : {}),
      // The daemon carries the source route on session/new, before replaying a model.
      ...(inferenceMode === "free" ? { sharedHistory: true } : {}),
      mode: "default",
      // The person's default size (Settings, Default Machine Size) when the environment names none; a pick of
      // the chat's own replaces it (`cloud_machine_size`).
      size: this.defaultSize(),
      cwd,
      // A folder on this computer goes to the machine with the start (folders.ts); with that off,
      // a GitHub checkout names the repository the machine clones.
      repo: repoOf(cwd) ?? (bringsFolder(cwd, this.o.env ?? process.env) ? undefined : gitRepoOf(cwd)),
      ...(chat ? { chat } : {}),
      ...(explicitChat ? { chatBound: true } : {}),
      createdAt: Date.now(),
    };
    this.store.put(id, rec);
    const s = this.adopt(id, rec);
    // A chat that moved to Cloud by itself (AutoCloud, `cmux-cloud-v2 move`) waits for this one to show it.
    const moved = await this.extras.adopt(s as ExtSession).catch((e) => void this.log(`adopt: ${(e as Error).message}`));
    if (moved) {
      this.bindThread(s, moved);
      // Its history is drawn once cmux knows the chat (after this answer).
      setTimeout(() => void this.replay(s, 0).catch((e) => this.log(`replay: ${(e as Error).message}`)), 0);
    }
    const answer = { sessionId: id, ...(await this.sessionState(s)), _meta: this.meta(s) };
    // The composer's repository picker reads this (extras.ts `announcePicker`), once cmux has the answer.
    if (!moved) setTimeout(() => this.extras.announcePicker(s as ExtSession, cwd, () => this.announce(s)), 50);
    // The composer's machine list reads this the same way (extras.ts `announceMachines`). Wait alongside it for any
    // background `GET /v1/harnesses` refresh so short-lived `cloudV2Told` sessions deliver the draft-open signal
    // to the backend before being discarded.
    if (!moved) setTimeout(() => this.extras.announceMachines(s as ExtSession, cwd, () => this.announce(s), this.harnessRefresh ?? undefined), 60);
    if (!moved) setTimeout(() => this.warm(s), 0);
    return answer;
  }

  /**
   * What a start waits for that does not depend on the prompt, begun when the chat opens: the sign-in, the
   * plan's answer for the chat's size, and this computer's GitHub login and git identity. The start takes each
   * when it is fresh and asks again when it is not (`admitFor`, github.ts `startFieldsSoon`); nothing is sent to
   * a machine, no folder is read and no model login is asked for before the person sends.
   */
  private warm(s: Session) {
    if (s.threadId || (this.o.env ?? process.env).CMUX_CLOUD_V2_WARM_START === "off") return;
    this.extras.warmStart();
    // Answered with the team it was asked in: the person may switch teams in the app before sending.
    const asked = this.t.span("warm.admit", () => this.admit(s.size).then(() => this.account.team));
    asked.catch(() => {});
    s.admitAhead = { size: s.size, at: Date.now(), asked };
  }

  /**
   * Whether the plan lets a start of the chat's size in. The answer asked when the chat opened stands for
   * `ADMIT_FRESH_MS` when it was yes and the size and the team are the same; a refusal, an older answer, another
   * size or another team is asked again now, so what the person is told is the plan as it is. The control plane decides again when it
   * makes the machine, whatever was answered here.
   */
  private async admitFor(s: Session): Promise<void> {
    const ahead = s.admitAhead;
    s.admitAhead = undefined;
    if (ahead && ahead.size === s.size && Date.now() - ahead.at < ADMIT_FRESH_MS) {
      try {
        if ((await ahead.asked) === this.account.team) return;
      } catch {
        // Asked again: the refusal said is today's.
      }
    }
    await this.admit(s.size);
  }

  /**
   * `session/fork`: a new chat that continues this one. It is the one new chat that does not get a machine of its
   * own: it starts on its parent's machine, in the parent's folder there, so it has the parent's files, installs
   * and running processes (the first Cloud kept a fork on its parent's machine the same way). Its thread is made
   * with its first prompt, which carries the parent's conversation up to the fork to the agent (`forkContext`).
   */
  private async forkSession(p: Json) {
    const parentId = String(p.sessionId ?? "");
    let parent = this.sessions.get(parentId);
    if (!parent) {
      const rec = this.store.get(parentId);
      if (!rec) throw new RpcError(-32002, `no session ${parentId}`);
      parent = this.adopt(parentId, rec);
    }
    if (!parent.threadId) throw new RpcError(-32602, "This chat has not started in Cloud yet, so there is nothing to fork.");
    let thread: ThreadInfo;
    try {
      thread = await this.client.thread(parent.threadId);
    } catch (e) {
      throw new RpcError(-32603, this.failure(e));
    }
    if (!thread.machineId) throw new RpcError(-32602, "This chat's Cloud machine is still starting. Fork it once it has answered.");
    const seq = (await this.client.events(thread.id).catch(() => [])).at(-1)?.seq ?? parent.lastSeq;
    const id = `cv2_${crypto.randomUUID().replaceAll("-", "")}`;
    const inferenceMode = resumeMode(parent.inferenceMode, thread.inferenceMode);
    const rec: SessionRecord = {
      agent: thread.agent,
      model: thread.model ?? parent.model,
      inferenceMode,
      ...(inferenceMode === "free" ? { sharedHistory: true } : {}),
      effort: parent.effort,
      mode: parent.mode,
      size: parent.size,
      ...(parent.config ? { config: { ...parent.config } } : {}),
      cwd: typeof p.cwd === "string" ? p.cwd : parent.cwd,
      // The parent's machine and its folder there: nothing is brought or cloned again.
      start: { machineId: thread.machineId, ...(thread.cwd ? { machineCwd: thread.cwd } : {}) },
      forkOf: { session: parentId, threadId: thread.id, seq },
      createdAt: Date.now(),
    };
    this.store.put(id, rec);
    const s = this.adopt(id, rec);
    this.log(`fork ${id} of ${parentId}: stays on machine ${thread.machineId}`);
    return { sessionId: id, ...(await this.sessionState(s)), _meta: this.meta(s) };
  }

  /** The parent's conversation up to the fork, for the fork's agent: who said what, the newest kept when it is long. */
  private async forkContext(s: Session): Promise<string | undefined> {
    const f = s.forkOf;
    if (!f) return undefined;
    const events = await this.client.events(f.threadId).catch(() => []);
    return forkTranscript(events.filter((e) => e.seq <= f.seq).map((e) => e.ev));
  }

  /** cmux's own id for the chat this bridge serves (its agent daemon starts one bridge per chat, and names it). */
  private get chat(): string | undefined {
    return (this.o.env ?? process.env).ACPMUX_SESSION_ID || undefined;
  }

  /**
   * A chat cmux could not reopen (`session/load` failed: no sign-in yet, Cloud unreachable) is given a new
   * session and, as its first prompt, the conversation so far under `<restored_transcript>` (or an explicit
   * `_meta.acpmux.chatId` binding from acpmux). Its thread is still the chat's: the new session goes on in it,
   * on its machine, and the transcript the machine's agent already has stays here. Without this the chat went
   * on in a new thread on another machine, without its folder.
   */
  private async rejoin(s: Session, blocks: unknown): Promise<unknown> {
    if (s.threadId) return blocks;
    // A fork can rejoin its own session, never its parent's chat or a sibling.
    const chat = s.forkOf ? undefined : s.chat ?? this.chat;
    const rest = chat && Array.isArray(blocks)
      ? (blocks as Json[]).filter((b) => !(b.type === "text" && String(b.text ?? "").startsWith("<restored_transcript ")))
      : undefined;
    const hasRestored = rest !== undefined && rest.length < (blocks as Json[]).length;
    // A second start for this session's clientRef would replay the first answer and drop this prompt.
    // Check the exact session even without a chat binding. Only fall back to another session when
    // explicitly bound or restored: a shell can inherit an unrelated ACPMUX_SESSION_ID.
    const before = this.store.started(s.id, s.chatBound || hasRestored ? chat : undefined);
    if (!before) return blocks;
    if (before.id !== s.id) {
      // A restored prompt is sent only once. Remember the matched chat before
      // the lookup can fail, so a plain retry cannot become a fresh Free start.
      s.chat = chat;
      s.chatBound = true;
      s.sharedHistory = before.record.inferenceMode === "free";
      this.persist(s);
    }
    let thread: ThreadInfo;
    try {
      thread = await this.within(this.client.thread(before.record.threadId!), this.o.loadWaitMs ?? LOAD_WAIT_MS, "the chat's thread");
    } catch (e) {
      // A deleted thread can be restored from its transcript only under its previous restriction.
      if (before.id !== s.id && e instanceof CloudError && e.status === 404 && !cloudOff(e)) {
        if (changesInferenceMode(before.record.inferenceMode, s.inferenceMode)) throw new RpcError(-32602, NEW_INFERENCE_CHAT);
        if (before.record.inferenceMode) {
          s.inferenceMode = before.record.inferenceMode;
          s.model ??= before.record.model;
          this.persist(s);
        }
        return blocks;
      }
      throw e;
    }
    const prior = resumeMode(before.record.inferenceMode, thread.inferenceMode);
    if (changesInferenceMode(prior, s.inferenceMode)) throw new RpcError(-32602, NEW_INFERENCE_CHAT);
    s.inferenceMode ??= prior;
    this.log(`rejoin: ${s.id} goes on in ${thread.id} (was ${before.id})`);
    Object.assign(s, { cwd: before.record.cwd, repo: before.record.repo, start: before.record.start, movedChat: before.record.movedChat, size: before.record.size });
    s.lastSeq = thread.lastSeq;
    this.bindThread(s, thread);
    this.announce(s);
    return rest ?? blocks;
  }

  private adopt(id: string, rec: SessionRecord): Session {
    const s: Session = { ...rec, id, lastSeq: 0, tools: new Set(), steers: new Set(), subscribed: false };
    this.sessions.set(id, s);
    if (s.threadId) this.byThread.set(s.threadId, s);
    return s;
  }

  private includedOffers?: { at: number; offers: { agent: string; model: string; name?: string; efforts?: string[]; defaultEffort?: string; inferenceMode?: SessionRecord["inferenceMode"]; creditsRequired?: boolean; prepaidZdr?: boolean; sharedDefault?: boolean }[] };
  /**
   * Whether a picked model is one the plan includes (the control plane's offer). Included models are named by their
   * provider (`particle-ai/particle-1`), so a harness's own model names are never asked about.
   */
  private async includedPick(agent: string, model: string): Promise<boolean> {
    return isParticleModel(agent, model) || !!(await this.includedOffer(agent, model));
  }

  private async includedOffer(agent: string, model: string) {
    const name = model.startsWith(`${agent}/`) ? model.slice(agent.length + 1) : model;
    if (!name.includes("/")) return undefined;
    if (!this.includedOffers || Date.now() - this.includedOffers.at > 60_000) {
      await this.readIncludedOffers();
    }
    return this.includedOffers!.offers.find((o) => o.agent === agent && o.model === name);
  }

  private async readIncludedOffers() {
    const status = await this.client.call<InferenceStatus>("GET", "/v1/model-route/inference").catch(() => undefined);
    const said = status?.state === "unavailable" ? undefined : status;
    const offers = (Array.isArray(said?.offer) ? said.offer : []).flatMap((o) =>
      typeof o.agent === "string" && typeof o.model === "string"
        ? [
            {
              agent: o.agent,
              model: o.model,
              ...(routeMode(o.inference_mode) ? { inferenceMode: routeMode(o.inference_mode) } : {}),
              ...(sharedDefault(said, o) ? { sharedDefault: true } : {}),
              ...(o.credits_required === true ? { creditsRequired: true } : {}),
              ...(o.prepaid_zdr === true ? { prepaidZdr: true } : {}),
              ...(typeof o.name === "string" && o.name ? { name: o.name } : {}),
              ...(Array.isArray(o.efforts) && o.efforts.every((e) => typeof e === "string") && o.efforts.length ? { efforts: o.efforts as string[], defaultEffort: typeof o.default_effort === "string" ? o.default_effort : (o.efforts[0] as string) } : {}),
            },
          ]
        : [],
    );
    this.includedOffers = { at: Date.now(), offers };
  }

  /**
   * The reasoning levels of an included model (the control plane's offer), or undefined for any other model. The
   * agent that runs it offers none for a model it does not know, so the Effort picker lists these; the pick is the
   * thread's effort, which the model route names on every call.
   */
  private async includedEfforts(agent: string, model: string | undefined): Promise<{ efforts: string[]; defaultEffort: string } | undefined> {
    if (!model || !model.includes("/")) return undefined;
    if (!this.includedOffers || Date.now() - this.includedOffers.at > 60_000) await this.readIncludedOffers();
    const hit = this.includedOffers!.offers.find((o) => o.agent === agent && o.model === model);
    return hit?.efforts ? { efforts: hit.efforts, defaultEffort: hit.defaultEffort! } : undefined;
  }

  /**
   * Modes, models and config options as cmux's pickers read them. Before the thread exists
   * they are the harness's defaults and lists as machines report them; once it runs, the
   * session's own (`thread.options`, kept current by `config` events).
   */
  private async sessionState(s: Session) {
    const started = Boolean(s.threadId);
    const live = started ? (s.thread?.options ?? undefined) : undefined;
    const infos = live ? [] : await this.harnesses(s.agent);
    const o: SessionOptions | undefined = live ?? infos.find((h) => h.id === s.agent)?.options ?? undefined;
    type Model = { id: string; name: string; description?: string };
    const of = (agent: string, name: string, list: SessionOptions["models"]): Model[] =>
      list?.length ? list.map((m) => ({ id: `${agent}/${m.id}`, name: m.name, description: m.description })) : [{ id: `${agent}/default`, name: `${name} default` }];
    // One picker lists every installed harness's models, each id `<agent>/<model>`: picking a
    // model picks the agent the machine runs. Once the thread exists only its own agent's stay.
    let models: Model[];
    if (started) models = o?.models?.length ? of(s.agent, s.agent, o.models) : [];
    else {
      models = infos.filter((h) => h.available && h.id !== s.agent).flatMap((h) => of(h.id, h.name, h.options?.models));
      const mine = infos.find((h) => h.id === s.agent);
      if (infos.length) models.unshift(...of(s.agent, mine?.name ?? s.agent, mine?.options?.models));
      else models = (this.o.models ?? []).map((id) => ({ id, name: id }));
    }
    const picked = (started ? o?.model : undefined) ?? s.model ?? o?.model ?? undefined;
    // The plan's included models are listed with the agents that run them, before a chat starts and after: a chat
    // on one of them can then move to another (the same route serves them all).
    if (!this.includedOffers || Date.now() - this.includedOffers.at > 60_000) await this.readIncludedOffers();
    const runs = started ? [s.agent] : [s.agent, ...infos.filter((h) => h.available).map((h) => h.id)];
    models = withIncludedModels(models, this.includedOffers?.offers ?? [], runs);
    const has = (id: string) => models.some((m) => m.id === id);
    // A configured list (no harness reported) has bare ids; every other id names its agent.
    const idOf = (m: string) => (has(m) && !has(`${s.agent}/${m}`) ? m : `${s.agent}/${m}`);
    let model = picked !== undefined ? idOf(picked) : has(`${s.agent}/default`) ? `${s.agent}/default` : models[0]?.id;
    // Nothing known of the agent at all (no machine has ever reported, none is configured): its default, by its
    // name, so the chat's chip names the agent it runs and never this bridge.
    if (!model) model = `${s.agent}/default`;
    if (!has(model)) models.push({ id: model, name: picked ?? `${AGENT_NAMES[s.agent] ?? s.agent} default` });

    const modes = o?.modes?.length
      ? o.modes.map((m) => ({ id: m.id, name: m.name, ...(m.description ? { description: m.description } : {}) }))
      : s.agent === "claude"
        ? [...MODES.slice(0, -1), CLAUDE_AUTO, ...MODES.slice(-1)]
        : MODES;
    // The chat's pick is a composer mode or the harness's own id; the picker shows the harness's.
    const mode = [started ? o?.mode : undefined, o?.modeAliases?.[s.mode], s.mode, o?.mode].find((id) => id && modes.some((m) => m.id === id)) ?? modes[0]!.id;

    // An included model's levels are its own (the offer's), named as levels are; its pick is the session's.
    const own = await this.includedEfforts(s.agent, picked);
    const efforts = own
      ? own.efforts.map((e) => ({ value: e, name: e.charAt(0).toUpperCase() + e.slice(1) }))
      : o
        ? (o.efforts ?? []).map((e) => ({ value: e.id, name: e.name }))
        : EFFORTS.map((e) => ({ value: e, name: e }));
    const effort = own ? (s.effort && own.efforts.includes(s.effort) ? s.effort : own.defaultEffort) : ((started ? o?.effort : undefined) ?? s.effort ?? o?.effort ?? "medium");
    const select = (id: string, name: string, category: string, value: string, values: { value: string; name: string }[]) => ({
      id,
      name,
      category,
      type: "select",
      currentValue: value,
      options: values,
    });
    return {
      modes: { currentModeId: mode, availableModes: modes },
      ...(models.length ? { models: { currentModelId: model, availableModels: models.map((m) => ({ modelId: m.id, name: m.name, ...(m.description ? { description: m.description } : {}) })) } } : {}),
      configOptions: [
        ...(efforts.length ? [select(OPTION.effort, "Effort", "thought_level", effort, efforts)] : []),
        // The harness's other settings (fast mode, ...), by their own ids.
        ...extraSettings(o).map((c) =>
          select(c.id, c.name, c.category ?? "other", (started ? undefined : s.config?.[c.id]) ?? c.current, c.choices.map((x) => ({ value: x.id, name: x.name }))),
        ),
        // How big a machine is a pick of the start: fixed once the thread exists.
        ...(started ? [] : [select(OPTION.size, "Machine size", "cloud", s.size, (Object.keys(SIZES) as MachineSize[]).map((z) => ({ value: z, name: z })))]),
      ],
    };
  }

  private meta(s: Session): Json {
    return {
      "cmux.cloud": {
        backend: "v2",
        threadId: s.threadId ?? null,
        machineId: s.thread?.machineId ?? null,
        marks: s.thread?.marks ?? null,
        stage: s.stage ?? null,
        status: s.thread?.status ?? null,
        // What kind of machine the chat is on: its size by name and in numbers, for the page's machine card.
        size: { id: s.size, ...SIZES[s.size] },
        terminal: s.threadId && this.o.terminalCommand ? `${this.o.terminalCommand} --thread ${s.threadId}` : null,
        // The same terminal as argv: a host that knows it runs it as the tab's program and types nothing.
        // The machine is named too when known: the terminal then opens without asking which machine the chat is on.
        terminalArgv: s.threadId && this.o.terminalArgv ? [...this.o.terminalArgv, "--thread", s.threadId, ...(s.thread?.machineId ? ["--machine", s.thread.machineId] : [])] : null,
        browser: this.browserRoute(s),
        // A start Cloud refused by a rule the page has a card for (sign in, a plan, a size, a limit): its code,
        // words and details, as the control plane said them (protocol ext/plan.ts).
        refusal: s.refusal ?? null,
        // The start passed the plan gates (or has a thread already): what follows is the machine's.
        admitted: s.admitted === true || Boolean(s.threadId),
        ...this.extras.meta(s as ExtSession),
      },
    };
  }

  /**
   * The route of the chat's Cloud browser (browser.ts): the proxy on this computer that reaches the machine's
   * localhost, for the app's Cloud browser tab. None until the thread has a machine; the first ask starts the
   * proxy and announces the chat again once it listens. Session Info must not probe the machine: even
   * a capability probe wakes it. AgentPaneOpenTabMachine routes every host through the proxy, which
   * checks support when a browser request needs it.
   */
  private browserRoute(s: Session): (BrowserRoute & { machine: string }) | null {
    const machine = s.thread?.machineId;
    if (!machine) return null;
    const known = this.browser.known(machine, this.browserPort);
    if (known) return { ...known, machine };
    if (!this.browserAsked.has(machine)) {
      this.browserAsked.add(machine);
      void this.browser.route(machine).then(
        (route) => {
          this.browserPort = route.port;
          this.announce(s);
        },
        (e) => this.log(`browser: no proxy: ${(e as Error).message}`),
      );
    }
    return null;
  }

  /** Tells cmux where the chat's thread is (its start stage, status, machine): the start card and the chat's chrome read it. */
  private announce(s: Session) {
    this.update(s, { sessionUpdate: "session_info_update", _meta: this.meta(s) });
  }

  /**
   * Asks the control plane whether a new chat on a machine of `size` would be let in now (its plan
   * gates, `POST /v1/plan/admit`). A control plane without plans (no such route) lets everything in.
   */
  private async admit(size: MachineSize) {
    try {
      await this.client.call("POST", "/v1/plan/admit", { size });
    } catch (e) {
      if (e instanceof CloudError && e.noRoute) return;
      throw e;
    }
  }

  /**
   * The refusal in a failed call, for the page's start card: the control plane's own (a plan gate), or
   * `not_signed_in` when it took no account (401) and the bridge signs in as the cmux account.
   */
  private refusalOf(e: unknown): Refusal | undefined {
    if (!(e instanceof CloudError)) return undefined;
    // Cloud is off on the backend, or the API does not carry it: a start that failed and may pass later, in words
    // of the bridge's own (the backend's name a switch and a route).
    if (cloudOff(e)) return { code: "cloud_start_failed", message: CLOUD_OFF };
    const said = e.refusal ? gateRefusal({ code: e.refusal.code, message: e.message, ...(e.refusal.details ? { details: e.refusal.details } : {}) }) : undefined;
    if (said && said.code !== "not_signed_in") return said;
    if (said || e.status === 401) {
      if (!this.auth.byCommand) return undefined; // a fixed token: nothing the cmux sign-in fixes
      // The backend's own words when it has a reason of its own (single sign-on); else the bridge's.
      return { code: "not_signed_in", message: e.refusal?.code === "auth.sso_required" ? e.message : this.failure(e) };
    }
    return undefined;
  }

  /** `p`, or a failure in words when Cloud has not answered within `ms`. */
  private within<T>(p: Promise<T>, ms: number, what: string): Promise<T> {
    let timer: ReturnType<typeof setTimeout> | undefined;
    const late = new Promise<never>((_, reject) => {
      timer = setTimeout(
        () =>
          reject(
            new RpcError(-32603, `Cloud did not answer within ${Math.round(ms / 1000)} s (${what}). Try again.`, {
              retryable: true,
              code: "cloud_timeout",
            }),
          ),
        ms,
      );
    });
    p.catch(() => {}); // answered after the wait ran out: nobody is left to hear it
    return Promise.race([p, late]).finally(() => clearTimeout(timer));
  }

  /** Converts a Cloud/network error during session load/resume into an RpcError, marking transient failures retryable. */
  private loadRpcError(e: unknown): RpcError {
    if (e instanceof RpcError) return e;
    const retryable =
      !(e instanceof CloudError) ||
      cloudOff(e) ||
      e.status >= 500 ||
      e.status === 429 ||
      e.status === 408;
    return new RpcError(-32603, this.failure(e), retryable ? { retryable: true } : undefined);
  }

  private failure(e: unknown): string {
    return cloudMessage(e, this.o.baseUrl, this.auth.byCommand ? (this.auth.signedOut ? "signed-out" : "account") : "token");
  }

  private async setOption(p: Json, key: OptionKey, value: string, configId = "") {
    const s = this.session(p);
    // The app pipelines model picks and Send. Order draft picks by arrival,
    // waiting only for the actual change, never the picker lists in the reply.
    const draft = key === "model" && !s.threadId && !this.starting.has(s);
    const pick = this.applyOption(s, p, key, value, configId, draft ? this.draftPicks.get(s) : undefined);
    if (draft) this.draftPicks.set(s, pick);
    try {
      await pick;
    } finally {
      if (this.draftPicks.get(s) === pick) this.draftPicks.delete(s);
    }
    return { ...(await this.sessionState(s)), _meta: this.meta(s) };
  }

  private async applyOption(s: Session, p: Json, key: OptionKey, value: string, configId: string, previous?: Promise<void>) {
    const frozen = this.starting.has(s);
    // A later explicit pick can correct one that failed.
    if (previous) await previous.catch(() => {});
    if (!value) throw new RpcError(-32602, `no ${key} given`);
    if (key === "size" && s.threadId) throw new RpcError(-32602, "the chat's machine size is fixed once it has started");
    if (frozen && (key !== "model" || !(s.forkOf || s.movedChat || s.sharedHistory === false))) throw startingError();
    // A catalog read can outlive a start. Take the rollback snapshot and check
    // the draft only after the read, with no await before changing the pick.
    const [agent, model] = key === "model" ? splitModel(value) : [];
    const offer = model ? await this.includedOffer(agent ?? s.agent, model) : undefined;
    if (s.configuring && (s.configuring.modelPick || (key === "model" && (s.inferenceMode || inferenceModeOf(p) || offer?.inferenceMode))))
      throw new RpcError(-32602, "The previous setting is still being confirmed. Try again.");
    const before = { agent: s.agent, model: s.model, inferenceMode: s.inferenceMode, effort: s.effort, mode: s.mode, size: s.size, config: s.config };
    let sent = value;
    if (key === "mode") s.mode = value as PermissionMode;
    else if (key === "model") {
      // `<agent>/<model>` picks the agent too; `<agent>/default` is the agent's own default model.
      const selected = inferenceModeOf(p);
      const sameModel = (agent ?? s.agent) === s.agent && model === s.model;
      // Replaying a selection after restore must not silently replace a free trial with retained data or credits.
      const hasContext = !!(s.threadId || s.forkOf || s.movedChat || s.sharedHistory === false);
      const keep = hasContext || sameModel || !s.model ? s.inferenceMode : undefined;
      // A credit-only row's route is descriptive. Never infer consent to pay from its model id.
      // session/new can carry the confirmation before the app replays the model without metadata.
      const confirmed = selected ?? keep;
      const nextMode = confirmed ?? offer?.inferenceMode;
      if (!nextMode && isParticleModel(agent ?? s.agent, model))
        throw new RpcError(-32602, "This model is unavailable. Refresh your Cloud models and try again.");
      if (hasContext && changesInferenceMode(s.inferenceMode, nextMode)) throw new RpcError(-32602, NEW_INFERENCE_CHAT);
      if (frozen) throw startingError();
      if (offer?.creditsRequired && confirmed !== "zdr" && !(hasContext && sameModel && keep)) throw new RpcError(-32602, "This model requires a confirmed prepaid credit selection.");
      if (!hasContext && confirmed === "zdr" && (offer?.inferenceMode === "free" || offer?.inferenceMode === "free_zdr") && !offer.prepaidZdr)
        throw new RpcError(-32602, "Prepaid zero data retention is unavailable for this model.");
      if (agent && agent !== s.agent) {
        if (s.threadId) throw new RpcError(-32602, `this chat runs ${s.agent}; start a new chat for ${agent}`);
        s.agent = agent;
        // Another harness has its own efforts, modes and settings: its defaults until picked again.
        s.config = undefined;
      }
      s.model = model;
      s.inferenceMode = nextMode;
      sent = model ?? "";
    } else if (key === "effort") s.effort = value as Effort;
    else if (key === "config") s.config = { ...s.config, [configId]: value };
    else s.size = value as MachineSize;
    // The pick the chat has already (cmux says the mode again whenever it opens a chat): nothing to
    // send, and no reason to wake a paused machine or to wait on one that is gone.
    const same = key === "config" ? before.config?.[configId] === value : key !== "size" && key !== "model" ? before[key] === value : key === "model" && before.agent === s.agent && before.model === s.model && before.inferenceMode === s.inferenceMode;
    if (s.threadId && sent && key !== "size" && !same) {
      // A running thread's pick changes on the machine. What the harness refuses is said, and
      // the picker stays where it was.
      try {
        await this.configure(s, key === "config" ? { config: { [configId]: sent } } : key === "model" ? { model: sent, inferenceMode: s.inferenceMode } : { [key]: sent });
      } catch (e) {
        Object.assign(s, before);
        throw e;
      }
    }
    this.persist(s);
  }

  /** `POST /v1/threads/:id/config`, then the machine's answer: a `config` event, with `error` events for what it refused. */
  private async configure(s: Session, patch: { model?: string; inferenceMode?: SessionRecord["inferenceMode"]; effort?: string; mode?: string; config?: Record<string, string> }) {
    try {
      if (!s.subscribed) this.subscribe(s, await this.within(this.lastSeq(s), this.o.loadWaitMs ?? LOAD_WAIT_MS, "the chat's thread"));
      const modelPick: Configuring["modelPick"] = patch.model && s.inferenceMode ? { model: patch.model, answers: new Map() } : undefined;
      const answered = new Promise<void>((resolve, reject) => {
        const timer = setTimeout(() => {
          if (modelPick) reject(new RpcError(-32603, "The agent did not confirm the model. Choose it again to retry."));
          else this.settleConfig(s);
        }, this.o.configWaitMs ?? 10_000);
        s.configuring = { resolve, reject, errors: [], timer, modelPick };
      });
      answered.catch(() => {}); // awaited below; a failure of the call itself comes first
      const reply = await this.within(this.client.configure(s.threadId!, { ...patch, inferenceMode: s.inferenceMode }), this.o.wakeWaitMs ?? WAKE_WAIT_MS, "the chat's machine");
      if (modelPick) {
        if (!reply?.configMid) throw new RpcError(-32603, "The Cloud server could not confirm the model change.");
        modelPick.mid = reply.configMid;
        this.settleConfig(s);
      }
      await answered;
    } catch (e) {
      if (s.configuring) clearTimeout(s.configuring.timer);
      s.configuring = undefined;
      throw e instanceof RpcError ? e : new RpcError(-32603, this.failure(e));
    }
  }

  private settleConfig(s: Session) {
    const c = s.configuring;
    if (!c) return;
    if (c.modelPick) {
      const { answers, mid } = c.modelPick;
      if (!mid || !answers.has(mid)) return;
      const failure = answers.get(mid);
      if (failure) c.errors.push(failure);
    }
    s.configuring = undefined;
    clearTimeout(c.timer);
    if (c.errors.length) c.reject(new RpcError(-32602, c.errors.join("; ")));
    else c.resolve();
  }

  private setConfigOption(p: Json) {
    const id = String(p.configId ?? p.optionId ?? "");
    const value = String(p.value ?? "");
    if (id === OPTION.effort) return this.setOption(p, "effort", value);
    if (id === OPTION.size) return this.setOption(p, "size", value);
    if (id === "mode") return this.setOption(p, "mode", value);
    if (id === "model") return this.setOption(p, "model", value);
    if (!id) throw new RpcError(-32602, "no option given");
    if (this.extras.handles(id)) return this.setExtra(p, id, value);
    // Any other id is one of the harness's own settings; the machine refuses what it does not have.
    return this.setOption(p, "config", value, id);
  }

  /** A `cloud_...` option (extras.ts): a move, a policy, the GitHub card, a pick of the start. */
  private async setExtra(p: Json, id: string, value: string) {
    const s = this.session(p);
    if (this.starting.has(s) && START_OPTIONS.has(id)) throw startingError();
    try {
      await this.extras.setOption(s as ExtSession, id, value);
    } catch (e) {
      throw e instanceof RpcError ? e : new RpcError(-32602, cloudMessage(e, this.o.baseUrl));
    }
    return { ...(await this.sessionState(s)), _meta: this.meta(s) };
  }

  /** The chat now shows `thread`. */
  private bindThread(s: Session, thread: ThreadInfo) {
    if (s.movedChat && changesInferenceMode(thread.inferenceMode, s.inferenceMode)) throw new RpcError(-32602, NEW_INFERENCE_CHAT);
    s.inferenceMode = resumeMode(s.inferenceMode, thread.inferenceMode);
    s.threadId = thread.id;
    s.thread = thread;
    s.agent = thread.agent;
    this.byThread.set(thread.id, s);
    const repo = thread.repo ?? s.repo;
    this.extras.github.bindThread(thread.id, {
      sessionId: thread.sessionId,
      repo: repo?.owner && repo?.name ? `${repo.owner}/${repo.name}` : null,
    });
    this.persist(s);
  }

  /** Draw the thread's log after `from` as the chat's history, and stay subscribed. */
  private replay(s: Session, from: number): Promise<void> {
    const loaded = new Promise<void>((resolve, reject) => {
      s.loading = { resolve, reject, replay: true };
    });
    s.lastSeq = from;
    if (!from) s.tools.clear();
    this.subscribe(s, from);
    return loaded;
  }

  private persist(s: Session) {
    const { id, lastSeq: _l, turn: _t, tools: _o, steers: _e, running: _n, configuring: _c, loading: _g, subscribed: _s, firstEventAt: _f, firstTextAt: _x, admitAhead: _d, thread: _h, refusal: _r, admitted: _a, ...rec } = s;
    this.store.put(id, rec);
  }

  // ---------- turns ----------

  private async prompt(p: Json): Promise<Json> {
    const s = this.session(p);
    if (s.turn) {
      // cmux sends a steer as a prompt marked `steer` while the turn runs (it does so for a
      // harness that says it takes steers, as this one does in `initialize`).
      const m = (p._meta ?? {}) as Json;
      if (m.steer !== true && (m.acpmux as Json | undefined)?.steer !== true) throw new RpcError(-32603, "a turn is already running in this chat");
      const turn = s.turn;
      if ((await this.steer(p)).outcome === "failed") throw new RpcError(-32603, "the steer did not reach the Cloud agent");
      if (s.turn !== turn) return { stopReason: "end_turn", _meta: this.meta(s) };
      return new Promise<Json>((resolve, reject) => turn.riders.push({ resolve, reject }));
    }
    if (this.starting.has(s)) throw startingError();
    const { promise: done, resolve, reject } = Promise.withResolvers<Json>();
    const turn: Turn = { resolve, reject, cancelled: false, asking: true, logged: new Set(), ends: new Map(), riders: [] };
    s.turn = turn;
    s.refusal = undefined;
    // Freeze the draft at Send, before any login read. Only picks that arrived
    // first can finish, even if a catalog refresh or a cancellation intervenes.
    const draft = !s.threadId;
    if (draft) this.starting.add(s);
    try {
      const pick = this.draftPicks.get(s);
      // Even a rejected pick must not lose a one-shot restore marker on retry.
      const failed = pick && await pick.then(() => undefined, (error: unknown) => ({ error }));
      const { text, content } = promptParts(await this.rejoin(s, p.prompt));
      // A cross-harness fork has a fresh id. Its first prompt can be the first
      // evidence of history, after set_model has already resolved a Free offer.
      const hasHistory = !!(s.forkOf || s.movedChat || s.sharedHistory === false || carriesHistory(text));
      if (!s.threadId && hasHistory && s.sharedHistory !== true) {
        // The daemon sends the transcript once. A retry, even from a different
        // bridge process, must not treat the next plain prompt as a fresh chat.
        if (s.sharedHistory !== false) {
          s.sharedHistory = false;
          this.persist(s);
        }
        if (s.inferenceMode === "free") throw new RpcError(-32602, NEW_INFERENCE_CHAT);
      }
      if (failed) throw failed.error;
      if (s.turn !== turn) return done;
      await this.t.span("prompt.before", () => this.extras.beforePrompt(s as ExtSession, s.thread?.sessionId));
      turn.asking = Boolean(s.threadId);
      if (!s.threadId) {
        // The start's reads run side by side: the plan's answer, this computer's GitHub login, the folder and
        // the model login. A start the plan refuses still sends nothing and makes no thread: the folder it read
        // meanwhile is dropped, and the login it read is forgotten.
        const admitted = this.t.span("start.admit", () => this.admitFor(s));
        admitted.catch(() => {});
        const github = this.t.span("start.github", () => this.extras.githubFields());
        github.catch(() => {});
        // A chat picked onto a folder of one of the person's machines starts there: nothing of this computer is brought.
        // A fork starts on its parent's machine, in its folder: it brings none either.
        const brings = !s.repo && !s.forkOf && !s.start?.noFolder && !s.start?.machineCwd && bringsFolder(s.cwd, this.o.env ?? process.env);
        const reading =
          brings && s.cwd ? this.t.span("start.folder", () => folderStart(this.client, s.cwd!, (l) => this.log(l), { statePath: this.o.statePath, env: this.o.env })) : undefined;
        reading?.catch(() => {});
        // The person's own model login, as the first Cloud sends it with an agent's start (model-login.ts).
        const login = this.t.span("start.login", async () => s.inferenceMode ? undefined : this.logins.forStart(s.id, s.agent, s.model));
        login.catch(() => {});
        // The thread's events come over a socket: opened now, it is up by the time the thread exists.
        void this.auth.ready(0).then((signedIn) => signedIn && s.turn === turn && this.connect());
        try {
          await admitted;
        } catch (e) {
          void reading?.then((f) => f.discard(), () => {});
          this.logins.drop(s.id);
          throw e;
        }
        // Said at once: the page holds the start's answer until the chat is let in or refused (cloudV2.ts).
        s.admitted = true;
        this.announce(s);
        // Reading the folder comes before the thread exists. It is not said as the start's `folder` stage: the card's
        // steps only go forward, so the machine's whole wait (the stage the thread says next) was shown as the folder's.
        if (brings) {
          s.stage = "prepare";
          this.announce(s);
        }
        // A machine or a snapshot picked for the start is woken or booted only once the plan has let the start in.
        const extra = await this.t.span("start.fields", async () => this.extras.startFields(s as ExtSession, await github));
        const forked = await this.forkContext(s);
        let folder: Awaited<ReturnType<typeof folderStart>> | undefined;
        try {
          folder = await reading;
        } catch (e) {
          // A folder Cloud cannot bring (too big, unreadable) is the chat's answer in its own words, with what to
          // do next: as a failed request the pane drew only "ran into a problem" over them.
          if (!(e instanceof FolderError)) throw e;
          this.logins.drop(s.id);
          s.stage = undefined;
          this.update(s, { sessionUpdate: "agent_message_chunk", content: { type: "text", text: e.message } });
          this.endTurn(s, "end_turn");
          return done;
        }
        // Stopped while the folder was read: no thread is asked for, and nothing was sent.
        const stopped = () => turn.cancelled || s.turn !== turn;
        if (stopped()) {
          s.stage = undefined;
          this.endTurn(s, "cancelled");
          return done;
        }
        const req: CreateThreadRequest = {
          prompt: text,
          agent: s.agent,
          model: s.model,
          ...(s.inferenceMode ? { inferenceMode: s.inferenceMode } : {}),
          effort: s.effort,
          // "default" is the harness's own default mode (a harness may have no modes at all).
          ...(s.mode !== "default" ? { mode: s.mode } : {}),
          size: s.size,
          ...(content.length ? { content } : {}),
          ...(s.config && Object.keys(s.config).length ? { config: s.config } : {}),
          ...(s.repo ? { repo: s.repo } : {}),
          ...(folder ? { folder: folder.field } : {}),
          // The chat's own id: another computer, or this one without its state file, finds the thread by it.
          clientRef: s.id,
          ...extra,
          ...(s.forkOf ? { forkSourceThreadId: s.forkOf.threadId } : {}),
          ...(forked ? { context: forked } : {}),
        };
        // The account's token reaches the model route before the thread's first model call.
        this.sendAccountToken(this.accountToken);
        const credentials = await login;
        // Only a fresh, keyless start can take the account's already-consented default.
        // Persist it before the first call. Never infer sharing from a restored conversation.
        const restored = hasHistory || req.context;
        // Check the assembled context before uploading the folder or creating a thread.
        if (restored && req.inferenceMode === "free" && s.sharedHistory !== true) {
          folder?.discard();
          this.logins.drop(s.id);
          throw new RpcError(-32602, NEW_INFERENCE_CHAT);
        }
        if (!credentials && !req.inferenceMode && !req.model && !restored && !stopped()) {
          if (!this.includedOffers || Date.now() - this.includedOffers.at > 60_000) await this.readIncludedOffers();
          const shared = this.includedOffers?.offers.find((o) => o.agent === req.agent && o.sharedDefault);
          if (shared) {
            s.model = shared.model;
            s.inferenceMode = "free";
            req.model = s.model;
            req.inferenceMode = s.inferenceMode;
            this.persist(s);
          }
        }
        if (stopped()) {
          s.stage = undefined;
          this.endTurn(s, "cancelled");
          return done;
        }
        const thread = await this.t.span("start.create", () => this.client.createThread(credentials ? ({ ...req, credentials } as CreateThreadRequest) : req));
        this.logins.started(s.id, thread.id);
        void folder?.send();
        this.extras.started(thread, extra, s.repo);
        turn.sent = true;
        turn.starting = true;
        s.threadId = thread.id;
        s.thread = thread;
        // Bind only what the start actually sent.
        s.inferenceMode = routeMode(thread.inferenceMode) ?? req.inferenceMode;
        s.model = req.model;
        s.agent = thread.agent;
        // The thread's own first stage, until its events say where it is.
        if (s.stage === "prepare") s.stage = "machine";
        this.byThread.set(thread.id, s);
        this.persist(s);
        this.subscribe(s, 0);
        this.announce(s);
        if (turn.cancelled) void this.client.cancel(thread.id).catch(() => {});
      } else {
        // Events of earlier turns are already shown: only what follows this prompt is new.
        const seen = s.subscribed ? undefined : this.t.span("prompt.last_seq", () => this.within(this.lastSeq(s), this.o.loadWaitMs ?? LOAD_WAIT_MS, "the chat's thread"));
        seen?.catch(() => {});
        // A control plane that restarted since the start holds no login for this thread: it gets it again first,
        // while the thread's place in its log is read.
        const delivered = this.t.span("prompt.login", async () => s.inferenceMode ? false : this.logins.deliver(s.id, s.threadId!, s.agent, s.model));
        if (seen) this.subscribe(s, await seen);
        await delivered;
        const submissionId = obj(obj(p._meta)?.acpmux)?.promptId;
        if (submissionId !== undefined && typeof submissionId !== "string") throw new Error("invalid prompt ID");
        const { promptId, replayFrom } = await this.within(
          this.client.prompt(s.threadId, text, { inferenceMode: s.inferenceMode, content: content.length ? content : undefined, submissionId }),
          this.o.wakeWaitMs ?? WAKE_WAIT_MS, "the chat's machine",
        );
        if (replayFrom !== undefined) {
          // Replay can lose both our end and the next turn's start. Adjacency
          // (including the live cursor's inferred ends) cannot prove completion.
          const history = await this.within(this.client.events(s.threadId, replayFrom), this.o.loadWaitMs ?? LOAD_WAIT_MS, "the chat's history");
          const end = history.find(({ ev }) => ev.t === "turn_end" && ev.id === promptId)?.ev;
          if (!promptId || end?.t !== "turn_end") throw new Error("Cloud already accepted this prompt. Reload the chat to check its outcome.");
          turn.ends.set(promptId, end.stop);
        }
        turn.asking = false;
        if (!turn.steered) turn.promptId = promptId;
        turn.sent = true;
        if (s.turn === turn) this.settle(s);
      }
    } catch (e) {
      if (s.turn !== turn) return done;
      if (e instanceof CloudError && e.refusal?.code === MACHINE_DELETED) {
        // The chat's machine was deleted: the chat's answer, in Cloud's words, and the turn ends (the
        // thread's own `error` event may have said it and ended the turn already).
        if (!turn.gone) {
          turn.gone = true;
          s.turn = turn;
          this.update(s, { sessionUpdate: "agent_message_chunk", content: { type: "text", text: e.message } });
          this.endTurn(s, "end_turn");
        }
        return done;
      }
      s.turn = undefined;
      s.stage = undefined;
      const refusal = this.refusalOf(e);
      if (refusal) {
        // A start Cloud refuses by a rule (no sign-in, the plan) is the chat's answer in Cloud's words, as a folder
        // Cloud cannot bring is: as a failed request the pane drew only "ran into a problem" over them. Said on the
        // chat first, with its code, so the page's start card draws its own state for it (sign in, plans, size).
        s.refusal = refusal;
        this.announce(s);
        s.turn = turn;
        this.update(s, { sessionUpdate: "agent_message_chunk", content: { type: "text", text: refusal.message } });
        this.endTurn(s, "end_turn");
        return done;
      }
      throw new RpcError(-32603, this.failure(e));
    } finally {
      if (draft) this.starting.delete(s);
    }
    return done.finally(() => {
      if (turn.timer) clearTimeout(turn.timer);
    });
  }

  /**
   * A prompt for the turn that is running: `_session/steering` (the extension the Claude and
   * Codex adapters have), or a `session/prompt` marked `steer` (how cmux sends one). The machine
   * takes it into the turn when the harness can; otherwise it interrupts the turn and runs the
   * prompt next, and the chat's prompt goes on through both.
   */
  private async steer(p: Json): Promise<Json> {
    const s = this.session(p);
    if (!s.turn || !s.threadId) return { outcome: "promptRequired" };
    const { text, content } = promptParts(p.prompt);
    try {
      // Its `user` event (marked `steer`) arrives on the socket before anything it causes.
      await this.client.prompt(s.threadId, text, { steer: true, inferenceMode: s.inferenceMode, ...(content.length ? { content } : {}) });
      return { outcome: "injected" };
    } catch (e) {
      this.log(`steer failed: ${(e as Error).message}`);
      return { outcome: "failed" };
    }
  }

  private async lastSeq(s: Session): Promise<number> {
    if (s.lastSeq) return s.lastSeq;
    s.lastSeq = (await this.client.thread(s.threadId!)).lastSeq;
    return s.lastSeq;
  }

  private cancel(sessionId: string) {
    const s = this.sessions.get(sessionId);
    const turn = s?.turn;
    if (!s || !turn) return;
    turn.cancelled = true;
    if (s.threadId) void this.client.cancel(s.threadId).catch(() => {});
    // A machine that never answers the cancel must not keep the chat "working" for good.
    turn.timer = setTimeout(() => this.endTurn(s, "cancelled"), this.o.cancelGraceMs ?? 5000);
  }

  /** Whose turn the log's prompts, starts and ends are, also where they come as history. */
  private follow(s: Session, ev: Extract<ChatEvent, { t: "user" | "queue" | "turn_start" | "turn_end" }>, live: boolean) {
    const turn = s.turn;
    if (ev.t === "queue") {
      if (!turn) return;
      if (ev.items.length) turn.queue = { ids: ev.items.map((item) => item.id), state: "waiting" };
      else if (turn.queue?.state === "waiting") turn.queue.state = "cleared";
      return;
    }
    if (ev.t === "user") {
      if (!turn || !ev.id) return;
      if (ev.steer) {
        if (live) s.steers.add(ev.id);
        return;
      }
      turn.logged.add(ev.id);
      if (!turn.asking) turn.promptId ??= ev.id;
      return;
    }
    if (ev.t === "turn_start") {
      s.running = ev.id;
      if (!turn) return;
      turn.starting = false;
      if (turn.queue?.state !== "waiting") turn.queue = undefined;
      // Older machines can omit the id. Take the first pending prompt at the start, before any
      // more prompts can join the queue. Never assign an end to every prompt logged by then.
      if (!s.running) s.running = [...turn.logged].find((id) => !turn.ends.has(id));
      turn.idle = false;
      turn.loose = undefined;
      // A steer the harness could not take into the turn now runs as the next one.
      if (ev.id && s.steers.delete(ev.id)) {
        turn.promptId = ev.id;
        turn.steered = true;
      }
      return;
    }
    // Stop during placement logs a cancelled end without a start. Only the bridge creating
    // the thread knows that end belongs to its first logged prompt, never a queued follow-up.
    const ended = ev.id ?? s.running ?? (turn?.starting && ev.stop === "cancelled" ? turn.promptId : undefined);
    s.running = undefined;
    // An end in the history that names no prompt may be any turn's.
    if (!turn || (!live && !ended)) return;
    if (live && turn.cancelled) return this.endTurn(s, ev.stop);
    turn.idle = false;
    if (turn.queue?.state === "cleared") {
      if (ev.stop === "cancelled") turn.queue.state = "cancelled";
      else turn.queue = undefined;
    }
    if (ended) turn.ends.set(ended, ev.stop);
    // Joining at the log tail can skip a running turn's start. Its end belongs to none of the
    // prompts that arrived in the meantime, even if Cloud already logged them in the queue.
    else turn.loose = ev.stop;
    this.settle(s);
  }

  /**
   * Ends the prompt if its own turn has ended. The turn before (one made by a move, or by another client) can end
   * after cmux sent this prompt: taken for the prompt's own end, the chat read as done, with no reply, while its
   * agent worked on. So nothing is decided before Cloud has said which prompt is this one.
   */
  private settle(s: Session) {
    const turn = s.turn;
    if (!turn || turn.asking) return;
    // At idle an unmatched end can cover a missing prompt event or a harness that failed before
    // turn_start. A logged prompt needs its own start and end to succeed.
    const missed = turn.idle && (turn.loose === "error" || !(turn.promptId && turn.logged.has(turn.promptId))) ? turn.loose : undefined;
    const stop = (turn.promptId ? turn.ends.get(turn.promptId) : undefined) ?? missed;
    if (stop === undefined) return;
    turn.stop = stop;
    // The machine interrupted the turn for a steer: the chat's prompt goes on with the
    // steered one. Its `status: idle` ends the prompt if nothing follows after all.
    if (stop === "cancelled" && !turn.cancelled && s.steers.size && !turn.idle) return;
    this.endTurn(s, stop);
  }

  /** Only the four-event tail queue -> empty queue -> cancelled -> idle needs the unmerged log. */
  private async recoverCancelledQueue(s: Session, turn: Turn, seq: number) {
    const threadId = s.threadId!;
    try {
      const [queued, cleared, end, idle] = await this.within(this.client.events(threadId, seq - 1), this.o.loadWaitMs ?? LOAD_WAIT_MS, "the chat's queue");
      if (s.turn !== turn || s.threadId !== threadId || s.lastSeq !== seq + 3) return;
      if (queued?.seq !== seq || queued.ev.t !== "queue") return;
      if (cleared?.seq !== seq + 1 || cleared.ev.t !== "queue" || cleared.ev.items.length) return;
      if (end?.seq !== seq + 2 || end.ev.t !== "turn_end" || end.ev.stop !== "cancelled") return;
      if (idle?.seq !== seq + 3 || idle.ev.t !== "status" || idle.ev.status !== "idle") return;
      for (const { id } of queued.ev.items) {
        if (turn.logged.has(id) && !turn.ends.has(id)) turn.ends.set(id, "cancelled");
      }
      this.settle(s);
    } catch (e) {
      this.log(`queue lookup failed for ${threadId}: ${(e as Error).message}`);
    }
  }

  private endTurn(s: Session, stop: string) {
    const turn = s.turn;
    if (!turn) return;
    s.turn = undefined;
    s.steers.clear();
    if (turn.timer) clearTimeout(turn.timer);
    // A start Cloud refused by a rule once its machine was placed (no model login reaches the machine, a limit
    // reached since the bridge asked) ends as one refused at the gates does: Cloud's words on the chat and its code
    // on the chat's state, so the page draws that code's own card. As a failed request the pane read the words for
    // a cause instead ("team-unreachable" drew "could not reach its server").
    if (stop === "error" && !turn.cancelled && s.refusal) {
      this.update(s, { sessionUpdate: "agent_message_chunk", content: { type: "text", text: s.refusal.message } });
      stop = "end_turn";
    }
    if (stop === "error" && !turn.cancelled) {
      const e = new RpcError(-32603, turn.failed ?? "the Cloud agent failed");
      for (const r of turn.riders) r.reject(e);
      return turn.reject(e);
    }
    const stopReason = turn.cancelled ? "cancelled" : STOPS.has(stop) ? stop : "end_turn";
    for (const r of turn.riders) r.resolve({ stopReason, _meta: this.meta(s) });
    turn.resolve({ stopReason, ...(turn.usage ? { usage: turn.usage } : {}), _meta: { ...turn.meta, ...this.meta(s) } });
  }

  // ---------- history ----------

  private async loadSession(p: Json, replay: boolean) {
    const id = String(p.sessionId ?? "");
    const explicitChat = explicitChatOf(p);
    const requested = inferenceModeOf(p);
    // cmux reopens its chats as it starts, before its own sign-in can be read: a chat opened in those seconds
    // failed here, and cmux went on in a new session (see `rejoin`).
    await this.auth.ready(this.o.signInWaitMs ?? SIGN_IN_WAIT_MS);
    let s = this.sessions.get(id);
    if (!s) {
      let rec = this.store.get(id);
      if (!rec?.threadId) {
        // Not in this computer's map (or made, but not written down): the control plane knows
        // the thread by the chat's id. Only treat an empty list or missing route as not found;
        // a timeout or outage when the session is absent locally must fail retryably instead of
        // pretending the session never existed.
        let found: ThreadInfo | undefined;
        try {
          const r = await this.within(
            this.client.call<{ threads: ThreadInfo[] }>("GET", `/v1/threads?clientRef=${encodeURIComponent(id)}`),
            this.o.loadWaitMs ?? LOAD_WAIT_MS,
            "the chat's thread",
          );
          found = r.threads[0];
        } catch (e) {
          if (e instanceof CloudError && e.noRoute) {
            found = undefined;
          } else if (!rec) {
            throw this.loadRpcError(e);
          } else {
            this.log(`clientRef lookup failed for local draft ${id}: ${(e as Error).message}`);
            found = undefined;
          }
        }
        if (found) {
          const chat = explicitChat ?? rec?.chat ?? this.chat;
          rec = {
            ...(rec ?? { size: this.o.size, createdAt: found.createdAt }),
            ...(chat ? { chat } : {}),
            ...(explicitChat ? { chatBound: true } : {}),
            threadId: found.id,
            agent: found.agent,
            model: found.model ?? undefined,
            inferenceMode: resumeMode(rec?.inferenceMode, found.inferenceMode),
            effort: found.effort ?? undefined,
            mode: found.mode ?? rec?.mode ?? "default",
            repo: found.repo ?? undefined,
          };
          this.store.put(id, rec);
        }
      }
      if (!rec) throw new RpcError(-32002, `no session ${id}`);
      s = this.adopt(id, rec);
    }
    if (!s.threadId) {
      if ((s.forkOf || s.movedChat || s.sharedHistory === false) && changesInferenceMode(s.inferenceMode, requested))
        throw new RpcError(-32602, NEW_INFERENCE_CHAT);
      if (requested && requested !== s.inferenceMode && this.starting.has(s)) throw startingError();
      s.inferenceMode = resumeMode(s.inferenceMode, requested);
    }
    if (explicitChat && (s.chat !== explicitChat || !s.chatBound)) {
      s.chat = explicitChat;
      s.chatBound = true;
      this.persist(s);
    }
    if (s.threadId) {
      try {
        s.thread = await this.within(this.client.thread(s.threadId), this.o.loadWaitMs ?? LOAD_WAIT_MS, "the chat's thread");
        const prior = resumeMode(s.inferenceMode, s.thread.inferenceMode);
        if (changesInferenceMode(prior, requested)) throw new RpcError(-32602, NEW_INFERENCE_CHAT);
        s.inferenceMode = resumeMode(prior, requested);
      } catch (e) {
        // A thread Cloud no longer has (deleted, or another account's) is said as that, not as "not found".
        if (e instanceof CloudError && e.status === 404 && !cloudOff(e)) {
          throw new RpcError(-32002, "This Cloud chat no longer exists. Start a new chat to go on.");
        }
        throw this.loadRpcError(e);
      }
      if (replay || !s.subscribed) {
        // `session/resume` (`replay === false`) subscribes from the thread's tail instead of
        // downloading the entire multi-megabyte log just to discard it.
        const since = replay ? 0 : s.thread.lastSeq;
        const loaded = new Promise<void>((resolve, reject) => {
          s.loading = { resolve, reject, replay };
        });
        s.lastSeq = since;
        if (replay) s.tools.clear();
        this.subscribe(s, since);
        try {
          await this.within(loaded, this.o.loadWaitMs ?? LOAD_WAIT_MS, "the chat's log");
        } catch (e) {
          // Cancel the timed-out subscription so a late snapshot cannot arrive as "live" events.
          s.loading = undefined;
          s.subscribed = false;
          this.live?.send({ op: "unsub", threadId: s.threadId! });
          throw e;
        }
      }
      // A chat reopened (or cmux restarted) learns again where its thread is.
      this.announce(s);
    }
    return { ...(await this.sessionState(s)), _meta: this.meta(s) };
  }

  // ---------- control plane -> cmux ----------

  /** Opens the socket the threads' events come over, once: a start opens it before its thread exists. */
  private connect() {
    if (!this.live) {
      this.live = this.client.live(
        (m) => this.onControl(m),
        (state) => {
          if (state === "open") this.registerGithubProxies();
        },
      );
    }
  }

  /** Announces this bridge's live socket as the Mac reverse proxy for any threads opted into it. */
  private registerGithubProxies() {
    const regs = this.extras.github.proxyRegistrations();
    if (!regs.length) return;
    this.connect();
    for (const body of regs) {
      this.live!.send({ op: "ext", ns: GITHUB_NS, type: "proxy.register", body });
    }
  }

  private subscribe(s: Session, since: number) {
    this.connect();
    s.subscribed = true;
    if (since > s.lastSeq) s.lastSeq = since;
    this.live!.send({ op: "sub", threadId: s.threadId!, since });
  }

  private onControl(m: FromControl) {
    switch (m.op) {
      case "snapshot": {
        const s = this.byThread.get(m.threadId);
        if (!s || !s.subscribed) return;
        s.thread = m.thread;
        if (!s.inferenceMode && isInferenceMode(m.thread.inferenceMode)) {
          s.inferenceMode = m.thread.inferenceMode;
          this.persist(s);
        }
        const loading = s.loading;
        s.loading = undefined;
        // A turn that failed before this subscription began (a start refused as soon as its machine was up), or while
        // the connection was down, is told only here: the thread already says `error`, so no `thread` message follows,
        // and the chat looked at work for good. An error already shown is an earlier turn's: a chat that failed once can
        // be asked again, and its thread says `error` until Cloud has the new prompt.
        const failed = m.thread.status === "error" && (loading ? s.turn?.sent : m.events.some((e) => e.ev.t === "error" && e.seq > s.lastSeq));
        // A load replays the log as history; any other snapshot (the first subscribe of a new
        // thread, a reconnect) only carries events that may not have been sent on yet.
        for (const e of m.events) {
          // Snapshots merge adjacent queue updates. A gap at an empty queue means the last
          // membership is unknown, even if we saw an older queue before disconnecting.
          if (s.turn && e.ev.t === "queue" && !e.ev.items.length && e.seq > s.lastSeq + 1) {
            s.turn.queue = { ids: [], state: "cleared", missingSeq: e.seq - 1 };
          }
          this.onEvent(s, e, loading ? (loading.replay ? "replay" : "skip") : "live");
        }
        loading?.resolve();
        if (failed && s.turn) this.endTurn(s, "error");
        return;
      }
      case "event": {
        const s = this.byThread.get(m.threadId);
        if (s && s.subscribed) this.onEvent(s, m.e, "live");
        return;
      }
      case "thread": {
        const s = this.byThread.get(m.thread.id);
        if (!s || !s.subscribed) return;
        const was = s.thread;
        s.thread = m.thread;
        if (!s.inferenceMode && isInferenceMode(m.thread.inferenceMode)) {
          s.inferenceMode = m.thread.inferenceMode;
          this.persist(s);
        }
        const repo = m.thread.repo ?? s.repo;
        this.extras.github.bindThread(m.thread.id, {
          sessionId: m.thread.sessionId,
          repo: repo?.owner && repo?.name ? `${repo.owner}/${repo.name}` : null,
        });
        if (was?.status !== m.thread.status || was?.machineId !== m.thread.machineId) this.announce(s);
        if (m.thread.status === "error" && s.turn) this.endTurn(s, "error");
        return;
      }
      case "ext": {
        if (m.ns === GITHUB_NS && m.type === "proxy.request") {
          const req = m.body as GithubProxyRequest;
          void this.extras.github.handleProxyRequest(req).then((res) => {
            this.live?.send({ op: "ext", ns: GITHUB_NS, type: "proxy.response", id: m.id, body: res });
          });
        }
        return;
      }
      case "error": {
        this.log(`control: ${m.message}`);
        for (const s of this.sessions.values()) {
          if (!s.loading) continue;
          s.loading.reject(new RpcError(-32603, m.message));
          s.loading = undefined;
        }
        return;
      }
    }
  }

  private update(s: Session, update: Json) {
    this.peer.notify("session/update", { sessionId: s.id, update });
  }

  private onEvent(s: Session, e: StoredEvent, how: "live" | "replay" | "skip") {
    if (e.seq <= s.lastSeq) return;
    s.lastSeq = e.seq;
    const ev = e.ev;
    if (ev.t === "user" || ev.t === "queue") this.follow(s, ev, how === "live");
    if (how === "skip") {
      if (ev.t === "tool") s.tools.add(ev.id);
      else if (ev.t === "turn_start" || ev.t === "turn_end") this.follow(s, ev, false);
      return;
    }
    const live = how === "live";
    if (live && !s.firstEventAt) {
      s.firstEventAt = Date.now();
      this.t.mark("relay.first_event");
    }
    if (live && ev.t === "text" && !s.firstTextAt) {
      s.firstTextAt = Date.now();
      this.t.mark("relay.first_text");
    }
    switch (ev.t) {
      case "user":
        // cmux drew the prompt it sent; only a replayed log needs it said again.
        // Words that came with no prompt of cmux's running (a turn made on this computer and
        // carried up by a second move, another client's prompt) were not drawn here either.
        if (how !== "replay" && s.turn) return;
        if (ev.text) this.update(s, { sessionUpdate: "user_message_chunk", content: { type: "text", text: ev.text } });
        for (const c of ev.content ?? []) {
          if (c.type === "image") this.update(s, { sessionUpdate: "user_message_chunk", content: { type: "image", mimeType: c.mimeType, data: c.data } });
          else if (c.type === "file") this.update(s, { sessionUpdate: "user_message_chunk", content: { type: "resource_link", uri: c.uri ?? `file:///${encodeURIComponent(c.name)}`, name: c.name } });
        }
        return;
      case "text":
      case "thinking": {
        const raw = obj(ev.raw);
        const meta = withParent(obj(raw?._meta), ev.parent);
        return this.update(s, {
          ...raw,
          sessionUpdate: ev.t === "text" ? "agent_message_chunk" : "agent_thought_chunk",
          // A block that is not text (an image the agent made) rode whole in `raw`.
          content: raw?.content ?? { type: "text", text: ev.text },
          ...(ev.messageId ? { messageId: ev.messageId } : {}),
          ...(meta ? { _meta: meta } : {}),
        });
      }
      case "tool":
        return this.update(s, this.toolUpdate(s, ev));
      case "tool_output":
        // A command's output as it runs, the way claude-agent-acp streams it.
        return this.update(s, {
          sessionUpdate: "tool_call_update",
          toolCallId: ev.id,
          _meta: { terminal_output: { terminal_id: ev.terminalId ?? ev.id, data: ev.data } },
        });
      case "plan": {
        const raw = obj(ev.raw);
        const meta = withParent(obj(raw?._meta), ev.parent);
        return this.update(s, {
          ...raw,
          sessionUpdate: "plan",
          entries: ev.entries.map((x) => ({ content: x.content, status: x.status, priority: x.priority ?? "medium" })),
          ...(meta ? { _meta: meta } : {}),
        });
      }
      case "commands":
        return this.update(s, {
          sessionUpdate: "available_commands_update",
          availableCommands: ev.commands.map((c) => ({ name: c.name, description: c.description ?? "", input: c.hint ? { hint: c.hint } : null })),
        });
      case "config":
        // What is in effect now: after a pick from here or anywhere else, or a mode the agent changed itself.
        if (s.thread) s.thread.options = ev.options;
        if (!live) return;
        if (s.configuring?.modelPick && ev.configMid) {
          const { model, answers } = s.configuring.modelPick;
          answers.set(ev.configMid, ev.options.model === model ? null : "The agent did not apply the selected model.");
        }
        this.settleConfig(s);
        return void this.sessionState(s).then((st) => {
          this.update(s, { sessionUpdate: "current_mode_update", currentModeId: st.modes.currentModeId });
          this.update(s, { sessionUpdate: "config_option_update", configOptions: st.configOptions });
        });
      case "usage": {
        const raw = obj(ev.raw);
        if (ev.usage.turn && s.turn && live) {
          const t = ev.usage.turn;
          s.turn.usage = dropUndefined({
            inputTokens: t.input,
            outputTokens: t.output,
            cachedReadTokens: t.cachedRead,
            cachedWriteTokens: t.cachedWrite,
            thoughtTokens: t.reasoning,
            totalTokens: t.total,
          });
          if (obj(raw?._meta)) s.turn.meta = obj(raw?._meta);
        }
        // ACP's usage update is the context window: how much is used, of how much.
        const used = ev.usage.used ?? s.thread?.usage?.used;
        const size = ev.usage.size ?? s.thread?.usage?.size;
        if (ev.usage.turn || used === undefined || size === undefined) return;
        const meta = { ...obj(raw?._meta), ...(ev.usage.model ? { "_claude/model": ev.usage.model } : {}) };
        return this.update(s, {
          ...raw,
          sessionUpdate: "usage_update",
          used,
          size,
          ...(ev.usage.cost ? { cost: ev.usage.cost } : {}),
          ...(Object.keys(meta).length ? { _meta: meta } : {}),
        });
      }
      case "info":
        return this.update(s, { ...obj(ev.raw), sessionUpdate: "session_info_update", ...(ev.title !== undefined ? { title: ev.title } : {}) });
      case "raw": {
        // The control plane no longer holds this chat's model login (it restarted) and the agent's model call is
        // waiting for it: send it again (protocol ext/model-route.ts MODEL_LOGIN_EVENT).
        if (ev.kind === MODEL_LOGIN_EVENT) {
          if (live && s.threadId && !s.inferenceMode) void this.logins.deliver(s.id, s.threadId, s.agent, s.model);
          return;
        }
        // What the machine had no event for, as the harness sent it: a session update it does
        // not know goes on as one, an adapter's own notification under its own method.
        const data = obj(ev.data);
        if (!data) return;
        if (typeof data.sessionUpdate === "string") return this.update(s, data);
        if (ev.kind.startsWith("_")) return this.peer.notify(ev.kind, { ...data, sessionId: s.id });
        return;
      }
      case "permission":
        if (live) void this.askPermission(s, ev);
        return;
      case "question":
        if (live) void this.askQuestion(s, ev);
        return;
      case "error":
        if (s.configuring?.modelPick && live && ev.configMid) {
          s.configuring.modelPick.answers.set(ev.configMid, ev.message);
          this.settleConfig(s);
          return;
        }
        if (s.configuring && !s.configuring.modelPick && live && CONFIG_ERROR.test(ev.message)) {
          s.configuring.errors.push(ev.message);
          // A harness with no settings at all sends no `config` event after it.
          if (/no settings to change/.test(ev.message)) this.settleConfig(s);
          return;
        }
        if (ev.code === MACHINE_DELETED) {
          // The chat ended with its machine. Read again (a chat reopened) it is the chat's last word;
          // under a prompt it is the prompt's answer, unless the refused request said it first.
          if (!live) this.update(s, { sessionUpdate: "agent_message_chunk", content: { type: "text", text: ev.message } });
          else if (s.turn && !s.turn.gone) {
            s.turn.gone = true;
            this.update(s, { sessionUpdate: "agent_message_chunk", content: { type: "text", text: ev.message } });
            this.endTurn(s, "end_turn");
          }
          return;
        }
        if (s.turn) s.turn.failed = ev.message;
        // A start refused while its machine was placed (a plan limit reached since the bridge asked).
        if (live && ev.code) {
          s.refusal = gateRefusal({ code: ev.code, message: ev.message, ...(ev.details ? { details: ev.details } : {}) }, s.agent);
          this.announce(s);
        }
        return;
      case "turn_start":
      case "turn_end":
        return this.follow(s, ev, live);
      case "status":
        // The stage of a start (machine, clone, harness), for the start card.
        if (ev.status === "starting" && ev.detail) s.stage = ev.detail;
        else if (ev.status !== "starting") s.stage = undefined;
        if (live) {
          if (s.thread) s.thread = { ...s.thread, status: ev.status };
          this.announce(s);
        }
        if (live && ev.status === "idle" && s.turn) {
          // Stop clears the queue before cancelling the running turn. Idle confirms no queued
          // turn followed. Keep the exact ids in case the prompt's HTTP answer is still in flight.
          if (s.turn.queue?.state === "cancelled") {
            const { ids, missingSeq } = s.turn.queue;
            for (const id of ids) if (s.turn.logged.has(id)) s.turn.ends.set(id, "cancelled");
            if (missingSeq) {
              // An unmatched end here belongs to the preceding turn. Only read the missing
              // membership when it is just four events from the end of this snapshot.
              s.turn.loose = undefined;
              if (missingSeq + 3 === e.seq && s.thread?.lastSeq === e.seq && s.turn.logged.size) {
                void this.recoverCancelledQueue(s, s.turn, missingSeq);
              }
            }
          }
          s.turn.queue = undefined;
          s.turn.idle = true;
          if (s.turn.stop !== undefined) this.endTurn(s, s.turn.stop);
          else this.settle(s);
        }
        return;
      // `resolved` is a card cmux answered, `resumed` the agent coming back by itself.
    }
  }

  /** A tool call's full state as the ACP update cmux draws: kind, diffs, terminals, locations, input and output. */
  private toolUpdate(s: Session, ev: Extract<ChatEvent, { t: "tool" }>): Json {
    const first = !s.tools.has(ev.id);
    s.tools.add(ev.id);
    const raw = obj(ev.raw);
    const status = ev.status === "done" ? "completed" : ev.status === "running" ? "in_progress" : ev.status;
    const content = ev.content ? ev.content.map(acpToolContent) : ev.detail ? [{ type: "content", content: { type: "text", text: ev.detail } }] : undefined;
    const terminal = ev.content?.find((c) => c.type === "terminal") as Extract<ToolContent, { type: "terminal" }> | undefined;
    const rawMeta = obj(raw?._meta);
    const claude = { ...obj(rawMeta?.claudeCode), ...(ev.name ? { toolName: ev.name } : {}), ...(ev.parent ? { parentToolUseId: ev.parent } : {}) };
    const meta: Json = {
      ...rawMeta,
      ...(Object.keys(claude).length ? { claudeCode: claude } : {}),
      ...(terminal ? { terminal_info: { terminal_id: terminal.terminalId } } : {}),
      ...(ev.exit ? { terminal_exit: { terminal_id: terminal?.terminalId ?? ev.id, exit_code: ev.exit.code, signal: ev.exit.signal ?? null } } : {}),
    };
    return {
      ...raw,
      sessionUpdate: first ? "tool_call" : "tool_call_update",
      toolCallId: ev.id,
      ...(first || ev.title ? { title: ev.title || "Tool" } : {}),
      ...(ev.kind ? { kind: ev.kind } : first ? { kind: "other" } : {}),
      status,
      ...(content ? { content } : {}),
      ...(ev.locations ? { locations: ev.locations } : {}),
      ...(ev.input !== undefined ? { rawInput: ev.input } : {}),
      ...(ev.output !== undefined ? { rawOutput: ev.output } : {}),
      ...(Object.keys(meta).length ? { _meta: meta } : {}),
    };
  }

  private async askPermission(s: Session, ev: Extract<ChatEvent, { t: "permission" }>) {
    const threadId = s.threadId!;
    // The harness's own option kinds; a harness that names none gets a guess from the labels.
    const options = ev.options.map((o) => ({ optionId: o.id, name: o.label, kind: o.kind ?? optionKind(o.id, o.label) }));
    const raw = obj(ev.raw);
    const toolMeta = obj(obj(raw?.toolCall)?._meta);
    let optionId = "";
    try {
      const r = await this.peer.request<{ outcome?: { outcome?: string; optionId?: string } }>("session/request_permission", {
        sessionId: s.id,
        toolCall: {
          toolCallId: ev.toolCallId ?? ev.id,
          title: ev.title,
          kind: ev.tool?.kind ?? "other",
          status: "pending",
          ...(ev.tool?.content ? { content: ev.tool.content.map(acpToolContent) } : {}),
          ...(ev.tool?.locations ? { locations: ev.tool.locations } : {}),
          ...(ev.tool?.input !== undefined ? { rawInput: ev.tool.input } : {}),
          ...(toolMeta ? { _meta: toolMeta } : {}),
        },
        options,
        ...(obj(raw?._meta) ? { _meta: raw!._meta } : {}),
      });
      if (r.outcome?.outcome === "selected" && r.outcome.optionId) optionId = r.outcome.optionId;
    } catch (e) {
      this.log(`permission ask failed: ${(e as Error).message}`);
    }
    // Not answered (the turn was cancelled, or cmux went away): the machine's wait ends too.
    this.live?.send({ op: "permission", threadId, requestId: ev.id, optionId: optionId || "__cancel__" });
  }

  /**
   * An ask-user question: the form the harness asked for, as ACP `elicitation/create`. A
   * client that shows no forms gets the first choice field as a permission card instead.
   */
  private async askQuestion(s: Session, ev: Extract<ChatEvent, { t: "question" }>) {
    const threadId = s.threadId!;
    let action: "accept" | "decline" | "cancel" = "cancel";
    let content: Record<string, unknown> | undefined;
    try {
      if (this.elicitation) {
        const r = await this.peer.request<{ action?: string; content?: Record<string, unknown> }>("elicitation/create", {
          mode: ev.url ? "url" : "form",
          message: ev.message,
          ...(ev.url ? { url: ev.url } : { requestedSchema: schemaOf(ev.fields) }),
          ...(ev.toolCallId ? { toolCallId: ev.toolCallId } : {}),
          // The harness's own request (its schema has previews and defaults the fields leave out).
          ...obj(ev.raw),
          sessionId: s.id,
        });
        if (r.action === "accept" || r.action === "decline") action = r.action;
        if (action === "accept") content = r.content ?? {};
      } else {
        const field = ev.fields.find((f) => f.options?.length);
        if (!field) action = "decline";
        else {
          const r = await this.peer.request<{ outcome?: { outcome?: string; optionId?: string } }>("session/request_permission", {
            sessionId: s.id,
            toolCall: { toolCallId: ev.toolCallId ?? ev.id, title: [ev.message, field.title].filter(Boolean).join(": "), kind: "other", status: "pending" },
            options: field.options!.map((o) => ({ optionId: o.value, name: o.label, kind: "allow_once" })),
          });
          if (r.outcome?.outcome === "selected" && r.outcome.optionId !== undefined) {
            action = "accept";
            content = { [field.key]: field.kind === "multiselect" ? [r.outcome.optionId] : r.outcome.optionId };
          }
        }
      }
    } catch (e) {
      this.log(`question ask failed: ${(e as Error).message}`);
    }
    this.live?.send({ op: "answer", threadId, requestId: ev.id, action, ...(content ? { content } : {}) });
  }
}

// ---------- helpers ----------

/** `<agent>/<model>` as its agent and model; a bare id is a model of the chat's agent. */
export function splitModel(id: string): [AgentKind | undefined, string | undefined] {
  const slash = id.indexOf("/");
  const head = slash < 0 ? "" : id.slice(0, slash);
  if (!(AGENTS as string[]).includes(head)) return [undefined, id];
  const model = id.slice(slash + 1);
  return [head as AgentKind, model && model !== "default" ? model : undefined];
}

/** cmux names a GitHub repository to clone as the folder `github:owner/name[@ref]`. */
export function repoOf(cwd: string | undefined): RepoRef | undefined {
  const m = /^github:([\w.-]+)\/([\w.-]+?)(?:@(.+))?$/.exec(cwd ?? "");
  return m ? { owner: m[1]!, name: m[2]!, ...(m[3] ? { ref: m[3] } : {}) } : undefined;
}

/** The GitHub repository a folder on this computer is a checkout of, at its pushed branch. */
export function gitRepoOf(cwd: string | undefined): RepoRef | undefined {
  if (!cwd?.startsWith("/")) return undefined;
  const git = (...args: string[]) => {
    try {
      const r = Bun.spawnSync(["git", "-C", cwd, ...args], { stdout: "pipe", stderr: "ignore" });
      return r.exitCode === 0 ? r.stdout.toString().trim() : "";
    } catch {
      return "";
    }
  };
  const m = /github\.com[:/]([\w.-]+)\/([\w.-]+?)(?:\.git)?\/?$/.exec(git("config", "--get", "remote.origin.url"));
  if (!m) return undefined;
  // Only a branch the remote has can be cloned there.
  const upstream = git("rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}");
  const ref = upstream.startsWith("origin/") ? upstream.slice("origin/".length) : undefined;
  return { owner: m[1]!, name: m[2]!, ...(ref ? { ref } : {}) };
}

/** The most of a parent's conversation a fork's agent is given (characters); the newest is kept. */
export const MAX_FORK_CONTEXT = 120_000;

/**
 * A parent chat's conversation for its fork's agent: the person's prompts and the agent's replies in order, each
 * marked with who said it. Tool calls are named by title only (their work is on the machine the fork shares).
 * Longer than `MAX_FORK_CONTEXT`, the oldest turns go and a line says so. Undefined when nothing was said.
 */
export function forkTranscript(events: ChatEvent[], max = MAX_FORK_CONTEXT): string | undefined {
  const turns: string[] = [];
  let who: "person" | "agent" | undefined;
  const tools = new Set<string>();
  const say = (speaker: "person" | "agent", text: string) => {
    if (!text) return;
    if (who === speaker) turns[turns.length - 1] += text;
    else turns.push(`${speaker === "person" ? "Person" : "Agent"}: ${text}`);
    who = speaker;
  };
  for (const ev of events) {
    if (ev.t === "user") {
      who = undefined;
      say("person", ev.text);
      who = undefined;
    } else if (ev.t === "text" && !ev.parent) say("agent", ev.text);
    else if (ev.t === "tool" && !ev.parent && !tools.has(ev.id)) {
      tools.add(ev.id);
      turns.push(`[tool: ${ev.title.slice(0, 200)}]`);
      who = undefined;
    }
  }
  if (!turns.length) return undefined;
  const kept: string[] = [];
  let size = 0;
  for (let i = turns.length - 1; i >= 0; i--) {
    const turn = turns[i]!.length > max ? turns[i]!.slice(-max) : turns[i]!;
    if (size + turn.length > max && kept.length) break;
    kept.unshift(turn);
    size += turn.length + 2;
  }
  const cut = kept.length < turns.length ? "(The earlier part of the conversation is left out.)\n\n" : "";
  return (
    "This chat is a fork of another chat on this same machine, in the same folder: its files, installs and running processes are here. " +
    "The conversation up to the fork follows; the Agent turns are the earlier agent's. Continue from it with the next message.\n\n" +
    `<forked_conversation>\n${cut}${kept.join("\n\n")}\n</forked_conversation>`
  );
}

/**
 * A prompt's ACP content blocks as what a thread takes: the words as `text`, images and
 * embedded files as `content` parts (the machine hands them to the harness as ACP blocks
 * again). A link to a file on this computer (an attachment: cmux sends every file that is not an
 * image as a link to where it kept it) is read here and sent as a file part, since the machine
 * cannot read this computer; one too big to send stays a mention that says so, and a link that is
 * no readable file here stays the mention it was.
 * `read` reads a linked file (tests give their own).
 */
export function promptParts(blocks: unknown, read: (path: string) => LinkedFile | undefined = readLinked): { text: string; content: PromptPart[] } {
  if (typeof blocks === "string") return { text: blocks, content: [] };
  const out: string[] = [];
  const content: PromptPart[] = [];
  const nameOf = (uri: string) => decodeURIComponent(uri.replace(/[?#].*$/, "").split("/").pop() || "file");
  let sent = 0;
  for (const b of (Array.isArray(blocks) ? blocks : []) as Json[]) {
    // cmux adds context blocks about this computer and its own tool servers to every prompt.
    // Neither is true on the Cloud machine, so they stay here.
    if (((b._meta as Json | undefined)?.acpmux as Json | undefined)?.context === true) continue;
    if (b.type === "text") out.push(String(b.text ?? ""));
    else if (b.type === "image" && typeof b.data === "string") {
      content.push({ type: "image", mimeType: String(b.mimeType ?? "image/png"), data: b.data, ...(typeof b.uri === "string" ? { uri: b.uri } : {}) });
    } else if (b.type === "resource_link") {
      const uri = String(b.uri ?? "");
      const path = localPath(uri);
      const file = path ? read(path) : undefined;
      const name = typeof b.name === "string" && b.name ? b.name : nameOf(uri);
      const whole = file && (file.text !== undefined || file.data !== undefined);
      if (file && whole && sent + file.bytes <= MAX_LINKED_TOTAL) {
        sent += file.bytes;
        const mime = typeof b.mimeType === "string" ? { mimeType: b.mimeType } : {};
        content.push(file.text !== undefined ? { type: "file", name, text: file.text, ...mime } : { type: "file", name, data: file.data!, ...mime });
        out.push(`@${name}`);
      } else if (file) out.push(`@${name} (a file on the person's computer, too big to attach)`);
      // Not a file here (a folder, a path that is gone, another kind of link): a mention, as given.
      else out.push(`@${String(b.uri ?? b.name ?? "")}`);
    } else if (b.type === "resource") {
      const r = (b.resource ?? {}) as Json;
      const uri = String(r.uri ?? "");
      const mime = typeof r.mimeType === "string" ? { mimeType: r.mimeType } : {};
      if (typeof r.text === "string") content.push({ type: "file", name: nameOf(uri), text: r.text, ...(uri ? { uri } : {}), ...mime });
      else if (typeof r.blob === "string") content.push({ type: "file", name: nameOf(uri), data: r.blob, ...(uri ? { uri } : {}), ...mime });
      else out.push(`@${uri}`);
    }
  }
  return { text: out.join(""), content };
}

/** A linked file as read: its text when it is text, else its bytes in base64; neither for one too big to send. */
export type LinkedFile = { bytes: number; text?: string; data?: string };

/** The most of one linked file, and of one prompt's linked files together, that is sent to the machine. */
export const MAX_LINKED_FILE = 5 * 1024 * 1024;
export const MAX_LINKED_TOTAL = 16 * 1024 * 1024;

/** The path on this computer a link names (`file:///...`, or a bare absolute path); none for any other link. */
export function localPath(uri: string): string | undefined {
  if (uri.startsWith("/")) return uri;
  if (!/^file:\/\//i.test(uri)) return undefined;
  try {
    const url = new URL(uri);
    return url.host && url.host !== "localhost" ? undefined : decodeURIComponent(url.pathname);
  } catch {
    return undefined;
  }
}

/** Reads a linked file: a regular file, its size alone when bigger than `MAX_LINKED_FILE`; none for anything else. */
export function readLinked(path: string): LinkedFile | undefined {
  try {
    const st = statSync(path);
    if (!st.isFile()) return undefined;
    if (st.size > MAX_LINKED_FILE) return { bytes: st.size };
    const raw = readFileSync(path);
    // Text is sent as text (every harness reads it); anything with a NUL or that is not UTF-8 goes as bytes.
    if (!raw.includes(0)) {
      try {
        return { bytes: raw.length, text: new TextDecoder("utf-8", { fatal: true }).decode(raw) };
      } catch {}
    }
    return { bytes: raw.length, data: raw.toString("base64") };
  } catch {
    return undefined;
  }
}

/** The words of a prompt alone. */
export function promptText(blocks: unknown): string {
  return promptParts(blocks).text;
}

const obj = (v: unknown): Json | undefined => (v && typeof v === "object" && !Array.isArray(v) ? (v as Json) : undefined);

/** Only known modes are accepted from ACP. The platform still checks the account's actual access. */
const routeMode = (value: unknown): SessionRecord["inferenceMode"] => isInferenceMode(value) ? value : undefined;
function startingError() {
  return new RpcError(-32603, "This Cloud chat is still starting. Try again in a moment.", { retryable: true });
}

/** A server rollback can omit a saved pin, but must never change it or turn the next write into a legacy request. */
function resumeMode(saved: SessionRecord["inferenceMode"], reported: SessionRecord["inferenceMode"]) {
  if (reported !== undefined && (!isInferenceMode(reported) || (saved !== undefined && reported !== saved)))
    throw new RpcError(-32602, NEW_INFERENCE_CHAT);
  return saved ?? reported;
}
export function inferenceModeOf(p: Json): SessionRecord["inferenceMode"] {
  const mode = obj(obj(p._meta)?.acpmux)?.inferenceMode;
  if (mode === undefined) return undefined;
  if (!isInferenceMode(mode)) throw new RpcError(-32602, "Unknown inference mode");
  return mode;
}

/** Explicit acpmux chat id sent on `session/new`, `session/load` or `session/resume` (`_meta.acpmux.chatId`). */
function explicitChatOf(p: Json): string | undefined {
  const acpmux = obj(obj(p._meta)?.acpmux);
  return typeof acpmux?.chatId === "string" && acpmux.chatId ? acpmux.chatId : undefined;
}

function dropUndefined(o: Json): Json {
  return Object.fromEntries(Object.entries(o).filter(([, v]) => v !== undefined));
}

/** What the machine says when a harness refuses a pick (apps/machine/src/agents/options.ts, main.ts). */
const CONFIG_ERROR = /could not set |no settings to change/;

/** A harness's settings that are not the model, effort or mode pickers. */
function extraSettings(o: SessionOptions | undefined): ConfigOption[] {
  const taken: string[] = [OPTION.effort, OPTION.size, "model", "mode"];
  return (o?.config ?? []).filter((c) => !PICKER_CATEGORIES.includes(c.category ?? "") && !taken.includes(c.id) && c.choices.length > 0);
}

/** `_meta` with the subagent run an event belongs to, where claude-agent-acp puts it. */
function withParent(meta: Json | undefined, parent: string | undefined): Json | undefined {
  if (!parent) return meta;
  return { ...meta, claudeCode: { ...obj(meta?.claudeCode), parentToolUseId: parent } };
}

/** One piece of a tool call's content as ACP's tool call content. */
function acpToolContent(c: ToolContent): Json {
  switch (c.type) {
    case "text":
      return { type: "content", content: { type: "text", text: c.text } };
    case "image":
      return { type: "content", content: { type: "image", mimeType: c.mimeType, data: c.data } };
    case "diff":
      return { type: "diff", path: c.path, oldText: c.oldText, newText: c.newText };
    case "terminal":
      return { type: "terminal", terminalId: c.terminalId };
    case "other":
      return obj(c.raw) ?? { type: "content", content: { type: "text", text: String(c.raw) } };
  }
}

/** Question fields as the JSON schema of an ACP form elicitation (used when the harness's own schema is not at hand). */
function schemaOf(fields: QuestionField[]): Json {
  const properties: Json = {};
  for (const f of fields) {
    const choices = (f.options ?? []).map((o) => ({ const: o.value, title: o.label, ...(o.description ? { description: o.description } : {}) }));
    const base = { ...(f.title ? { title: f.title } : {}), ...(f.description ? { description: f.description } : {}) };
    if (f.kind === "multiselect") properties[f.key] = { type: "array", ...base, items: { anyOf: choices } };
    else if (f.kind === "select") properties[f.key] = { type: "string", ...base, oneOf: choices };
    else properties[f.key] = { type: f.kind === "text" ? "string" : f.kind, ...base };
  }
  return { type: "object", properties, required: fields.filter((f) => f.required).map((f) => f.key) };
}

function optionKind(id: string, label: string): string {
  const k = `${id} ${label}`.toLowerCase();
  const always = /always|session|don.t ask/.test(k);
  if (/reject|deny|no\b|cancel|decline/.test(k)) return always ? "reject_always" : "reject_once";
  return always ? "allow_always" : "allow_once";
}

/** The code of the end of a chat whose machine was deleted (server/control `MACHINE_DELETED`). */
const MACHINE_DELETED = "cloud_machine_deleted";
/** Defaults of `loadWaitMs` and `wakeWaitMs`. The control plane gives a machine that must wake 60 s twice over. */
const LOAD_WAIT_MS = 20_000;
/** How long the plan's yes, asked when a chat opened, stands for its start (bridge.ts `admitFor`). */
const ADMIT_FRESH_MS = 20_000;
/** How long a chat being reopened waits for cmux's sign-in to be readable. */
const SIGN_IN_WAIT_MS = 25_000;
const WAKE_WAIT_MS = 150_000;

const CLOUD_OFF = "Cloud is not available right now";

/**
 * Whether the backend is there and Cloud is not: switched off on it (404 `cloud_v2.off`), or an API that does not
 * carry it yet (its own 404 for a route it lacks: `route.not_found`, or an error object where Cloud answers a string).
 */
function cloudOff(e: unknown): boolean {
  return e instanceof CloudError && e.status === 404 && (e.refusal?.code === "cloud_v2.off" || e.refusal?.code === "route.not_found" || e.message === "[object Object]");
}

function cloudMessage(e: unknown, baseUrl: string, how: "token" | "account" | "signed-out" = "token"): string {
  if (e instanceof CloudError && e.status === 401) {
    if (how === "signed-out") return "Sign in to cmux to use Cloud";
    return how === "account" ? "Cloud did not accept this cmux account" : "Cloud refused the sign-in (check the token)";
  }
  if (cloudOff(e)) return CLOUD_OFF;
  if (e instanceof CloudError) return e.message;
  const m = e instanceof Error ? e.message : String(e);
  if (!/connect|ECONNREFUSED|ENOTFOUND|fetch/i.test(m)) return m;
  // Nothing answered at the address. A control plane on this computer is a developer's: its address helps. Any
  // other is said without an address or a version, which mean nothing to the person.
  return /^http:\/\/(127\.0\.0\.1|localhost|\[::1\])(:|\/|$)/.test(baseUrl) ? `Cloud is not reachable at ${baseUrl}` : CLOUD_OFF;
}
