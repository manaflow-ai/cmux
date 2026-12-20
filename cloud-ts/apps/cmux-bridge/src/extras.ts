import { existsSync } from "node:fs";
import { dirname, join } from "node:path";
import { type CloudClient, SpeculativePrewarmClient, createWorkspacePrewarmTransport } from "@cloud-ts/client";
import type { AgentKind, CreateThreadRequest, MachineInfo, MachineSize, RepoRef, ThreadInfo } from "@cloud-ts/protocol";
import type { ModelCredentials } from "@cloud-ts/protocol/ext/model-route";
import type { GithubThreadOptions } from "@cloud-ts/protocol/ext/github";
import { setPolicy } from "../../../packages/client/src/move.ts";
import { AcpmuxSocket, type LocalChats, socketPath } from "./acpmux.ts";
import { type CatalogAnswer, catalogAsk, readCatalog, references, resolveRefs } from "./catalog.ts";
import { type GithubPicker, GithubLogin, ghAccountsSoon, githubPicker, useMyGitHubLogin } from "./github.ts";
import { type MachineList, machineList, machinePick, machinesAsk, wakeForStart } from "./machines.ts";
import { hostIdOf, serveChats } from "./host.ts";
import { AutoCloud, type MoveDeps, type MoveFailure, MoveRegistry, comeBack, failureOf, movePaths, toCloud } from "./moves.ts";
import type { CloudV3Bridge } from "./cloud-v3.ts";
import { PREWARM_ASK_WAIT_MS, Prewarmer, prewarmTarget } from "./prewarm.ts";
import type { SessionRecord, SessionStore } from "./state.ts";

// What a Cloud v2 chat does beyond its turns, and the one channel the composer page has to ask
// for it. cmux's agent daemon passes a page's `session/set_config_option` on to the harness,
// whatever the option's id, and nothing else of the page's reaches a harness. So each request
// below is an option of the chat, named `cloud_...`:
//
//   cloud_move_from  <local chat id>     Move to Cloud: that chat's session continues in this one
//   cloud_move       here | here_force | here_interrupt | cloud | status      Bring Back, move again
//   cloud_policy     here | auto | cloud                                      AutoCloud
//   cloud_github     status | connect | carry | forget                        the GitHub card
//   cloud_github     picker | picker:<words>      Add project's GitHub row, before any chat: this computer's
//                                                 gh accounts and their repositories (`githubPicker`, once)
//   cloud_environment <id or name>, cloud_snapshot <id>, cloud_repo <owner/name[@ref]>,
//   cloud_env        <JSON object of variables>                               picks of the start
//   cloud_env_refs   <JSON object of names to `folder:<file>#<NAME>`>         variables read here at the start
//   cloud_catalog    list                         the account's snapshots (catalog.ts). Environments are cmux's own
//                                                 store (`cloud.environment.*`); a start only names the picked one
//   cloud_machine    <machine id>[:/folder on it]       a pick of the start: one of the person's machines
//   cloud_machines   list | resume:<id> | pause:<id> | delete:<id>            the machine list and its menu
//   cloud_prewarm    [<size>]:[<agent>]                 the person writes a Cloud draft: a standby machine for
//                                                        its start, where the backend makes them (prewarm.ts)
//   cloud_wake       typing                             the person writes this chat's next prompt: its machine,
//                                                        if it sleeps, is woken now. Said to nobody
//
// A move takes longer than a page waits for an option, so `cloud_move_from` and `cloud_move`
// answer at once and the work goes on; every answer carries where things stand in
// `_meta["cmux.cloud"]` (`move`, `moved`, `github`), and `cloud_move status` reads it again.

export const CLOUD = {
  moveFrom: "cloud_move_from",
  move: "cloud_move",
  policy: "cloud_policy",
  github: "cloud_github",
  environment: "cloud_environment",
  snapshot: "cloud_snapshot",
  repo: "cloud_repo",
  env: "cloud_env",
  folder: "cloud_folder",
  envRefs: "cloud_env_refs",
  catalog: "cloud_catalog",
  machine: "cloud_machine",
  machines: "cloud_machines",
  prewarm: "cloud_prewarm",
  wake: "cloud_wake",
  /// Included models and their data tiers (`status`), and the person's own choices: `agree` and `revoke` (that the
  /// named provider may retain and use prompts and outputs), `team:on` and `team:off` (a shared team's admin), `agree:team`
  /// (an admin's one press: the team's switch on and their own agreement).
  /// The answer is `_meta["cmux.cloud"].inference`. A page sets `agree` only on the person's own press.
  inference: "cloud_inference",
} as const;
const IDS = new Set<string>(Object.values(CLOUD));

/** The bridge's own state of one chat, as far as this file reads and writes it. */
export type ExtSession = SessionRecord & { id: string; lastSeq: number };

/** What this file needs from the bridge. */
export type BridgeHost = {
  client: CloudClient;
  store: SessionStore;
  statePath: string;
  size: MachineSize;
  /** The size a new chat gets when it picks none (the person's default size setting), where the host reads one. */
  defaultSize?(): MachineSize;
  log(line: string): void;
  persist(s: ExtSession): void;
  /** Whether a turn runs in the chat. */
  busy(s: ExtSession): boolean;
  /** Make the chat show `thread`, and draw the thread's log after `from` as its history. */
  bind(s: ExtSession, thread: ThreadInfo, from: number): Promise<void>;
  /** Tells cmux the chat's `_meta` again (a `session_info_update`): a move's start and end are said this way. */
  announce?(s: ExtSession): void;
  /** The person's model login for a chat (`key`: the chat whose connection is asked for), as a start sends it. */
  login?(key: string, agent: AgentKind, model?: string): Promise<ModelCredentials | undefined>;
  /** Notify the live socket when Mac GitHub proxy registrations change. */
  registerGithubProxy?(): void;
  /** Cloud v3 capability probe and Home/OAuth helpers (inert when `runtimes.workspace.enabled` is false). */
  cloudV3?: CloudV3Bridge;
};

type Job = { state: "moving" | "returning" | "done" | "failed"; to: "cloud" | "local"; /** When the move was asked for: names this move among the chat's. */ at?: number; error?: MoveFailure; backupRef?: string | null; skipped?: string[] };
type Env = Record<string, string | undefined>;

export class Extras {
  readonly registry: MoveRegistry;
  readonly github: GithubLogin;
  private readonly jobs = new Map<string, Job>();
  /** A picker answer (`cloud_github picker`), carried by the `meta` of that ask's answer (a few seconds, then dropped). */
  private readonly pickers = new Map<string, { at: number; picker: GithubPicker }>();
  /** A `cloud_catalog` answer, carried the same way. */
  private readonly catalogs = new Map<string, { at: number; catalog: CatalogAnswer }>();
  private readonly inferences = new Map<string, { at: number; inference: unknown }>();
  private readonly checkouts = new Map<string, { at: number; url: string }>();
  /** The machine list of a `cloud_machines` ask or of a chat told it unasked, carried the same way. */
  private readonly lists = new Map<string, { at: number; list: MachineList }>();
  private readonly auto: AutoCloud;
  private readonly prewarmer: Prewarmer;
  private readonly workspacePrewarmer: SpeculativePrewarmClient;
  private readonly deps: MoveDeps;
  private local: LocalChats | null = null;
  private hosting: { stop(): void } | null = null;

  constructor(
    private readonly host: BridgeHost,
    private readonly env: Env = process.env,
    /** Tests give the local chats directly; otherwise they are the agent daemon's. */
    local?: LocalChats,
  ) {
    const paths = movePaths(host.statePath);
    this.registry = new MoveRegistry(paths.registry);
    this.github = new GithubLogin(host.client, env, host.log, () => host.registerGithubProxy?.());
    this.prewarmer = new Prewarmer(host.client, host.log);
    this.workspacePrewarmer = new SpeculativePrewarmClient({
      cloudWorkspaceV3Enabled: false,
      debounceMs: Number(env.CMUX_CLOUD_V3_PREWARM_DEBOUNCE_MS) || 0,
      transport: createWorkspacePrewarmTransport(host.client),
    });
    this.local = local ?? null;
    const self = this;
    this.deps = {
      client: host.client,
      registry: this.registry,
      get local() {
        return self.localChats();
      },
      hostId: hostIdOf(env),
      home: env.CMUX_CLOUD_V2_HARNESS_HOME || undefined,
      size: host.size,
      ...(host.login ? { login: (key: string, agent: AgentKind, model?: string) => host.login!(key, agent, model) } : {}),
      ...(host.cloudV3 ? { cloudV3: host.cloudV3 } : {}),
      log: host.log,
    };
    this.auto = new AutoCloud(this.deps, { lockPath: paths.lock, renewMs: Number(env.CMUX_CLOUD_V2_AUTO_RENEW_MS) || undefined });
    if (env.CMUX_CLOUD_V2_AUTO !== "off") this.auto.run();
  }

  private localChats(): LocalChats {
    return (this.local ??= new AcpmuxSocket(socketPath(this.env), localAgents(this.env)));

  }

  close() {
    this.workspacePrewarmer.dispose();
    this.auto.stop();
    this.hosting?.stop();
    this.local?.close();
  }

  handles(configId: string): boolean {
    return IDS.has(configId);
  }

  // ---------- options ----------

  async setOption(s: ExtSession, id: string, value: string): Promise<void> {
    switch (id) {
      case CLOUD.moveFrom:
        return this.moveFrom(s, value);
      case CLOUD.move:
        return this.move(s, value);
      case CLOUD.policy:
        return this.policy(s, value);
      case CLOUD.github:
        return this.githubAsk(s, value);
      case CLOUD.catalog:
        this.catalogs.set(s.id, { at: Date.now(), catalog: await catalogAsk(this.host.client, value) });
        return;
      case CLOUD.inference: {
        // `checkout`, `checkout:pack_25` (an older page names a kind there: one balance, so it is not read): the
        // payment page of one pack, as the backend makes it. Refused in the backend's words where nothing is sold.
        const buy = /^checkout(?::([\w-]+))?$/.exec(value);
        if (buy) {
          const pack = buy[1]?.startsWith("pack_") ? buy[1] : "pack_10";
          const made = await this.host.client.call<{ url?: unknown }>("POST", "/v1/model-route/credits/checkout", { pack, success_url: "https://cmux.com/", cancel_url: "https://cmux.com/" });
          // Only a web page over TLS is ever handed on.
          if (typeof made?.url !== "string" || !/^https:\/\//i.test(made.url)) throw new Error("purchases are not available here");
          this.checkouts.set(s.id, { at: Date.now(), url: made.url });
          return;
        }
        // `agree:team` is a team admin's one press: the mode on for the team and their own agreement, in one request (a
        // press is spent once, so the two cannot be two asks).
        const change = { agree: { consent: true }, "agree:team": { team_enabled: true, consent: true }, revoke: { consent: false }, "team:on": { team_enabled: true }, "team:off": { team_enabled: false } }[value];
        if (!change && value !== "status") throw new Error(`cloud_inference takes status, agree, agree:team, revoke, team:on, team:off or checkout, not ${value.slice(0, 40)}`);
        if (change) await this.host.client.call("PUT", "/v1/model-route/retention", change);
        this.inferences.set(s.id, { at: Date.now(), inference: await this.host.client.call("GET", "/v1/model-route/inference") });
        return;
      }
      case CLOUD.machines:
        this.lists.set(s.id, { at: Date.now(), list: await machinesAsk(this.host.client, value) });
        return;
      case CLOUD.wake:
        // A hint: answered at once, and a refusal (a backend without the route, a machine that cannot wake) is the
        // prompt's to say when it is sent.
        if (s.threadId) void this.host.client.wake(s.threadId).catch((e: unknown) => this.host.log(`wake for typing: ${(e as Error).message}`));
        return;
      case CLOUD.prewarm: {
        // The person writes a Cloud draft: a standby for the start that follows. Said to nobody. Answered once the
        // backend has the ask (or PREWARM_ASK_WAIT_MS passed): the page asks from a session of its own and ends it
        // on the answer, which ends this process, and an ask still on its way then never arrived.
        const waitMs = Number(this.env.CMUX_CLOUD_V2_PREWARM_ASK_WAIT_MS) || PREWARM_ASK_WAIT_MS;
        const warm = (async () => {
          if (this.host.cloudV3 && (await this.host.cloudV3.workspaceEnabled())) {
            const explicitWs = value.trim().startsWith("workspace:") ? value.trim().slice("workspace:".length).trim() : "";
            const workspaceId = explicitWs || (await this.host.cloudV3.ensureHome()).workspaceId;
            this.workspacePrewarmer.setEnabled(true);
            await this.workspacePrewarmer.prewarmOnFocus(workspaceId);
            return;
          }
          const target = prewarmTarget(value);
          await this.prewarmer.warm({ size: target.size ?? this.host.defaultSize?.() ?? this.host.size, agent: target.agent ?? (this.env.CMUX_CLOUD_V2_AGENT || "claude") });
        })();
        let timer: ReturnType<typeof setTimeout> | undefined;
        await Promise.race([warm, new Promise<void>((done) => (timer = setTimeout(done, waitMs)))]);
        clearTimeout(timer);
        return;
      }
    }
    if (s.threadId) throw new Error("this pick is made before the chat starts");
    if (id === CLOUD.environment) s.start = { ...s.start, environmentId: value || undefined };
    else if (id === CLOUD.snapshot) s.start = { ...s.start, snapshot: value || undefined };
    else if (id === CLOUD.repo) s.repo = value ? repoRef(value) : undefined;
    else if (id === CLOUD.env) s.start = { ...s.start, env: value ? variables(value) : undefined };
    else if (id === CLOUD.envRefs) s.start = { ...s.start, envRefs: value ? references(value) : undefined };
    // `none`: the person picked no folder. cmux still opens the chat in some folder of this computer (its own
    // default), which is then not the chat's to bring.
    else if (id === CLOUD.folder) s.start = { ...s.start, noFolder: value === "none" || undefined };
    else if (id === CLOUD.machine) {
      const pick = machinePick(value);
      s.start = { ...s.start, machineId: pick?.machineId, machineCwd: pick?.machineCwd };
    }
    this.host.persist(s);
  }

  private run(s: ExtSession, job: Job, work: () => Promise<Partial<Job> | void>) {
    const running = this.jobs.get(s.id);
    if (running?.state === "moving" || running?.state === "returning") throw new Error("this chat is already moving");
    // The page may ask a chat only on the person's press, so it cannot poll `cloud_move status`: the move's start
    // and its end are said to the chat unasked, and the page reads them from the chat's journal. `at` names this
    // move there, so an earlier move's end is never read as this one's.
    job = { ...job, at: Date.now() };
    const set = (next: Job) => {
      this.jobs.set(s.id, next);
      this.host.announce?.(s);
    };
    set(job);
    void work().then(
      (r) => set({ ...job, ...r, state: "done" }),
      (e) => {
        this.host.log(`move failed: ${(e as Error).message}`);
        set({ ...job, state: "failed", error: failureOf(e) });
      },
    );
  }

  /** Move to Cloud, asked of the new `cloud-v2` chat the page opened for it. */
  private moveFrom(s: ExtSession, localId: string) {
    if (!localId) throw new Error("name the chat to move");
    if (s.threadId) throw new Error("this chat already runs in Cloud");
    this.run(s, { state: "moving", to: "cloud" }, async () => {
      const moved = await toCloud(this.deps, localId);
      this.registry.put({ ...moved.entry, session: s.id });
      s.movedChat = moved.entry.chatId;
      s.cwd = moved.entry.cwd;
      await this.host.bind(s, moved.thread, 0);
      this.serve();
      return { skipped: moved.skipped };
    });
  }

  private move(s: ExtSession, value: string) {
    if (value === "status") return;
    const entry = this.registry.find(s.id) ?? (s.movedChat ? this.registry.find(s.movedChat) : undefined);
    if (!entry) throw new Error("this chat started in Cloud: it has no folder or session on this computer to come back to");
    if (value === "cloud") {
      if (entry.place === "cloud") return;
      if (!entry.local) throw new Error("this chat has no local chat to move");
      return this.run(s, { state: "moving", to: "cloud" }, async () => {
        const moved = await toCloud(this.deps, entry.local!);
        this.registry.put({ ...moved.entry, session: s.id });
        // The thread is the same one: only what the local turns added is new here.
        await this.host.bind(s, moved.thread, s.lastSeq);
        return { skipped: moved.skipped };
      });
    }
    if (!/^here(_force|_interrupt)?$/.test(value)) throw new Error(`cloud_move takes here, here_force, here_interrupt, cloud or status, not ${value}`);
    if (entry.place === "local") return;
    if (this.host.busy(s) && value !== "here_interrupt") throw new Error("a turn is running in this chat; stop it, or wait for it to end, then bring the chat back");
    this.run(s, { state: "returning", to: "local" }, async () => {
      const back = await comeBack(this.deps, entry, { force: value === "here_force", interrupt: value === "here_interrupt" });
      return { backupRef: back.result.backupRef };
    });
  }

  private async policy(s: ExtSession, value: string) {
    if (value !== "here" && value !== "auto" && value !== "cloud") throw new Error(`cloud_policy takes here, auto or cloud, not ${value}`);
    const entry = this.registry.find(s.id) ?? (s.movedChat ? this.registry.find(s.movedChat) : undefined);
    if (!entry) throw new Error("this chat started in Cloud and stays there");
    const r = await setPolicy(this.host.client, entry.chatId, value);
    this.registry.put({ ...entry, policy: r.chat.policy });
    if (r.action.action === "bring_back" && value === "here") this.move(s, "here");
    if (this.env.CMUX_CLOUD_V2_AUTO !== "off") this.auto.run();
  }

  /**
   * The repository picker's answer for a chat nobody asked in: cmux's composer lists repositories before any chat
   * exists, and can start a chat but ask it nothing without the person's press. So a chat started in no folder
   * (cmux's own agent-home folder) is told at once what was kept, then what GitHub says now when that is old.
   * `tell` sends the chat's `_meta`; nothing is read for a chat in a folder.
   */
  announcePicker(s: ExtSession, cwd: string | undefined, tell: () => void): void {
    if (!cwd || !existsSync(join(cwd, ".cmux-agent-home"))) return;
    const path = join(dirname(this.host.statePath), "github-picker.json");
    const say = (picker: GithubPicker) => {
      this.pickers.set(s.id, { at: Date.now(), picker });
      tell();
      // Said once: the chat's later updates do not carry the list again.
      this.pickers.delete(s.id);
    };
    // The account's snapshots, for the Cloud options menu (catalog.ts), said once the same way.
    void readCatalog(this.host.client).then(
      (catalog) => {
        this.catalogs.set(s.id, { at: Date.now(), catalog });
        tell();
        this.catalogs.delete(s.id);
      },
      (e) => this.host.log(`catalog: ${(e as Error).message}`),
    );
    if (!useMyGitHubLogin(this.env)) {
      // Announce immediately with ZERO gh/token reads so older webviews waiting on `cloudV2Told`
      // do not block for 12 seconds waiting for a picker message that will never arrive.
      say({ accounts: [], carried: false, repos: [], truncated: false, query: null });
      return;
    }
    void (async () => {
      const preloadedAccounts = (await ghAccountsSoon(this.env)) ?? [];
      const kept = await githubPicker(this.env, null, path, true, false, { preloadedAccounts });
      if (kept.repos.length || !kept.pending) say(kept);
      if (kept.pending) {
        say(
          await githubPicker(this.env, null, path, false, false, {
            preloadedAccounts,
            onPartial: !kept.repos.length ? say : undefined,
          }),
        );
      }
    })().catch((e) => this.host.log(`github picker: ${(e as Error).message}`));
  }

  /**
   * The person's machines for a chat nobody asked in, as `announcePicker` says the repositories: the composer's
   * machine list opens with no press to spend on an ask. Only a chat in no folder is told.
   */
  announceMachines(s: ExtSession, cwd: string | undefined, tell: () => void, also?: Promise<unknown>): void {
    if (!cwd || !existsSync(join(cwd, ".cmux-agent-home"))) return;
    // Wait alongside `machineList` (bounded) for any background `GET /v1/harnesses` refresh so hidden `cloudV2Told`
    // sessions do not terminate the bridge before the backend sees the draft-open request.
    const settled = also
      ? new Promise<void>((done) => {
          const timer = setTimeout(done, 1500);
          void also.then(
            () => (clearTimeout(timer), done()),
            () => (clearTimeout(timer), done()),
          );
        })
      : Promise.resolve();
    void Promise.all([machineList(this.host.client), settled])
      .then(([list]) => {
        this.lists.set(s.id, { at: Date.now(), list });
        tell();
        this.lists.delete(s.id);
      })
      .catch((e) => this.host.log(`machines: ${(e as Error).message}`));
  }

  private async githubAsk(s: ExtSession, value: string) {
    // The repository picker asks before any chat starts: explicit user action may inspect the active github.com account.
    if (value === "picker" || value.startsWith("picker:")) {
      const picker = await githubPicker(this.env, value.slice("picker:".length).trim() || null, join(dirname(this.host.statePath), "github-picker.json"), false, true);
      this.pickers.set(s.id, { at: Date.now(), picker });
      return;
    }
    if (!s.threadId) throw new Error("the chat has not started");
    const repo = s.repo ? `${s.repo.owner}/${s.repo.name}` : null;
    if (value === "connect") await this.github.connect(s.threadId);
    else if (value === "carry") await this.github.carry(s.threadId, { repo });
    else if (value === "forget") await this.github.forget(s.threadId);
    else await this.github.status(s.threadId);
  }

  // ---------- the chat's life ----------

  /** For a new chat: the moved chat that waits for it (`moves.ts` `show`), with its thread. */
  async adopt(s: ExtSession): Promise<ThreadInfo | undefined> {
    const entry = this.registry.take(s.cwd);
    if (!entry?.threadId) return undefined;
    const thread = await this.host.client.thread(entry.threadId);
    this.registry.put({ ...entry, session: s.id });
    s.movedChat = entry.chatId;
    this.serve();
    return thread;
  }

  /** Begins what a start reads from this computer (the GitHub login and git identity), before the start asks. */
  warmStart(): void {
    this.github.warm();
  }

  /** The start's GitHub field, read without holding the bridge still (github.ts `startFieldsSoon`). */
  githubFields(): Promise<GithubThreadOptions> {
    return this.github.startFieldsSoon();
  }

  /**
   * The start's fields beyond the picks: environment, snapshot, variables, GitHub login. `github` is the GitHub
   * field when the caller read it already (`githubFields`, side by side with the start's other reads).
   */
  async startFields(s: ExtSession, github?: GithubThreadOptions): Promise<Partial<CreateThreadRequest> & GithubThreadOptions> {
    const out: Partial<CreateThreadRequest> & GithubThreadOptions = { ...(github ?? (await this.github.startFieldsSoon())) };
    if (s.start?.environmentId) out.environmentId = s.start.environmentId;
    // Variables by reference are read on this computer now; a value given outright wins. Names only are logged.
    const read = s.start?.envRefs ? resolveRefs(s.start.noFolder ? undefined : s.cwd, s.start.envRefs) : undefined;
    for (const skip of read?.skipped ?? []) this.host.log(`variable ${skip.name} not sent: ${skip.why}`);
    const env = { ...read?.values, ...s.start?.env };
    if (Object.keys(env).length) out.env = env;
    if (s.start?.machineId) {
      // One of the person's machines, picked in the composer: woken if it sleeps, and the folder on it if one was picked.
      await wakeForStart(this.host.client, s.start.machineId, this.host.log);
      out.machineId = s.start.machineId;
      if (s.start.machineCwd) out.cwd = s.start.machineCwd;
    } else if (s.start?.snapshot && !s.start.environmentId) {
      // A snapshot pick is a machine booted from it, which the thread then runs on.
      const r = await this.host.client.call<{ machine: MachineInfo }>("POST", `/v1/snapshots/${encodeURIComponent(s.start.snapshot)}/machines`, { size: s.size });
      out.machineId = r.machine.id;
    }
    return out;
  }

  started(thread: ThreadInfo, fields: GithubThreadOptions, fallbackRepo?: RepoRef) {
    const r = thread.repo ?? fallbackRepo;
    const repo = r?.owner && r?.name ? `${r.owner}/${r.name}` : null;
    this.github.started(thread.id, fields, { sessionId: thread.sessionId, repo });
    this.serve();
  }

  /** Before a prompt goes to the thread. Throws when the chat does not run in Cloud now. */
  async beforePrompt(s: ExtSession, sessionId?: string) {
    const entry = s.movedChat ? this.registry.find(s.movedChat) : undefined;
    if (entry?.place === "local") throw new Error("This chat runs on this computer now. Continue it in its local chat, or move it to Cloud again.");
    const job = this.jobs.get(s.id);
    if (job?.state === "moving" || job?.state === "returning") throw new Error("This chat is moving. Send again when the move is done.");
    const repo = s.repo?.owner && s.repo?.name ? `${s.repo.owner}/${s.repo.name}` : null;
    if (s.threadId) await this.github.refresh(s.threadId, { sessionId, repo });
  }

  /** This computer answers host calls of the person's chats once one of them runs in Cloud. */
  private serve() {
    if (this.hosting || this.env.CMUX_CLOUD_V2_HOST === "off") return;
    this.hosting = serveChats(this.host.client, this.host.store, this.registry, { hostId: this.deps.hostId, log: this.host.log });
  }

  /** What `_meta["cmux.cloud"]` says beyond the thread: the move, the chat's two faces, GitHub. */
  meta(s: ExtSession): Record<string, unknown> {
    const entry = s.movedChat ? this.registry.find(s.movedChat) : undefined;
    const job = this.jobs.get(s.id);
    const github = this.github.last(s.threadId);
    const held = this.pickers.get(s.id);
    const picker = held && Date.now() - held.at < 5000 ? held.picker : undefined;
    if (held && !picker) this.pickers.delete(s.id);
    const cataloged = this.catalogs.get(s.id);
    const catalog = cataloged && Date.now() - cataloged.at < 5000 ? cataloged.catalog : undefined;
    if (cataloged && !catalog) this.catalogs.delete(s.id);
    const asked = this.inferences.get(s.id);
    const inference = asked && Date.now() - asked.at < 5000 ? asked.inference : undefined;
    if (asked && !inference) this.inferences.delete(s.id);
    const bought = this.checkouts.get(s.id);
    const checkout = bought && Date.now() - bought.at < 5000 ? { url: bought.url } : undefined;
    if (bought && !checkout) this.checkouts.delete(s.id);
    const listed = this.lists.get(s.id);
    const machines = listed && Date.now() - listed.at < 5000 ? listed.list : undefined;
    if (listed && !machines) this.lists.delete(s.id);
    return {
      ...(inference ? { inference } : {}),
      ...(checkout ? { checkout } : {}),
      ...(machines ? { machines } : {}),
      ...(picker ? { githubPicker: picker } : {}),
      ...(catalog ? { catalog } : {}),
      ...(entry ? { moved: { chatId: entry.chatId, local: entry.local ?? null, place: entry.place, policy: entry.policy } } : {}),
      ...(job ? { move: { state: job.state, to: job.to, ...(job.at ? { at: job.at } : {}), ...(job.error ?? {}), ...(job.backupRef ? { backupRef: job.backupRef } : {}), ...(job.skipped?.length ? { skipped: job.skipped } : {}) } } : {}),
      ...(github ? { github } : {}),
    };
  }
}

/** `owner/name[@ref]`, cmux's `github:owner/name[@ref]`, or a GitHub URL. */
export function repoRef(value: string): RepoRef {
  const m = /^(?:github:|https:\/\/github\.com\/)?([\w.-]+)\/([\w.-]+?)(?:\.git)?(?:@(.+))?$/.exec(value.trim());
  if (!m) throw new Error(`a repository is owner/name, not ${value.slice(0, 80)}`);
  return { owner: m[1]!, name: m[2]!, ...(m[3] ? { ref: m[3] } : {}) };
}

/** The composer's variables: a JSON object of names to values. */
export function variables(json: string): Record<string, string> {
  let v: unknown;
  try {
    v = JSON.parse(json);
  } catch {
    throw new Error("cloud_env takes a JSON object of variable names to values");
  }
  if (!v || typeof v !== "object" || Array.isArray(v)) throw new Error("cloud_env takes a JSON object of variable names to values");
  const out: Record<string, string> = {};
  for (const [k, x] of Object.entries(v)) {
    if (!/^[A-Za-z_][A-Za-z0-9_]{0,127}$/.test(k)) throw new Error(`${k.slice(0, 40)} is not a variable name`);
    if (typeof x === "string") out[k] = x;
  }
  return out;
}

/** CMUX_CLOUD_V2_LOCAL_AGENTS (`my-profile=claude,other=codex`): the Cloud v2 agent for a harness cmux does not name by family. */
export function localAgents(env: Env): (harness: string) => AgentKind | undefined {
  const map = new Map((env.CMUX_CLOUD_V2_LOCAL_AGENTS ?? "").split(",").map((p) => p.split("=") as [string, string]));
  return (harness) => map.get(harness) as AgentKind | undefined;
}
