import { initializeAgentPath } from "./path-environment";
import type {
  Adapter,
  AgentEvent,
  AgentQuestionAnswers,
  CommandEntry,
  CommandTrigger,
  ChangedFile,
  OptionValue,
  ProviderCapabilities,
  ProviderDef,
  SessionCtx,
  SessionOption,
  SessionStatus,
} from "./types";
import { claudeAdapter } from "./adapters/claude";
import { codexAdapter } from "./adapters/codex";
import { piAdapter } from "./adapters/pi";
import { makeAcpAdapter } from "./adapters/acp";
import { attachTranscript, focusTranscriptTerminal, queuedTranscriptMessages, transcriptAdapter, type QueuedAgentMessage, type TranscriptAgent } from "./adapters/transcript";
import { resolveSessionTranscript, resolveSurfaceTranscript, transcriptAttention, type TranscriptSource } from "./transcript-sources";
import { pickAccentColor, resolveGhosttyTheme, resolveGhosttyThemeAsync, type GhosttyTheme } from "./theme";
import { agentModelCatalog, type AgentModelProviderCatalog } from "./catalog";
import { discoverHarnesses } from "./harnesses";
import type { HarnessRecommendation } from "./harness-contract";
import { harnessCatalogs } from "./harness-messages";
import { OpenCodes } from "./open-codes";
import { gitHubSlugFromRemoteURL } from "./src/githubReferences";
import { closeSync, readFileSync, readSync, statSync, watch, type FSWatcher } from "node:fs";
import { mkdir, readdir, rename, rm, stat, writeFile } from "node:fs/promises";
import { homedir } from "node:os";
import { randomBytes, timingSafeEqual } from "node:crypto";
import { basename as pathBasename, dirname, isAbsolute, join, relative, resolve } from "node:path";

function argValue(name: string): string | undefined {
  const eq = Bun.argv.find((arg) => arg.startsWith(`${name}=`));
  if (eq) return eq.slice(name.length + 1);
  const i = Bun.argv.indexOf(name);
  return i >= 0 ? Bun.argv[i + 1] : undefined;
}

const PORT = Number(argValue("--port") ?? process.env.CMUX_AGENT_CHAT_PORT ?? process.env.CMUX_AGENT_UI_PORT ?? 7739);
// Every route but /healthz lives under /<token>/ (D5: no unauthenticated
// localhost HTTP). A launcher hands its token over an inherited descriptor
// (--token-fd N); without one the server makes a per-launch token and writes
// it to an owner-only file (CMUX_AGENT_CHAT_TOKEN_FILE, default
// ~/.cmux/agent-chat/token-<port>) that `cmux-chat` reads. A token in argv or
// the environment, which other local processes can read, is refused.
function givenToken(): string {
  if (Bun.argv.some((a) => a === "--token" || a.startsWith("--token="))) {
    throw new Error("--token is refused (argv is visible to other processes); pass the token with --token-fd");
  }
  if (process.env.CMUX_AGENT_CHAT_TOKEN !== undefined) {
    throw new Error("CMUX_AGENT_CHAT_TOKEN is refused (the environment is visible to other processes); pass the token with --token-fd");
  }
  const raw = argValue("--token-fd");
  if (raw === undefined) return "";
  if (!/^[0-9]+$/.test(raw ?? "") || Number(raw) < 3) throw new Error(`--token-fd needs a descriptor number of 3 or more, got ${JSON.stringify(raw)}`);
  const fd = Number(raw);
  // One line of at most 512 bytes: a launcher that keeps its end of the pipe
  // open does not stall the start once the newline is written.
  const buf = Buffer.alloc(512);
  let len = 0;
  while (len < buf.length && !buf.subarray(0, len).includes(10)) {
    const n = readSync(fd, buf, len, buf.length - len, null);
    if (n === 0) break;
    len += n;
  }
  closeSync(fd);
  const token = buf.subarray(0, len).toString("utf8").split("\n")[0].trim();
  if (!/^[A-Za-z0-9_-]{32,256}$/.test(token)) throw new Error("--token-fd: the token must be 32-256 characters of [A-Za-z0-9_-]");
  return token;
}
const GIVEN_TOKEN = givenToken();
const AUTH_TOKEN = GIVEN_TOKEN || randomBytes(32).toString("base64url");
const AUTH_PREFIX = `/${encodeURIComponent(AUTH_TOKEN)}`;
const STATE_FILE = process.env.CMUX_AGENT_CHAT_STATE_FILE ?? "";

// The sidecar binds loopback only, but browsers can still reach loopback from
// arbitrary web origins (CSRF) and DNS rebinding defeats a bind-address check
// alone. Every request needs a Host that names this server (a loopback name
// with its own port), and a browser request (one with an Origin) must come
// from this server's own origin. Requests without an Origin (curl, Bun's
// WebSocket client, navigations) pass the Origin rule.
const LOOPBACK_HOSTS = new Set(["127.0.0.1", "localhost", "[::1]"]);

function namesThisServer(authority: string, port: number): boolean {
  try {
    const url = new URL(`http://${authority}`);
    return LOOPBACK_HOSTS.has(url.hostname) && url.port === String(port) && url.host === authority.toLowerCase();
  } catch {
    return false;
  }
}

function hasTrustedHost(req: Request, port: number): boolean {
  return namesThisServer(req.headers.get("host") ?? "", port);
}

function hasTrustedOrigin(req: Request, port: number): boolean {
  const origin = req.headers.get("origin");
  if (origin === null) return true;
  if (!origin.startsWith("http://")) return false;
  return namesThisServer(origin.slice("http://".length).replace(/\/$/, ""), port);
}

/// Constant-time equality of two path segments (the length is not secret).
function sameSegment(left: string, right: string): boolean {
  const a = Buffer.from(left);
  const b = Buffer.from(right);
  return a.length === b.length && timingSafeEqual(a, b);
}

function stripAuthPrefixWithToken(url: URL, token: string): URL | null {
  if (url.pathname === "/healthz") return url;
  const prefix = `/${encodeURIComponent(token)}`;
  const end = url.pathname.indexOf("/", 1);
  const segment = end === -1 ? url.pathname : url.pathname.slice(0, end);
  if (!token || !sameSegment(segment, prefix)) return null;
  const next = new URL(url);
  next.pathname = url.pathname.slice(prefix.length) || "/";
  return next;
}

function stripAuthPrefix(url: URL): URL | null {
  return stripAuthPrefixWithToken(url, AUTH_TOKEN);
}

/// The per-launch token file for `cmux-chat`: 0600 in a 0700 folder, replaced
/// atomically, only when the server made its own token.
async function writeTokenFile(port: number) {
  if (GIVEN_TOKEN) return;
  const path = process.env.CMUX_AGENT_CHAT_TOKEN_FILE || join(homedir(), ".cmux", "agent-chat", `token-${port}`);
  const dir = dirname(path);
  await mkdir(dir, { recursive: true, mode: 0o700 });
  const tmp = join(dir, `${pathBasename(path)}.${process.pid}.tmp`);
  // A tmp file left by a crashed server with the same pid would make `wx` fail.
  await rm(tmp, { force: true });
  await writeFile(tmp, AUTH_TOKEN + "\n", { encoding: "utf8", mode: 0o600, flag: "wx" });
  await rename(tmp, path);
}

export function stripAuthPrefixForTest(path: string, token: string): string | null {
  const stripped = stripAuthPrefixWithToken(new URL(`http://127.0.0.1${path}`), token);
  return stripped?.pathname ?? null;
}

const openCodes = new OpenCodes();

function prefixedPath(path: string): string {
  return `${AUTH_PREFIX}${path}`;
}

async function writeStateFilePath(path: string, port: number) {
  if (!path) return;
  const dir = dirname(path);
  await mkdir(dir, { recursive: true });
  const tmp = join(dir, `${pathBasename(path)}.${process.pid}.tmp`);
  // launchId lets the app match the file to ITS launch: with a stable state
  // path, a stale file from a previous sidecar (different token) must never
  // satisfy a new launch's discovery.
  const launchId = process.env.CMUX_AGENT_CHAT_LAUNCH_ID ?? null;
  await writeFile(tmp, JSON.stringify({ port, pid: process.pid, protocolVersion: 1, launchId }) + "\n", "utf8");
  await rename(tmp, path);
}

async function writeStateFile(port: number) {
  await writeStateFilePath(STATE_FILE, port);
}

export async function writeStateFileForTest(path: string, port: number) {
  await writeStateFilePath(path, port);
}

initializeAgentPath(process.env, process.platform);
const ROOT = import.meta.dir;
const DEFAULT_CWD = `${ROOT}/scratch`;
const CATALOG_TTL_MS = 10 * 60_000;
const FILES_TTL_MS = 30_000;
const FILES_LIMIT = 5_000;
const FILE_DIFF_ALLOWLIST_LIMIT = 5_000;
const MAX_SESSION_EVENTS = 5_000;
const GIT_TIMEOUT_MS = 10_000;
/// Reading one config value is fast, and this runs on the path that starts a
/// session, so an unresponsive directory gives up quickly and the session
/// starts without links rather than waiting on it.
const REPOSITORY_SLUG_TIMEOUT_MS = 2_000;
const DONE_FILES_TIMEOUT_MS = 2_000;
const TURN_BASELINE_TIMEOUT_MS = 3_000;
const MAX_TURN_BASELINES = 4;
const GEMINI_MODELS = [
  { value: "gemini-3.1-pro-preview", label: "Gemini 3.1 Pro Preview" },
  { value: "gemini-3-pro-preview", label: "Gemini 3 Pro Preview" },
  { value: "gemini-3-flash-preview", label: "Gemini 3 Flash Preview" },
  { value: "gemini-2.5-pro", label: "Gemini 2.5 Pro" },
  { value: "gemini-2.5-flash", label: "Gemini 2.5 Flash" },
  { value: "gemini-2.5-flash-lite", label: "Gemini 2.5 Flash Lite" },
];

function geminiCatalogModels(): { value: string; label: string; description?: string }[] {
  const remote = agentModelCatalog.provider("gemini");
  if (remote) return remote.models.map((model) => ({ value: model.id, label: model.label, description: model.description }));
  return agentModelCatalog.hasPayload ? [] : GEMINI_MODELS;
}

function geminiDefaultModel(): string | undefined {
  return agentModelCatalog.provider("gemini")?.defaultModel ?? (agentModelCatalog.hasPayload ? undefined : "gemini-3.1-pro-preview");
}

const PROVIDERS: ProviderDef[] = [
  { id: "claude", label: "Claude Code", adapter: "claude", cmd: ["claude"], installCommand: "npm i -g @anthropic-ai/claude-code" },
  { id: "codex", label: "Codex", adapter: "codex", cmd: ["codex"], installCommand: "npm i -g @openai/codex" },
  { id: "opencode", label: "OpenCode", adapter: "acp", cmd: ["opencode", "acp"], installCommand: "npm i -g opencode-ai" },
  // Cursor's installer makes `agent` primary and `cursor-agent` a legacy symlink; keep the repo-standard spelling here.
  { id: "cursor-agent", label: "Cursor Agent", adapter: "acp", cmd: ["cursor-agent", "acp"], installCommand: "curl https://cursor.com/install -fsS | bash" },
  { id: "goose", label: "Goose", adapter: "acp", cmd: ["goose", "acp"], installCommand: "curl -fsSL https://github.com/aaif-goose/goose/releases/download/stable/download_cli.sh | bash" },
  { id: "pi", label: "pi", adapter: "pi", cmd: ["pi"], installCommand: "npm i -g @mariozechner/pi" },
  {
    id: "gemini",
    label: "Gemini",
    adapter: "acp",
    cmd: ["gemini", "--experimental-acp"],
    autoApproveArgs: ["--yolo"],
    installCommand: "npm i -g @google/gemini-cli",
    models: geminiCatalogModels(),
    defaultModel: geminiDefaultModel(),
  },
];

/** Read-only registry access for tests; production code keeps the mutable array private. */
export function providerDefinitionsForTest(): readonly ProviderDef[] {
  return PROVIDERS;
}

const adapters = new Map<string, Adapter>();
for (const def of PROVIDERS) {
  if (def.adapter === "claude") adapters.set(def.id, claudeAdapter);
  else if (def.adapter === "codex") adapters.set(def.id, codexAdapter);
  else if (def.adapter === "pi") adapters.set(def.id, piAdapter);
  else if (def.adapter === "acp") adapters.set(def.id, makeAcpAdapter(def));
}

interface Session extends SessionCtx {
  adapter: Adapter;
  sockets: Set<Bun.ServerWebSocket<WsData>>;
  createdAt: number;
  /** Set for chat views of an agent running in a cmux terminal. */
  transcript?: {
    agent: TranscriptAgent;
    path: string;
    disposeTimer?: ReturnType<typeof setTimeout>;
    /** What the agent is waiting on in the terminal (permission, question), if anything. */
    attention?: string | null;
    /** cmux agent messages waiting for the agent, and when they were last read. */
    queuedMessages?: QueuedAgentMessage[];
    queuedCheckedAt?: number;
    queuedInflight?: boolean;
    queuedReadFailed?: boolean;
  };
}
interface WsData {
  subscribed: string | null;
}

const sessions = new Map<string, Session>();
const allSockets = new Set<Bun.ServerWebSocket<WsData>>();
let fileTheme = resolveGhosttyTheme();
let cmuxThemeOverride: GhosttyTheme | null = null;
let currentTheme = fileTheme;
const startRequests = new Map<string, { promise: Promise<Session>; settledAt?: number; stopped?: boolean; session?: Session }>();
const startRequestSessions = new Map<string, { session: Session; stopped?: boolean }>();
const sessionActionRequests = new Map<string, { createdAt: number; promise: Promise<Session> }>();
type AttributionMode = "new-turn" | "current-turn";
type InternalDoneEvent = Extract<AgentEvent, { kind: "done" }> & { generation?: number };
const optionCatalog = new Map<string, {
  options: SessionOption[];
  fetchedAt: number;
  refreshing?: Promise<SessionOption[]>;
}>();
const commandCatalog = new Map<string, {
  groups: { trigger: CommandTrigger; commands: CommandEntry[] }[];
  fetchedAt: number;
  refreshing?: Promise<{ trigger: CommandTrigger; commands: CommandEntry[] }[]>;
}>();
const fileCatalog = new Map<string, { files: string[]; fetchedAt: number; refreshing?: Promise<string[]> }>();

// The cwd-keyed catalogs grow one entry per directory ever chatted in; in the
// long-lived launchd sidecar that is unbounded. Evict the stalest settled
// entries beyond a small cap (in-flight refreshes are skipped).
const MAX_CWD_CATALOG_ENTRIES = 64;
const START_REQUEST_TTL_MS = 60_000;
function pruneCwdCatalog(map: Map<string, { fetchedAt: number; refreshing?: Promise<unknown> }>) {
  while (map.size > MAX_CWD_CATALOG_ENTRIES) {
    let oldestKey: string | null = null;
    let oldestAt = Infinity;
    for (const [key, entry] of map) {
      if (entry.refreshing) continue;
      if (entry.fetchedAt < oldestAt) {
        oldestAt = entry.fetchedAt;
        oldestKey = key;
      }
    }
    if (oldestKey === null) return;
    map.delete(oldestKey);
  }
}

function pruneStartRequests() {
  const now = Date.now();
  for (const [key, entry] of startRequests) {
    if (entry.settledAt !== undefined && now - entry.settledAt > START_REQUEST_TTL_MS) startRequests.delete(key);
  }
}
function pruneSessionActionRequests() {
  const now = Date.now();
  for (const [key, entry] of sessionActionRequests) {
    if (now - entry.createdAt > START_REQUEST_TTL_MS) sessionActionRequests.delete(key);
  }
}
const keyConfig = await readKeyConfig();

function sessionSummary(s: Session) {
  return {
    id: s.id,
    provider: s.provider,
    cwd: s.cwd,
    title: s.title,
    status: s.status,
    createdAt: s.createdAt,
    conversationId: s.conversationId,
    parentSessionId: s.parentSessionId,
    parentConversationId: s.parentConversationId,
    startRequestId: s.startRequestId,
    capabilities: s.transcript ? s.adapter.capabilities : capabilitiesFor(s.provider),
    ...(s.transcript ? {
      mode: "transcript" as const,
      historyLoading: s.internal.transcriptHistoryLoading === true,
      historyRevision: Number(s.internal.historyRevision ?? 0),
      attention: s.transcript.attention ?? null,
      queuedMessages: s.transcript.queuedMessages ?? [],
    } : {}),
  };
}

export function stripQueuedMessages(summary: Record<string, unknown>): Record<string, unknown> {
  const { queuedMessages: _queuedMessages, ...withoutQueuedMessages } = summary;
  return withoutQueuedMessages;
}

function sessionListSummary(s: Session) {
  return stripQueuedMessages(sessionSummary(s));
}

function capabilitiesFor(provider: string): ProviderCapabilities {
  return adapters.get(provider)?.capabilities ?? { options: [], triggers: [] };
}

function capabilitiesMap(): Record<string, ProviderCapabilities> {
  return Object.fromEntries(PROVIDERS.map((p) => [p.id, capabilitiesFor(p.id)]));
}

/**
 * Build the server-side harness choices consumed by the command palette and
 * other clients. The resolver is injectable so this stays deterministic in
 * tests and callers can provide a cached installation probe.
 */
export function harnessRecommendations(
  providers: ProviderDef[] = PROVIDERS,
  isInstalled: (provider: ProviderDef) => boolean = (provider) => Boolean(Bun.which(provider.cmd?.[0] ?? provider.id, { PATH: process.env.PATH })),
  triggersFor: (provider: ProviderDef) => CommandTrigger[] = (provider) => capabilitiesFor(provider.id).triggers,
): HarnessRecommendation[] {
  return providers
    .map((provider) => {
      const installed = isInstalled(provider);
      return {
        id: provider.id,
        label: provider.label,
        installed,
        priority: installed ? 0 : 1,
        triggers: triggersFor(provider),
        kind: "provider" as const,
        provider: provider.id,
        tags: [],
        reason: installed
          ? { id: "installed" as const }
          : provider.installCommand
            ? { id: "install" as const, params: { command: provider.installCommand } }
            : { id: "missing" as const },
        ...(provider.installCommand ? { installCommand: provider.installCommand } : {}),
      };
    })
    .sort((a, b) => a.priority - b.priority || a.label.localeCompare(b.label));
}

function providerInfo(p: ProviderDef) {
  return {
    id: p.id,
    label: p.label,
    // Bun.which ignores runtime process.env.PATH mutations (it reads the
    // process's original environ), so pass the prepended PATH explicitly or
    // every provider reads as uninstalled under launchd's minimal PATH.
    installed: Boolean(Bun.which(p.cmd?.[0] ?? p.id, { PATH: process.env.PATH })),
    installCommand: p.installCommand,
  };
}

function broadcastSessions() {
  const payload = JSON.stringify({
    kind: "sessions",
    // Queued message bodies go only to the session's own page.
    sessions: [...sessions.values()].sort((a, b) => b.createdAt - a.createdAt).map(sessionListSummary),
  });
  for (const ws of allSockets) ws.send(payload);
}

function syncCatalogProviderDefs() {
  const gemini = PROVIDERS.find((provider) => provider.id === "gemini");
  if (!gemini) return;
  gemini.models = geminiCatalogModels();
  gemini.defaultModel = geminiDefaultModel();
}

async function applyAgentModelCatalog() {
  syncCatalogProviderDefs();
  const cwd = process.env.CMUX_AGENT_UI_CWD ?? DEFAULT_CWD;
  const providers = ["claude", "codex", "gemini"];
  const options = new Map<string, SessionOption[]>();
  await Promise.all(providers.map(async (provider) => {
    optionCatalog.delete(provider);
    try {
      options.set(provider, await refreshCatalog(provider, cwd));
    } catch {
      options.set(provider, mergeRemoteModelOptions(provider, fallbackOptions(provider)));
    }
  }));
  for (const [provider, providerOptions] of options) {
    const payload = JSON.stringify({ kind: "options-list", provider, options: providerOptions });
    for (const ws of allSockets) ws.send(payload);
  }
  for (const sess of sessions.values()) {
    if (!providers.includes(sess.provider)) continue;
    sess.seedOptions = options.get(sess.provider);
    sess.adapter.refreshOptions?.(sess).catch(() => {});
  }
}

function createSession(
  provider: string,
  cwd: string,
  autoApprove: boolean,
  title: string,
  startOptions: Record<string, OptionValue> = {},
  lineage: {
    conversationId?: string;
    parentSessionId?: string;
    parentConversationId?: string;
    startRequestId?: string;
  } = {},
  override: { id?: string; adapter?: Adapter } = {},
): Session {
  const adapter = override.adapter ?? adapters.get(provider);
  if (!adapter) throw new Error(`unknown provider: ${provider}`);
  const id = override.id ?? crypto.randomUUID().slice(0, 8);
  const sess: Session = {
    id,
    provider,
    cwd,
    title,
    conversationId: lineage.conversationId ?? crypto.randomUUID(),
    parentSessionId: lineage.parentSessionId,
    parentConversationId: lineage.parentConversationId,
    startRequestId: lineage.startRequestId,
    autoApprove,
    startOptions,
    seedOptions: optionCatalog.get(provider)?.options,
    status: "idle",
    events: [],
    internal: {},
    adapter,
    sockets: new Set(),
    createdAt: Date.now(),
    emit(evt: AgentEvent) {
      if (evt.kind === "done") {
        emitDoneAfterFiles(sess, evt);
        return;
      }
      emitSessionEvent(sess, evt);
    },
    resetHistory() {
      resetSessionHistory(sess);
    },
    setStatus(status: SessionStatus) {
      const pendingDone = sess.internal.pendingDoneEmit as Promise<void> | undefined;
      if (status === "idle" && pendingDone) {
        const pendingGeneration = Number(sess.internal.pendingDoneGeneration ?? sess.internal.turnGeneration ?? 0);
        pendingDone.finally(() => {
          if (Number(sess.internal.turnGeneration ?? 0) === pendingGeneration) sess.setStatus(status);
        });
        return;
      }
      if (sess.status === status) return;
      sess.status = status;
      const payload = JSON.stringify({ kind: "session-status", sessionId: id, status });
      for (const ws of sess.sockets) ws.send(payload);
      broadcastSessions();
    },
  };
  sessions.set(id, sess);
  broadcastSessions();
  return sess;
}

function emitRouting(
  sess: Session,
  input: Omit<Extract<AgentEvent, { kind: "routing" }>, "kind" | "conversationId"> & { conversationId?: string },
) {
  sess.emit({
    kind: "routing",
    ...input,
    conversationId: input.conversationId ?? sess.conversationId ?? sess.id,
  });
}

function emitSessionEvent(sess: Session, evt: AgentEvent) {
  const storedEvent = withSessionEventId(sess, evt);
  const generation = currentAttributionGeneration(sess);
  const generations = eventGenerations(sess);
  recordSessionEventSideEffects(sess, storedEvent);
  sess.events.push(storedEvent);
  generations.push(generation);
  capSessionEvents(sess);
  // The first transcript tail is parsed in chunks. Keep those chunks in the
  // server-side history, but send one snapshot after the initial read so an
  // opening chat does not re-render once per megabyte.
  if (sess.internal.transcriptHistoryLoading === true) return;
  broadcastSessionEvent(sess, storedEvent);
}

function withSessionEventId(sess: Session, evt: AgentEvent): AgentEvent {
  return evt.eventId ? evt : { ...evt, eventId: nextSessionEventId(sess) };
}

function nextSessionEventId(sess: Session): string {
  const next = Number(sess.internal.nextEventId ?? 0) + 1;
  sess.internal.nextEventId = next;
  return `${sess.id}:${next}`;
}

function recordSessionEventSideEffects(sess: Session, evt: AgentEvent) {
  if (evt.kind === "files-changed") recordFileDiffAllowlist(sess, evt.files);
}

function eventGenerations(sess: Session): number[] {
  let generations = sess.internal.eventGenerations as number[] | undefined;
  if (!generations || generations.length !== sess.events.length) {
    generations = sess.events.map(() => 0);
    sess.internal.eventGenerations = generations;
  }
  return generations;
}

function capSessionEvents(sess: Session) {
  const generations = eventGenerations(sess);
  // Long agent streams accumulate thousands of retained events in this
  // long-lived process; cap the replayable transcript per session.
  if (sess.events.length > MAX_SESSION_EVENTS) {
    const drop = sess.events.length - MAX_SESSION_EVENTS;
    const dropped = sess.events.splice(0, drop);
    const droppedGenerations = generations.splice(0, drop);
    // A question still waiting for an answer outlives the cap, so a page
    // that reconnects shows it again.
    const kept = waitingQuestionIndexes(dropped, sess.events);
    sess.events.unshift(...kept.map((i) => dropped[i]));
    generations.unshift(...kept.map((i) => droppedGenerations[i]));
    if (sess.events[0]?.kind !== "status" || !sess.events[0].text.startsWith("(transcript truncated")) {
      sess.events.unshift({ kind: "status", text: "(transcript truncated: older events dropped)", eventId: nextSessionEventId(sess) });
      generations.unshift(generations[0] ?? 0);
    }
  }
}

/** Indexes of `dropped` question events that nothing in `dropped` or `rest` resolved. */
export function waitingQuestionIndexes(dropped: readonly AgentEvent[], rest: readonly AgentEvent[]): number[] {
  const resolved = new Set<string>();
  for (const evt of [...dropped, ...rest]) {
    if (evt.kind === "question-resolved") resolved.add(evt.questionId);
  }
  const out: number[] = [];
  dropped.forEach((evt, i) => {
    if (evt.kind === "question" && !resolved.has(evt.questionId)) out.push(i);
  });
  return out;
}

function broadcastSessionEvent(sess: Session, evt: AgentEvent) {
  const payload = JSON.stringify({ kind: "event", sessionId: sess.id, evt });
  for (const ws of sess.sockets) ws.send(payload);
}

function broadcastSessionHistory(sess: Session) {
  const payload = JSON.stringify({
    kind: "history",
    sessionId: sess.id,
    session: sessionSummary(sess),
    events: sess.events,
  });
  for (const ws of sess.sockets) ws.send(payload);
}

export function resetSessionHistory(sess: Session) {
  sess.events.length = 0;
  delete sess.internal.eventGenerations;
  sess.internal.historyRevision = Number(sess.internal.historyRevision ?? 0) + 1;
  broadcastSessionHistory(sess);
}

function activeAttributionGenerations(sess: Session): number[] {
  let generations = sess.internal.activeTurnGenerations as number[] | undefined;
  if (!generations) {
    generations = [];
    sess.internal.activeTurnGenerations = generations;
  }
  return generations;
}

function syncActiveAttributionGeneration(sess: Session) {
  const generation = activeAttributionGenerations(sess)[0];
  if (generation) sess.internal.activeTurnGeneration = generation;
  else delete sess.internal.activeTurnGeneration;
}

function activeAttributionGeneration(sess: Session): number | undefined {
  const generations = activeAttributionGenerations(sess);
  return generations[0] ?? (typeof sess.internal.activeTurnGeneration === "number" ? sess.internal.activeTurnGeneration : undefined);
}

function currentAttributionGeneration(sess: Session): number {
  return activeAttributionGeneration(sess) ?? 0;
}

function beginAttributionTurn(sess: Session, generation: number) {
  activeAttributionGenerations(sess).push(generation);
  syncActiveAttributionGeneration(sess);
}

function finishAttributionTurn(sess: Session, generation: number) {
  const generations = activeAttributionGenerations(sess);
  const index = generations.indexOf(generation);
  if (index >= 0) generations.splice(index, 1);
  syncActiveAttributionGeneration(sess);
}

function adapterAttributionMode(sess: Session): AttributionMode {
  const fn = (sess.adapter as Adapter & { attributionMode?: (sess: SessionCtx) => AttributionMode }).attributionMode;
  return fn?.(sess) ?? "new-turn";
}

function publicDoneEvent(evt: InternalDoneEvent): Extract<AgentEvent, { kind: "done" }> {
  const { generation: _generation, ...publicEvt } = evt;
  return publicEvt;
}

export function insertDeferredTurnEvents(events: AgentEvent[], generations: number[], generation: number, finalEvents: AgentEvent[]): { insertedAt: number; dropped: boolean } {
  if (!finalEvents.length) return { insertedAt: events.length, dropped: false };
  if (events.some((evt, index) => generations[index] === generation && evt.kind === "done")) {
    return { insertedAt: events.length, dropped: true };
  }
  let insertedAt = events.length;
  for (let i = 0; i < events.length; i++) {
    if (generations[i] > generation && events[i].kind === "user") {
      insertedAt = i;
      break;
    }
  }
  events.splice(insertedAt, 0, ...finalEvents);
  generations.splice(insertedAt, 0, ...finalEvents.map(() => generation));
  return { insertedAt, dropped: false };
}

function emitDoneAfterFiles(sess: Session, evt: InternalDoneEvent) {
  const generation = typeof evt.generation === "number" ? evt.generation : 0;
  const publicEvt = publicDoneEvent(evt);
  if (!generation) {
    emitSessionEvent(sess, publicEvt);
    return;
  }
  const previousAttribution = sess.internal.filesAttributionRunning as Promise<void> | undefined;
  const pending = (async () => {
    if (previousAttribution) await previousAttribution.catch(() => {});
    const finalEvents: AgentEvent[] = [];
    const fileEvents = await filesChangedEvents(sess, generation, DONE_FILES_TIMEOUT_MS).catch((err) => {
      console.error("[agent-chat] files-changed failed", err);
      return [] as AgentEvent[];
    });
    finalEvents.push(...fileEvents);
    finalEvents.push(publicEvt);
    const storedFinalEvents = finalEvents.map((finalEvt) => withSessionEventId(sess, finalEvt));
    const oldLength = sess.events.length;
    const result = insertDeferredTurnEvents(sess.events, eventGenerations(sess), generation, storedFinalEvents);
    if (result.dropped) return;
    for (const finalEvt of storedFinalEvents) recordSessionEventSideEffects(sess, finalEvt);
    capSessionEvents(sess);
    if (result.insertedAt >= oldLength) {
      for (const finalEvt of storedFinalEvents) broadcastSessionEvent(sess, finalEvt);
    } else {
      broadcastSessionHistory(sess);
    }
  })();
  sess.internal.pendingDoneEmit = pending;
  sess.internal.pendingDoneGeneration = generation;
  sess.internal.filesAttributionRunning = pending;
  pending.finally(() => {
    finishAttributionTurn(sess, generation);
    if (sess.internal.pendingDoneEmit === pending) delete sess.internal.pendingDoneEmit;
    if (sess.internal.pendingDoneGeneration === generation) delete sess.internal.pendingDoneGeneration;
    if (sess.internal.filesAttributionRunning === pending) delete sess.internal.filesAttributionRunning;
  });
}

function sendPrompt(sess: Session, prompt: string, requestId = crypto.randomUUID()) {
  if (sess.transcript) {
    // Typed into the terminal's agent; the transcript records the prompt, so
    // there is no turn generation to unwind and no "done" to emit. The send
    // can still reject (a replaced agent process, a failed spawn), and that
    // has to reach the user rather than becoming an unhandled rejection.
    Promise.resolve(sess.adapter.send(sess, prompt)).catch((err) => {
      console.error("[agent-chat] send failed", err);
      sess.emit({ kind: "error", message: safeErrorMessage("send", err) });
    });
    return;
  }
  emitRouting(sess, { phase: "started", requestId, attempt: 1, provider: sess.provider });
  const activeGeneration = activeAttributionGeneration(sess);
  if (adapterAttributionMode(sess) === "current-turn" && activeGeneration) {
    sess.emit({ kind: "user", text: prompt });
    Promise.resolve((sess.adapter.send as any)(sess, prompt, activeGeneration)).catch((err) => {
      console.error("[agent-chat] send failed", err);
      sess.emit({ kind: "error", message: safeErrorMessage("send", err) });
      sess.emit({ kind: "done", generation: activeGeneration } as any);
      sess.setStatus("idle");
    });
    return;
  }
  const generation = Number(sess.internal.turnGeneration ?? 0) + 1;
  sess.internal.turnGeneration = generation;
  beginAttributionTurn(sess, generation);
  const baselines = turnBaselines(sess);
  const baseline = captureDirtyBaseline(sess.cwd, TURN_BASELINE_TIMEOUT_MS).catch((err) => ({
    files: new Map<string, DirtyPathState>(),
    failed: String(err instanceof Error ? err.message : err),
  }));
  baselines.set(generation, baseline);
  pruneTurnBaselines(baselines);
  sess.emit({ kind: "user", text: prompt });
  // Conscious tradeoff: the prompt dispatches IMMEDIATELY and the baseline
  // captures concurrently. Gating send on capture cost up to ~3.5s per
  // message in large dirty repos (the primary chat path); the price of not
  // gating is that files the agent edits within the capture window may be
  // absorbed into the baseline and omitted from the cosmetic files-changed
  // block. Turn completion still awaits the stored baseline promise.
  Promise.resolve((sess.adapter.send as any)(sess, prompt, generation)).catch((err) => {
    console.error("[agent-chat] send failed", err);
    sess.emit({ kind: "error", message: safeErrorMessage("send", err) });
    // The UI treats "done" as the turn boundary; without it a failed send
    // leaves an open streaming block with no footer.
    sess.emit({ kind: "done", generation } as any);
    sess.setStatus("idle");
  });
}

// Transcript views are keyed by the agent's own session id so a reload after
// a sidecar restart can re-resolve the same view from the hook stores.
const TRANSCRIPT_SESSION_PREFIX = "t-";
const TRANSCRIPT_IDLE_DISPOSE_MS = 5 * 60_000;

function transcriptSessionId(source: TranscriptSource): string {
  return `${TRANSCRIPT_SESSION_PREFIX}${source.sessionId}`;
}

function transcriptTitle(source: TranscriptSource): string {
  const label = source.agent === "codex" ? "Codex" : "Claude Code";
  return source.cwd ? `${label} · ${pathBasename(source.cwd)}` : label;
}

function ensureTranscriptSession(source: TranscriptSource): Session {
  const id = transcriptSessionId(source);
  const existing = sessions.get(id);
  if (existing?.transcript?.path === source.path) {
    // A resumed agent can keep its transcript in another surface; focus,
    // sends and queued-message reads must follow it.
    existing.internal.transcriptTarget = { agentSessionId: source.sessionId, surfaceId: source.surfaceId };
    return existing;
  }
  if (existing?.transcript) {
    // The agent's transcript moved (for example a resolved fallback path):
    // re-point the same session so open pages stay subscribed.
    existing.adapter.dispose(existing);
    existing.transcript.path = source.path;
    existing.internal.transcriptHistoryLoading = true;
    existing.internal.transcriptTarget = { agentSessionId: source.sessionId, surfaceId: source.surfaceId };
    startTranscriptTail(existing, source);
    resetSessionHistory(existing);
    return existing;
  }
  const sess = createSession(source.agent, source.cwd ?? DEFAULT_CWD, false, transcriptTitle(source), {}, {}, {
    id,
    adapter: transcriptAdapter,
  });
  sess.transcript = { agent: source.agent, path: source.path };
  sess.internal.transcriptHistoryLoading = true;
  sess.internal.transcriptTarget = { agentSessionId: source.sessionId, surfaceId: source.surfaceId };
  startTranscriptTail(sess, source);
  return sess;
}

function startTranscriptTail(sess: Session, source: TranscriptSource) {
  attachTranscript(sess, source.agent, source.path, (title) => {
    if (sess.title === title) return;
    sess.title = title;
    broadcastSessions();
    const payload = JSON.stringify({ kind: "session-title", sessionId: sess.id, title });
    for (const ws of sess.sockets) ws.send(payload);
  }, {
    onTick: () => refreshTranscriptAttention(sess, source),
    onInitialLoad: () => {
      if (!sess.transcript) return;
      sess.internal.transcriptHistoryLoading = false;
      broadcastSessionHistory(sess);
    },
  });
  // Seed attention before the first history replay. Hook state is independent
  // of the JSONL transcript, so a reload while a terminal is waiting can have
  // no file tick to trigger the callback.
  refreshTranscriptAttention(sess, source);
}

// Permission prompts, questions, and pickers live in the terminal and are not
// in the transcript until answered; the hook store says when the agent waits.
function refreshTranscriptAttention(sess: Session, source: TranscriptSource) {
  if (!sess.transcript) return;
  if (sess.sockets.size) refreshQueuedMessages(sess);
  const attention = transcriptAttention(source.agent, source.sessionId);
  if ((sess.transcript.attention ?? null) === attention) return;
  sess.transcript.attention = attention;
  if (!sess.sockets.size) return;
  const payload = JSON.stringify({ kind: "session-attention", sessionId: sess.id, attention });
  for (const ws of sess.sockets) ws.send(payload);
}

// Queued cmux agent messages live in the app, not the transcript. Each read
// spawns the CLI, so it runs at most every couple of seconds while a page is
// open; delivered messages then appear in the transcript itself.
const QUEUED_MESSAGES_REFRESH_MS = 2_000;
// After a failed read (an app without the method, or a busy app), wait longer.
const QUEUED_MESSAGES_RETRY_MS = 30_000;

function refreshQueuedMessages(sess: Session) {
  const transcript = sess.transcript;
  if (!transcript || transcript.queuedInflight) return;
  const now = Date.now();
  const interval = transcript.queuedReadFailed ? QUEUED_MESSAGES_RETRY_MS : QUEUED_MESSAGES_REFRESH_MS;
  if (transcript.queuedCheckedAt && now - transcript.queuedCheckedAt < interval) return;
  transcript.queuedCheckedAt = now;
  transcript.queuedInflight = true;
  void queuedTranscriptMessages(sess)
    .then((messages) => {
      transcript.queuedReadFailed = messages === undefined;
      if (messages === undefined) return;
      if (JSON.stringify(transcript.queuedMessages ?? []) === JSON.stringify(messages)) return;
      transcript.queuedMessages = messages;
      const payload = JSON.stringify({ kind: "session-queued-messages", sessionId: sess.id, messages });
      for (const ws of sess.sockets) ws.send(payload);
    })
    .catch(() => {
      transcript.queuedReadFailed = true;
    })
    .finally(() => {
      transcript.queuedInflight = false;
    });
}

function refreshExistingTranscriptSession(sess: Session): Session {
  if (!sess.transcript) return sess;
  const target = sess.internal.transcriptTarget as { agentSessionId?: string } | undefined;
  if (!target?.agentSessionId) return sess;
  const source = resolveSessionTranscript(target.agentSessionId);
  if (!source) return sess;
  const refreshed = ensureTranscriptSession(source);
  refreshTranscriptAttention(refreshed, source);
  return refreshed;
}

function resolveTranscriptSessionById(id: string): Session | undefined {
  if (!id.startsWith(TRANSCRIPT_SESSION_PREFIX)) return undefined;
  const source = resolveSessionTranscript(id.slice(TRANSCRIPT_SESSION_PREFIX.length));
  return source ? ensureTranscriptSession(source) : undefined;
}

function cancelTranscriptDispose(sess: Session) {
  if (sess.transcript?.disposeTimer) clearTimeout(sess.transcript.disposeTimer);
  if (sess.transcript) sess.transcript.disposeTimer = undefined;
}

// A transcript view with no open page stops tailing after a grace period; the
// next visit re-resolves it from the hook stores.
function scheduleTranscriptDispose(sess: Session) {
  if (!sess.transcript || sess.sockets.size) return;
  cancelTranscriptDispose(sess);
  sess.transcript.disposeTimer = setTimeout(() => {
    if (sess.sockets.size || sessions.get(sess.id) !== sess) return;
    sess.adapter.dispose(sess);
    sessions.delete(sess.id);
    broadcastSessions();
  }, TRANSCRIPT_IDLE_DISPOSE_MS);
}

function transcriptNotFoundPage(): Response {
  const body = `<!doctype html><meta charset="utf-8"><title>No agent session</title>
<body style="font:14px -apple-system,sans-serif;padding:32px;color:#888;background:transparent">
<p>No Claude Code or Codex session is recorded for this terminal yet.</p>
<p>Start the agent in the terminal (cmux hooks must be enabled), then reopen the chat view.</p></body>`;
  return new Response(body, { status: 404, headers: { "content-type": "text/html; charset=utf-8" } });
}

function refreshSession(sess: Session) {
  Promise.resolve(sess.adapter.refreshOptions?.(sess)).catch((err) => {
    console.error("[agent-chat] refresh-options failed", err);
    sess.emit({ kind: "error", message: safeErrorMessage("list-options", err) });
  });
}

async function forkSession(source: Session, reason = "fork"): Promise<Session> {
  if (source.status === "running") {
    throw new Error("cannot continue elsewhere while a turn is running");
  }
  if (!source.adapter.forkSession) throw new Error(`${source.provider} does not support fork`);
  await assertCwd(source.cwd);
  const fork = createSession(source.provider, source.cwd, source.autoApprove, source.title, { ...source.startOptions }, {
    parentSessionId: source.id,
    parentConversationId: source.conversationId,
  });
  fork.events = source.events.slice();
  rebuildFileDiffAllowlist(fork);
  try {
    await source.adapter.forkSession(source, fork);
    emitRouting(fork, {
      phase: "handoff",
      requestId: crypto.randomUUID(),
      attempt: 1,
      parentSessionId: source.id,
      parentConversationId: source.conversationId,
      provider: fork.provider,
      reason,
      handoffMode: "native_fork",
    });
    refreshSession(fork);
    return fork;
  } catch (err) {
    fork.adapter.dispose(fork);
    sessions.delete(fork.id);
    broadcastSessions();
    throw err;
  }
}

/**
 * User-facing continuation. This is deliberately separate from the legacy
 * `fork` operation: callers can distinguish an intentional handoff from a
 * branching experiment while both use the provider-native context transfer.
 */
async function handoffSession(source: Session): Promise<Session> {
  return forkSession(source, "user_handoff");
}

async function checkCwd(cwd: string): Promise<{ ok: boolean; message?: string; repositorySlug?: string }> {
  try {
    const s = await stat(cwd);
    if (s.isDirectory()) {
      const repositorySlug = await gitHubRepositorySlug(cwd);
      return repositorySlug ? { ok: true, repositorySlug } : { ok: true };
    }
  } catch {
    // Fall through to the stable user-facing message.
  }
  return { ok: false, message: `working directory does not exist: ${cwd}` };
}

/// The `owner/name` GitHub repository a directory's `origin` remote names.
///
/// The transcript uses this to resolve bare references such as `#847`. A
/// directory outside a repository, or one whose `origin` is not on github.com,
/// has no slug, and those references then stay text rather than guessing.
/// How long a slug is trusted before `git` is asked again.
///
/// A directory that has a remote keeps it, so the answer is reused for a long
/// while. A directory that has none is a different case: an agent that runs
/// `git init` and `git remote add` in the session directory would otherwise
/// never get links until the server restarts, so a miss is only held briefly.
const REPOSITORY_SLUG_TTL_MS = 10 * 60_000;
const REPOSITORY_SLUG_MISS_TTL_MS = 30_000;
/// `check-cwd` takes any directory the client names, so the map is bounded and
/// the oldest entry is dropped rather than letting it grow for the process
/// lifetime.
const REPOSITORY_SLUG_CACHE_MAX = 256;
const repositorySlugCache = new Map<string, { slug: string | null; expiresAt: number }>();
/// Concurrent `check-cwd` messages for the same directory share one `git` run.
const repositorySlugInFlight = new Map<string, Promise<string | null>>();

async function gitHubRepositorySlug(cwd: string): Promise<string | null> {
  const cached = repositorySlugCache.get(cwd);
  if (cached && cached.expiresAt > Date.now()) return cached.slug;
  const inFlight = repositorySlugInFlight.get(cwd);
  if (inFlight) return inFlight;
  const pending = readRepositorySlug(cwd).finally(() => repositorySlugInFlight.delete(cwd));
  repositorySlugInFlight.set(cwd, pending);
  return pending;
}

async function readRepositorySlug(cwd: string): Promise<string | null> {
  let slug: string | null = null;
  try {
    const remote = await gitOutput(cwd, ["config", "--get", "remote.origin.url"], 4_000, REPOSITORY_SLUG_TIMEOUT_MS);
    slug = gitHubSlugFromRemoteURL(remote);
  } catch {
    // Not a repository, no origin, or git was too slow. All mean no slug.
  }
  repositorySlugCache.delete(cwd);
  repositorySlugCache.set(cwd, {
    slug,
    expiresAt: Date.now() + (slug ? REPOSITORY_SLUG_TTL_MS : REPOSITORY_SLUG_MISS_TTL_MS),
  });
  while (repositorySlugCache.size > REPOSITORY_SLUG_CACHE_MAX) {
    const oldest = repositorySlugCache.keys().next();
    if (oldest.done) break;
    repositorySlugCache.delete(oldest.value);
  }
  return slug;
}

async function assertCwd(cwd: string) {
  const res = await checkCwd(cwd);
  if (!res.ok) throw new Error(res.message);
}

function parseOptions(raw: unknown): Record<string, OptionValue> {
  if (!raw || typeof raw !== "object") return {};
  const out: Record<string, OptionValue> = {};
  for (const [k, v] of Object.entries(raw as Record<string, unknown>)) {
    if (typeof v === "string" || typeof v === "boolean") out[k] = v;
  }
  return out;
}

function applyAutoApproveDefaults(provider: string, autoApprove: boolean, raw: Record<string, OptionValue>): Record<string, OptionValue> {
  const out = { ...raw };
  if (provider === "claude") {
    if (out.permissionMode === undefined) out.permissionMode = autoApprove ? "acceptEdits" : "default";
  } else if (provider === "codex") {
    if (out.approvals === undefined) out.approvals = autoApprove ? "never" : "on-request";
    if (out.sandbox === undefined) out.sandbox = autoApprove ? "workspace-write" : "read-only";
  } else if (provider === "opencode" || provider === "gemini") {
    if (out.autoApprove === undefined) out.autoApprove = autoApprove;
  }
  return out;
}

async function sanitizeStartOptions(provider: string, cwd: string, raw: Record<string, OptionValue>): Promise<Record<string, OptionValue>> {
  if (!Object.keys(raw).length) return raw;
  const catalog = await catalogOptions(provider, cwd, { refreshMissing: false });
  return filterOptions(raw, catalog);
}

function filterOptions(raw: Record<string, OptionValue>, catalog: SessionOption[]): Record<string, OptionValue> {
  const byId = new Map(catalog.map((o) => [o.id, o]));
  const modelOption = byId.get("model");
  const requestedModel = typeof raw.model === "string"
    ? modelOption?.choices?.find((choice) => choice.value === raw.model && !choice.disabled)
    : undefined;
  const out: Record<string, OptionValue> = {};
  for (const [id, value] of Object.entries(raw)) {
    const option = byId.get(id);
    if (!option) continue;
    if (option.kind === "toggle" && typeof value === "boolean") out[id] = value;
    const choices = option.role === "effort" && requestedModel
      ? requestedModel.efforts ?? []
      : option.choices ?? [];
    if (option.kind === "select" && typeof value === "string" && choices.some((c) => c.value === value && !c.disabled)) out[id] = value;
  }
  return out;
}

function fallbackOptions(provider: string): SessionOption[] {
  return adapters.get(provider)?.capabilities?.options ?? [];
}

function isOffLikeEffort(value: string): boolean {
  return /^(off|none|no[-_ ]?reasoning)$/i.test(value);
}

function mergeRemoteModelOptions(provider: string, options: SessionOption[], remote = agentModelCatalog.provider(provider)): SessionOption[] {
  if (!remote) return options;
  const model = options.find((option) => option.id === "model" && option.kind === "select");
  const binary = new Map((model?.choices ?? []).map((choice) => [choice.value, choice]));
  const choices: import("./types").OptionChoice[] = remote.models.map((entry) => {
    const reported = binary.get(entry.id);
    binary.delete(entry.id);
    const efforts = entry.efforts
      ?.filter((effort) => !isOffLikeEffort(effort.value))
      .map((effort) => ({
        value: effort.value,
        label: effort.label,
        description: effort.description,
      }));
    return {
      ...reported,
      value: entry.id,
      label: entry.label,
      description: entry.description ?? reported?.description,
      ...(efforts?.length ? {
        efforts,
        defaultEffort: efforts.some((effort) => effort.value === entry.defaultEffort)
          ? entry.defaultEffort
          : efforts[0]!.value,
      } : {}),
    };
  });
  choices.push(...binary.values());
  const current = typeof model?.value === "string" ? choices.find((choice) => choice.value === model.value && !choice.disabled) : undefined;
  const preferred = choices.find((choice) => choice.value === remote.defaultModel && !choice.disabled);
  const value = current?.value ?? preferred?.value ?? choices.find((choice) => !choice.disabled)?.value ?? "";
  const nextModel: SessionOption = {
    ...(model ?? { id: "model", label: "Model", kind: "select" as const, value }),
    value,
    choices,
    disabled: !choices.some((choice) => !choice.disabled),
  };
  return model ? options.map((option) => option === model ? nextModel : option) : [nextModel, ...options];
}

export function mergeRemoteModelOptionsForTest(provider: string, options: SessionOption[], remote: AgentModelProviderCatalog): SessionOption[] {
  return mergeRemoteModelOptions(provider, options, remote);
}

function shouldRefreshCatalog(provider: string): boolean {
  const entry = optionCatalog.get(provider);
  return !entry || Date.now() - entry.fetchedAt > CATALOG_TTL_MS;
}

function refreshCatalog(provider: string, cwd: string): Promise<SessionOption[]> {
  const adapter = adapters.get(provider);
  if (!adapter) return Promise.reject(new Error(`unknown provider: ${provider}`));
  const current = optionCatalog.get(provider);
  if (current?.refreshing) return current.refreshing;
  const refreshing = Promise.resolve(adapter.listOptions?.(cwd) ?? adapter.capabilities?.options ?? [])
    .then((options) => {
      options = mergeRemoteModelOptions(provider, options);
      optionCatalog.set(provider, { options, fetchedAt: Date.now() });
      return options;
    })
    .catch((err) => {
      if (!optionCatalog.has(provider)) optionCatalog.set(provider, { options: fallbackOptions(provider), fetchedAt: Date.now() });
      throw err;
    })
    .finally(() => {
      const entry = optionCatalog.get(provider);
      if (entry?.refreshing === refreshing) optionCatalog.set(provider, { options: entry.options, fetchedAt: entry.fetchedAt });
    });
  optionCatalog.set(provider, { options: current?.options ?? fallbackOptions(provider), fetchedAt: current?.fetchedAt ?? 0, refreshing });
  return refreshing;
}

async function catalogOptions(provider: string, cwd: string, opts: { refreshMissing?: boolean } = {}): Promise<SessionOption[]> {
  if (!adapters.has(provider)) throw new Error(`unknown provider: ${provider}`);
  const entry = optionCatalog.get(provider);
  if (entry) {
    if (!entry.fetchedAt && entry.refreshing && opts.refreshMissing !== false) {
      try {
        return await entry.refreshing;
      } catch {
        return fallbackOptions(provider);
      }
    }
    if (shouldRefreshCatalog(provider)) refreshCatalog(provider, cwd).catch(() => {});
    return entry.options;
  }
  if (opts.refreshMissing === false) {
    refreshCatalog(provider, cwd).catch(() => {});
    return fallbackOptions(provider);
  }
  try {
    return await refreshCatalog(provider, cwd);
  } catch {
    return fallbackOptions(provider);
  }
}

async function cachedCommands(provider: string, cwd: string): Promise<{ trigger: CommandTrigger; commands: CommandEntry[] }[]> {
  const adapter = adapters.get(provider);
  if (!adapter) throw new Error(`unknown provider: ${provider}`);
  const key = `${provider}:${resolve(cwd || DEFAULT_CWD)}`;
  const entry = commandCatalog.get(key);
  if (entry) {
    if (!entry.fetchedAt && entry.refreshing) return entry.refreshing;
    if (Date.now() - entry.fetchedAt <= CATALOG_TTL_MS) return entry.groups;
    if (entry.refreshing) return entry.groups;
  }
  const refreshing = Promise.resolve(adapter.listCommands?.(cwd) ?? [])
    .then((groups) => {
      commandCatalog.set(key, { groups, fetchedAt: Date.now() });
      pruneCwdCatalog(commandCatalog);
      return groups;
    })
    .catch((err) => {
      if (!commandCatalog.has(key)) commandCatalog.set(key, { groups: [], fetchedAt: Date.now() });
      throw err;
    })
    .finally(() => {
      const current = commandCatalog.get(key);
      if (current?.refreshing === refreshing) commandCatalog.set(key, { groups: current.groups, fetchedAt: current.fetchedAt });
    });
  commandCatalog.set(key, { groups: entry?.groups ?? [], fetchedAt: entry?.fetchedAt ?? 0, refreshing });
  return refreshing;
}

async function readKeyConfig(): Promise<{ ctrlJ: "newline" | "menu" }> {
  try {
    const text = await Bun.file(resolve(homedir(), ".config/cmux/cmux.json")).text();
    const parsed = JSON.parse(text);
    const value = parsed?.agentChat?.keys?.ctrlJ;
    return { ctrlJ: value === "menu" ? "menu" : "newline" };
  } catch {
    return { ctrlJ: "newline" };
  }
}

interface UiConfig {
  fonts: {
    sansFamily?: string;
    baseSize?: number;
    monoFamily?: string;
    codeSize?: number;
    codeLineHeight?: number;
  };
}

let uiConfigCache: { value: UiConfig; at: number } | null = null;

function resolveUiConfig(): UiConfig {
  if (uiConfigCache && Date.now() - uiConfigCache.at < 3000) return uiConfigCache.value;
  const value = readUiConfig();
  uiConfigCache = { value, at: Date.now() };
  return value;
}

function readUiConfig(): UiConfig {
  try {
    const text = readFileSync(resolve(homedir(), ".config/cmux/cmux.json"), "utf8");
    const parsed = JSON.parse(text);
    const fonts = parsed?.agentChat?.fonts ?? {};
    const num = (value: unknown) => typeof value === "number" && Number.isFinite(value) && value > 0 ? value : undefined;
    const str = (value: unknown) => typeof value === "string" && value.trim() ? value.trim() : undefined;
    return {
      fonts: {
        sansFamily: str(fonts.sansFamily ?? fonts.bodyFamily ?? fonts.family),
        baseSize: num(fonts.baseSize ?? fonts.bodySize),
        monoFamily: str(fonts.monoFamily ?? fonts.codeFamily),
        codeSize: num(fonts.codeSize ?? fonts.monoSize),
        codeLineHeight: num(fonts.codeLineHeight),
      },
    };
  } catch {
    return { fonts: {} };
  }
}

async function cachedFiles(cwd: string): Promise<string[]> {
  const key = resolve(cwd || DEFAULT_CWD);
  const entry = fileCatalog.get(key);
  if (entry) {
    if (!entry.fetchedAt && entry.refreshing) return entry.refreshing;
    if (Date.now() - entry.fetchedAt <= FILES_TTL_MS) return entry.files;
    if (!entry.refreshing) {
      const refreshing = loadFiles(key)
        .then((files) => {
          fileCatalog.set(key, { files, fetchedAt: Date.now() });
          pruneCwdCatalog(fileCatalog);
          return files;
        })
        .catch((err) => {
          console.warn(`file catalog refresh failed for ${key}: ${String(err)}`);
          return entry.files;
        });
      fileCatalog.set(key, { ...entry, refreshing });
    }
    return entry.files;
  }
  const refreshing = loadFiles(key).then((files) => {
    fileCatalog.set(key, { files, fetchedAt: Date.now() });
    pruneCwdCatalog(fileCatalog);
    return files;
  });
  fileCatalog.set(key, { files: [], fetchedAt: 0, refreshing });
  return refreshing;
}

async function loadFiles(cwd: string): Promise<string[]> {
  try {
    return limitFiles(await gitFiles(cwd));
  } catch {
    return limitFiles(await walkFiles(cwd));
  }
}

function limitFiles(files: string[]): string[] {
  return [...new Set(files.filter(Boolean).map((f) => f.replaceAll("\\", "/")))]
    .filter((f) => !f.startsWith("../") && f !== "..")
    .sort((a, b) => a.localeCompare(b))
    .slice(0, FILES_LIMIT);
}

export async function gitFiles(cwd: string): Promise<string[]> {
  const out = await gitOutputWithCodesResult(cwd, ["ls-files", "--cached", "--others", "--exclude-standard"], 500_000);
  return gitFilesFromOutput(out);
}

export function gitFilesFromOutput(out: { text: string; truncated: boolean }): string[] {
  const lines = out.text.split(/\r?\n/);
  if (out.truncated) lines.pop();
  return lines;
}

async function gitOutput(cwd: string, args: string[], maxBytes = 120_000, timeoutMs = GIT_TIMEOUT_MS): Promise<string> {
  return gitOutputWithCodes(cwd, args, maxBytes, [0], timeoutMs);
}

async function drainStream(stream: ReadableStream<Uint8Array>) {
  const reader = stream.getReader();
  try {
    for (;;) {
      const { done } = await reader.read();
      if (done) return;
    }
  } catch {
    // Process termination can close the pipe under us.
  } finally {
    reader.releaseLock();
  }
}

async function readStreamCapped(stream: ReadableStream<Uint8Array>, maxBytes: number): Promise<{ text: string; truncated: boolean }> {
  const reader = stream.getReader();
  const chunks: Uint8Array[] = [];
  let size = 0;
  let truncated = false;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      if (!value?.byteLength) continue;
      const remaining = Math.max(0, maxBytes - size);
      if (remaining > 0) {
        const chunk = value.byteLength > remaining ? value.subarray(0, remaining) : value;
        chunks.push(chunk);
        size += chunk.byteLength;
      }
      if (value.byteLength > remaining || remaining === 0) {
        truncated = true;
        await reader.cancel().catch(() => {});
        break;
      }
    }
  } finally {
    reader.releaseLock();
  }
  const out = new Uint8Array(size);
  let offset = 0;
  for (const chunk of chunks) {
    out.set(chunk, offset);
    offset += chunk.byteLength;
  }
  const text = new TextDecoder().decode(out);
  return { text, truncated };
}

export async function gitOutputWithCodesResult(cwd: string, args: string[], maxBytes = 120_000, okCodes: number[] = [0], timeoutMs = GIT_TIMEOUT_MS): Promise<{ text: string; truncated: boolean }> {
  const proc = Bun.spawn(["git", "-C", cwd, ...args], {
    stdout: "pipe",
    stderr: "pipe",
    env: { ...process.env },
  });
  let timedOut = false;
  const timer = setTimeout(() => {
    timedOut = true;
    proc.kill();
  }, timeoutMs);
  const stderrDrain = drainStream(proc.stderr);
  let out: { text: string; truncated: boolean };
  try {
    out = await readStreamCapped(proc.stdout, maxBytes);
  } catch (err) {
    proc.kill();
    clearTimeout(timer);
    await proc.exited.catch(() => {});
    await stderrDrain;
    if (timedOut) throw new Error("git command timed out");
    throw err;
  }
  if (out.truncated) proc.kill();
  const code = await proc.exited;
  clearTimeout(timer);
  await stderrDrain;
  if (timedOut) throw new Error("git command timed out");
  if (!out.truncated && !okCodes.includes(code)) throw new Error("git command failed");
  return out;
}

export async function gitOutputWithCodes(cwd: string, args: string[], maxBytes = 120_000, okCodes: number[] = [0], timeoutMs = GIT_TIMEOUT_MS): Promise<string> {
  return (await gitOutputWithCodesResult(cwd, args, maxBytes, okCodes, timeoutMs)).text;
}

async function isGitRepo(cwd: string, timeoutMs = GIT_TIMEOUT_MS): Promise<boolean> {
  try {
    return (await gitOutput(cwd, ["rev-parse", "--is-inside-work-tree"], 1_000, timeoutMs)).trim() === "true";
  } catch {
    return false;
  }
}

function statusPath(line: string): { path: string; status: string } | null {
  if (line.length < 4) return null;
  const code = line.slice(0, 2);
  const raw = line.slice(3).replace(/^"|"$/g, "");
  const arrow = raw.lastIndexOf(" -> ");
  const path = (arrow >= 0 ? raw.slice(arrow + 4) : raw).trim();
  if (!path) return null;
  const status = code.includes("?") ? "added" : code.includes("D") ? "deleted" : code.includes("R") ? "renamed" : "modified";
  return { path, status };
}

async function changedFiles(cwd: string, timeoutMs = GIT_TIMEOUT_MS): Promise<ChangedFile[]> {
  const deadline = makeDeadline(timeoutMs);
  if (!(await isGitRepo(cwd, remainingTimeout(deadline)))) return [];
  checkDeadline(deadline);
  const status = await gitOutput(cwd, ["status", "--porcelain=v1", "--", "."], 80_000, remainingTimeout(deadline)).catch(() => "");
  checkDeadline(deadline);
  const numstat = await gitOutput(cwd, ["diff", "--numstat", "HEAD", "--", "."], 120_000, remainingTimeout(deadline)).catch(() => "");
  const stats = new Map<string, { adds: number; dels: number }>();
  for (const line of numstat.split(/\r?\n/)) {
    const [adds, dels, ...rest] = line.split("\t");
    const path = rest.join("\t").trim();
    if (!path) continue;
    stats.set(path, { adds: Number(adds) || 0, dels: Number(dels) || 0 });
  }
  const files: ChangedFile[] = [];
  for (const line of status.split(/\r?\n/)) {
    const parsed = statusPath(line);
    if (!parsed) continue;
    const stat = stats.get(parsed.path) ?? { adds: 0, dels: 0 };
    files.push({ path: parsed.path, adds: stat.adds, dels: stat.dels, status: parsed.status });
  }
  return files.sort((a, b) => a.path.localeCompare(b.path));
}

interface DirtyPathState {
  status: string;
  signature: string;
}

interface DirtyBaseline {
  files: Map<string, DirtyPathState>;
  failed?: string;
}

function makeDeadline(timeoutMs: number): number {
  return Date.now() + Math.max(0, timeoutMs);
}

function remainingTimeout(deadline: number): number {
  const remaining = deadline - Date.now();
  if (remaining <= 0) throw new Error("git operation timed out");
  return remaining;
}

function checkDeadline(deadline: number) {
  remainingTimeout(deadline);
}

function turnBaselines(sess: Session): Map<number, Promise<DirtyBaseline>> {
  let baselines = sess.internal.turnBaselines as Map<number, Promise<DirtyBaseline>> | undefined;
  if (!baselines) {
    baselines = new Map();
    sess.internal.turnBaselines = baselines;
  }
  return baselines;
}

function pruneTurnBaselines(baselines: Map<number, Promise<DirtyBaseline>>) {
  while (baselines.size > MAX_TURN_BASELINES) {
    const oldest = baselines.keys().next().value;
    if (oldest === undefined) return;
    baselines.delete(oldest);
  }
}

export function recordTurnBaselineForTest(sess: { internal: Record<string, unknown> }, generation: number) {
  const baselines = turnBaselines(sess as Session);
  baselines.set(generation, Promise.resolve({ files: new Map() }));
  pruneTurnBaselines(baselines);
}

async function captureDirtyBaseline(cwd: string, timeoutMs = GIT_TIMEOUT_MS): Promise<DirtyBaseline> {
  const deadline = makeDeadline(timeoutMs);
  return { files: await dirtyState(cwd, deadline) };
}

async function dirtyState(cwd: string, deadline = makeDeadline(GIT_TIMEOUT_MS)): Promise<Map<string, DirtyPathState>> {
  checkDeadline(deadline);
  if (!(await isGitRepo(cwd, remainingTimeout(deadline)))) return new Map();
  checkDeadline(deadline);
  const status = await gitOutput(cwd, ["status", "--porcelain=v1"], 200_000, remainingTimeout(deadline));
  const entries = status.split(/\r?\n/)
    .map(statusPath)
    .filter((entry): entry is { path: string; status: string } => Boolean(entry))
    .slice(0, FILES_LIMIT);
  const existing: string[] = [];
  const root = resolve(cwd);
  for (const entry of entries) {
    checkDeadline(deadline);
    const path = resolve(root, entry.path);
    const rel = relative(root, path);
    if (!rel || rel.startsWith("..") || isAbsolute(rel)) continue;
    const st = await stat(path).catch(() => null);
    if (st?.isFile()) existing.push(entry.path);
  }
  checkDeadline(deadline);
  const hashes = await hashDirtyPaths(cwd, existing, remainingTimeout(deadline));
  const state = new Map<string, DirtyPathState>();
  for (const entry of entries) {
    state.set(entry.path, {
      status: entry.status,
      signature: hashes.get(entry.path) ?? "missing",
    });
  }
  return state;
}

async function hashDirtyPaths(cwd: string, paths: string[], timeoutMs = GIT_TIMEOUT_MS): Promise<Map<string, string>> {
  if (!paths.length) return new Map();
  const proc = Bun.spawn(["git", "-C", cwd, "hash-object", "--stdin-paths"], {
    stdin: "pipe",
    stdout: "pipe",
    stderr: "pipe",
    env: { ...process.env },
  });
  let timedOut = false;
  const timer = setTimeout(() => {
    timedOut = true;
    proc.kill();
  }, timeoutMs);
  const stderrDrain = drainStream(proc.stderr);
  proc.stdin.write(paths.join("\n") + "\n");
  proc.stdin.end();
  const out = await readStreamCapped(proc.stdout, Math.max(120_000, paths.length * 80)).finally(() => clearTimeout(timer));
  const code = await proc.exited;
  await stderrDrain;
  if (timedOut) throw new Error("git hash-object timed out");
  if (code !== 0 && !out.truncated) throw new Error("git hash-object failed");
  const hashes = out.text.split(/\r?\n/).filter(Boolean);
  const result = new Map<string, string>();
  for (let i = 0; i < paths.length && i < hashes.length; i++) result.set(paths[i], hashes[i]);
  return result;
}

export function filterChangedFilesSinceBaseline(files: ChangedFile[], baseline: Map<string, DirtyPathState>, endState: Map<string, DirtyPathState>): ChangedFile[] {
  return files.filter((file) => {
    const before = baseline.get(file.path);
    const after = endState.get(file.path);
    if (!after) return false;
    return !before || before.status !== after.status || before.signature !== after.signature;
  });
}

async function filesChangedEvents(sess: Session, generation: number, timeoutMs = GIT_TIMEOUT_MS): Promise<AgentEvent[]> {
  const baselines = turnBaselines(sess);
  const deadline = makeDeadline(timeoutMs);
  try {
    const files = await changedFiles(sess.cwd, remainingTimeout(deadline));
    if (!files.length) return [];
    const baseline = await (baselines.get(generation) ?? Promise.resolve({
      files: new Map<string, DirtyPathState>(),
      failed: "missing turn baseline",
    }));
    let filtered = files;
    const events: AgentEvent[] = [];
    if (baseline.failed) {
      events.push({ kind: "status", text: `files changed baseline unavailable; showing all dirty files (${baseline.failed})` });
    } else {
      try {
        filtered = filterChangedFilesSinceBaseline(files, baseline.files, await dirtyState(sess.cwd, deadline));
      } catch (err) {
        events.push({ kind: "status", text: `files changed baseline unavailable; showing all dirty files (${String(err instanceof Error ? err.message : err)})` });
      }
    }
    if (!filtered.length) return events;
    // No cross-turn dedupe: the baseline filter already limits the block to
    // files that changed during THIS turn, so an identical-looking list from
    // a later turn is a real, distinct edit that must be reported.
    // Diffs are intentionally fetched from the current working tree on click;
    // the files-changed block is turn-attributed, while diff content is best
    // effort current-tree state.
    events.push({ kind: "files-changed", files: filtered });
    return events;
  } finally {
    baselines.delete(generation);
  }
}

export function turnBaselineCountForTest(sess: { internal: Record<string, unknown> }): number {
  return (sess.internal.turnBaselines as Map<number, unknown> | undefined)?.size ?? 0;
}

export function turnBaselineKeysForTest(sess: { internal: Record<string, unknown> }): number[] {
  return [...((sess.internal.turnBaselines as Map<number, unknown> | undefined)?.keys() ?? [])];
}

export async function filesChangedEventsForTest(sess: Pick<Session, "cwd" | "internal">, generation: number, timeoutMs = GIT_TIMEOUT_MS): Promise<AgentEvent[]> {
  return filesChangedEvents(sess as Session, generation, timeoutMs);
}

export async function dirtyStateForTest(cwd: string, timeoutMs = GIT_TIMEOUT_MS): Promise<Map<string, DirtyPathState>> {
  return dirtyState(cwd, makeDeadline(timeoutMs));
}

export function emitSessionEventForTest(sess: Session, evt: AgentEvent) {
  emitSessionEvent(sess, evt);
}

export function emitDoneAfterFilesForTest(sess: Session, evt: Extract<AgentEvent, { kind: "done" }>) {
  emitDoneAfterFiles(sess, evt);
}

export function sendPromptForTest(sess: Session, prompt: string) {
  sendPrompt(sess, prompt);
}

async function emitFilesChanged(sess: Session, timeoutMs = GIT_TIMEOUT_MS) {
  const generation = Number(sess.internal.turnGeneration ?? 0);
  for (const evt of await filesChangedEvents(sess, generation, timeoutMs)) sess.emit(evt);
}

export function resolveFileDiffPath(cwd: string, path: string): string {
  if (path.includes("\0") || path.startsWith("../") || path === "..") throw new Error("invalid path");
  const root = resolve(cwd);
  const target = resolve(root, path);
  const rel = relative(root, target);
  if (!rel || rel.startsWith("..") || isAbsolute(rel)) throw new Error("invalid path");
  return rel.replaceAll("\\", "/");
}

function fileDiffAllowlist(sess: Pick<Session, "internal">): Set<string> {
  let allowed = sess.internal.fileDiffAllowlist as Set<string> | undefined;
  if (!allowed) {
    allowed = new Set();
    sess.internal.fileDiffAllowlist = allowed;
  }
  return allowed;
}

function recordFileDiffAllowlist(sess: Session, files: ChangedFile[]) {
  const allowed = fileDiffAllowlist(sess);
  for (const file of files) {
    let safePath: string;
    try {
      safePath = resolveFileDiffPath(sess.cwd, file.path);
    } catch {
      continue;
    }
    if (allowed.has(safePath)) continue;
    while (allowed.size >= FILE_DIFF_ALLOWLIST_LIMIT) {
      const oldest = allowed.values().next().value;
      if (oldest === undefined) break;
      allowed.delete(oldest);
    }
    allowed.add(safePath);
  }
}

function rebuildFileDiffAllowlist(sess: Session) {
  delete sess.internal.fileDiffAllowlist;
  for (const evt of sess.events) {
    if (evt.kind === "files-changed") recordFileDiffAllowlist(sess, evt.files);
  }
}

function assertFileDiffAllowed(sess: Pick<Session, "internal">, safePath: string) {
  if (!fileDiffAllowlist(sess).has(safePath)) throw new Error("path was not reported by this session");
}

export function recordFilesChangedForTest(sess: Pick<Session, "cwd" | "internal">, files: ChangedFile[]) {
  recordFileDiffAllowlist(sess as Session, files);
}

export function rebuildFileDiffAllowlistForTest(sess: Pick<Session, "cwd" | "events" | "internal">) {
  rebuildFileDiffAllowlist(sess as Session);
}

export function fileDiffAllowedForTest(sess: Pick<Session, "internal">, path: string): boolean {
  return Boolean((sess.internal.fileDiffAllowlist as Set<string> | undefined)?.has(path));
}

async function fileDiff(cwd: string, path: string): Promise<string> {
  if (!(await isGitRepo(cwd))) throw new Error("not a git repository");
  const safePath = resolveFileDiffPath(cwd, path);
  const tracked = await gitOutput(cwd, ["ls-files", "--error-unmatch", "--", safePath], 10_000)
    .then(() => true)
    .catch(() => false);
  const diff = tracked
    ? await gitOutputWithCodesResult(cwd, ["diff", "--no-ext-diff", "HEAD", "--", safePath], 80_000).catch(() => ({ text: "", truncated: false }))
    : await gitOutputWithCodesResult(cwd, ["diff", "--no-ext-diff", "--no-index", "--", "/dev/null", safePath], 80_000, [0, 1])
      .catch(() => ({ text: `diff unavailable for ${safePath}\n`, truncated: false }));
  let text = diff.text;
  if (diff.truncated) text += "\n[truncated]\n";
  if (!text.trim()) return `empty diff for ${safePath}\n`;
  return text.split(/\r?\n/).slice(0, 400).join("\n");
}

async function walkFiles(root: string): Promise<string[]> {
  const out: string[] = [];
  const skip = new Set([".git", "node_modules", ".hg", ".svn", ".cache", ".next", "dist", "build"]);
  async function visit(dir: string, depth: number) {
    if (out.length >= FILES_LIMIT || depth > 5) return;
    let entries: any[];
    try {
      entries = await readdir(dir, { withFileTypes: true });
    } catch {
      return;
    }
    for (const ent of entries) {
      if (out.length >= FILES_LIMIT) return;
      if (ent.name.startsWith(".") || skip.has(ent.name)) continue;
      const full = join(dir, ent.name);
      const rel = relative(root, full).replaceAll("\\", "/");
      if (ent.isDirectory()) {
        await visit(full, depth + 1);
      } else if (ent.isFile()) {
        out.push(rel);
      } else if (ent.isSymbolicLink()) {
        try {
          if ((await stat(full)).isFile()) out.push(rel);
        } catch {
          // Ignore broken links.
        }
      }
    }
  }
  await visit(root, 0);
  return out;
}

const ANSI_NAMES = [
  "black", "red", "green", "yellow", "blue", "magenta", "cyan", "white",
  "bright-black", "bright-red", "bright-green", "bright-yellow", "bright-blue", "bright-magenta", "bright-cyan", "bright-white",
];
const DEFAULT_SANS = `-apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif`;
const DEFAULT_MONO = `"Cascadia Code", "Cascadia Mono", "JetBrains Mono", "SF Mono", Menlo, ui-monospace, monospace`;

function quoteCssFontFamily(value: string): string | null {
  const clean = value
    .replace(/[\u0000-\u001f\u007f]/g, "")
    .replace(/[;{}<>]/g, "")
    .trim()
    .replace(/^["']|["']$/g, "")
    .trim();
  if (!clean) return null;
  return `"${clean.replace(/\\/g, "\\\\").replace(/"/g, '\\"')}"`;
}

export function cssFontFamily(value: string | undefined | null, fallback: string): string {
  if (!value) return fallback;
  const families = value.split(",").map(quoteCssFontFamily).filter(Boolean);
  return families.length ? `${families.join(", ")}, ${fallback}` : fallback;
}

function resolvedFontValues(theme: GhosttyTheme): Record<string, string> {
  const fonts = resolveUiConfig().fonts;
  const baseSize = fonts.baseSize ?? 14;
  const codeSize = fonts.codeSize ?? theme.fontSize ?? 12.5;
  const codeLineHeight = fonts.codeLineHeight ?? 1.5;
  const sans = cssFontFamily(fonts.sansFamily, DEFAULT_SANS);
  const mono = cssFontFamily(fonts.monoFamily ?? theme.fontFamily, DEFAULT_MONO);
  return {
    "--font-sans": sans,
    "--font-mono": mono,
    "--font-size-base": `${baseSize}px`,
    "--font-size-code": `${codeSize}px`,
    "--font-line-code": String(codeLineHeight),
  };
}

export function themeVarMap(theme: GhosttyTheme, opts: { transparent?: boolean; opacity?: number } = {}): Record<string, string> {
  const transparent = opts.transparent === true;
  const opacity = transparent ? (typeof opts.opacity === "number" && Number.isFinite(opts.opacity) ? opts.opacity : theme.opacity) : 1;
  const n = parseInt(theme.background.slice(1), 16);
  const rgb = `${(n >> 16) & 255}, ${(n >> 8) & 255}, ${n & 255}`;
  const vars: Record<string, string> = {
    "--bg": theme.background,
    "--fg": theme.foreground,
    "--bg-body": `rgba(${rgb}, ${opacity})`,
    "--bg-html": transparent ? "transparent" : theme.background,
    "--accent": pickAccentColor(theme),
    "--green": theme.palette[2],
    "--red": theme.palette[1],
    "--amber": theme.palette[3],
    "--selection-background": theme.selectionBackground ?? theme.palette[4],
    "--cursor-color": theme.cursorColor ?? theme.foreground,
    ...resolvedFontValues(theme),
  };
  for (const [i, color] of theme.palette.entries()) {
    vars[`--ansi-${i}`] = color;
    vars[`--ansi-${ANSI_NAMES[i]}`] = color;
  }
  return vars;
}

function varsToCss(vars: Record<string, string>): string {
  return Object.entries(vars).map(([key, value]) => `${key}: ${value};`).join(" ");
}

export function themeCssVars(theme: GhosttyTheme, opts: { transparent?: boolean; opacity?: number } = {}): string {
  return varsToCss(themeVarMap(theme, opts));
}

function themeForClient(theme: GhosttyTheme): GhosttyTheme {
  return theme;
}

const THEME_POST_KEYS = [
  "background",
  "foreground",
  "palette",
  "selectionBackground",
  "cursorColor",
  "fontFamily",
  "fontSize",
  "opacity",
  "blur",
  "isLight",
  "source",
] as const;
const THEME_POST_OPTIONAL_KEYS = ["accent"] as const;

function isColor(value: unknown): value is string {
  return typeof value === "string" && /^#[0-9a-fA-F]{6}$/.test(value);
}

function nullableColor(value: unknown): string | null {
  if (value === null) return null;
  if (isColor(value)) return value.toLowerCase();
  throw new Error("invalid theme color");
}

function requiredColor(value: unknown): string {
  if (isColor(value)) return value.toLowerCase();
  throw new Error("invalid theme color");
}

export function validateCmuxThemePayload(body: unknown): GhosttyTheme {
  if (!body || typeof body !== "object" || Array.isArray(body)) throw new Error("theme payload must be an object");
  const obj = body as Record<string, unknown>;
  // JSON encoders commonly omit null fields entirely (Swift's synthesized
  // Codable does), so absent nullable keys are treated as null; unexpected
  // keys are still rejected.
  for (const key of ["selectionBackground", "cursorColor", "fontFamily", "fontSize"]) {
    if (!(key in obj)) obj[key] = null;
  }
  const keys = Object.keys(obj).sort();
  const expected = [...THEME_POST_KEYS].sort();
  const allowed = new Set<string>([...THEME_POST_KEYS, ...THEME_POST_OPTIONAL_KEYS]);
  if (keys.some((key) => !allowed.has(key))) throw new Error("theme payload has unexpected keys");
  if (expected.some((key) => !(key in obj))) throw new Error("theme payload is missing required keys");
  if (obj.source !== "cmux") throw new Error("theme source must be cmux");
  if (!Array.isArray(obj.palette) || obj.palette.length !== 16 || !obj.palette.every(isColor)) throw new Error("theme palette must contain 16 colors");
  const fontSize = obj.fontSize;
  if (fontSize !== null && (typeof fontSize !== "number" || !Number.isFinite(fontSize) || fontSize <= 0)) throw new Error("theme fontSize must be positive or null");
  const opacity = obj.opacity;
  const blur = obj.blur;
  if (typeof opacity !== "number" || !Number.isFinite(opacity) || opacity < 0 || opacity > 1) throw new Error("theme opacity must be 0-1");
  if (typeof blur !== "number" || !Number.isFinite(blur) || blur < 0) throw new Error("theme blur must be non-negative");
  if (typeof obj.isLight !== "boolean") throw new Error("theme isLight must be boolean");
  if (obj.fontFamily !== null && typeof obj.fontFamily !== "string") throw new Error("theme fontFamily must be string or null");
  return {
    background: requiredColor(obj.background),
    foreground: requiredColor(obj.foreground),
    palette: obj.palette.map((color) => String(color).toLowerCase()),
    selectionBackground: nullableColor(obj.selectionBackground),
    cursorColor: nullableColor(obj.cursorColor),
    fontFamily: obj.fontFamily ? String(obj.fontFamily) : null,
    fontSize: fontSize === null ? null : Number(fontSize),
    opacity,
    blur,
    isLight: Boolean(obj.isLight),
    accent: "accent" in obj ? nullableColor(obj.accent) : null,
    source: "cmux",
    sources: [],
  };
}

function sameTheme(a: GhosttyTheme, b: GhosttyTheme): boolean {
  return JSON.stringify(themeForClient(a)) === JSON.stringify(themeForClient(b));
}

function broadcastTheme(theme: GhosttyTheme) {
  const payload = JSON.stringify({ kind: "theme", theme: themeForClient(theme), vars: themeVarMap(theme) });
  for (const ws of allSockets) ws.send(payload);
}

function setCurrentTheme(theme: GhosttyTheme, source: "cmux" | "ghostty") {
  if (source === "cmux") cmuxThemeOverride = theme;
  else cmuxThemeOverride = null;
  currentTheme = theme;
}

export function themeOverrideStateForTest(action: "cmux" | "ghostty", theme: GhosttyTheme): { current: GhosttyTheme; hasOverride: boolean } {
  if (action === "ghostty") fileTheme = theme;
  setCurrentTheme(theme, action);
  return { current: currentTheme, hasOverride: cmuxThemeOverride !== null };
}

let themeWatchers: FSWatcher[] = [];
let themeRefreshTimer: ReturnType<typeof setTimeout> | null = null;
let themePollTimer: ReturnType<typeof setInterval> | null = null;
let watchedThemeSources: string[] = [];
let watchedThemeMtimes = new Map<string, number>();

function closeThemeWatchers() {
  for (const watcher of themeWatchers) watcher.close();
  themeWatchers = [];
}

function sameSources(a: string[], b: string[]): boolean {
  return a.length === b.length && a.every((value, i) => value === b[i]);
}

export function themeSourceMtimes(paths: string[]): Map<string, number> {
  const mtimes = new Map<string, number>();
  for (const path of paths) {
    try {
      mtimes.set(path, statSync(path).mtimeMs);
    } catch {
      mtimes.set(path, 0);
    }
  }
  return mtimes;
}

export function themeMtimesChangedForTest(prev: Map<string, number>, next: Map<string, number>): boolean {
  if (prev.size !== next.size) return true;
  for (const [path, mtime] of next) {
    if (prev.get(path) !== mtime) return true;
  }
  return false;
}

function armThemeWatchers(theme: GhosttyTheme) {
  const sources = [...new Set(theme.sources)].sort();
  watchedThemeMtimes = themeSourceMtimes(sources);
  if (sameSources(watchedThemeSources, sources)) return;
  closeThemeWatchers();
  watchedThemeSources = sources;
  for (const file of sources) {
    try {
      themeWatchers.push(watch(file, { persistent: false }, () => scheduleThemeRefresh()));
    } catch {
      // Missing files are still covered by the poll fallback and re-armed
      // after the next successful resolve.
    }
  }
}

function scheduleThemeRefresh() {
  if (themeRefreshTimer) clearTimeout(themeRefreshTimer);
  themeRefreshTimer = setTimeout(() => {
    themeRefreshTimer = null;
    refreshThemeNow().catch((err) => console.warn(`theme refresh failed: ${String(err)}`));
  }, 120);
}

export async function refreshThemeNow(): Promise<boolean> {
  const nextFileTheme = await resolveGhosttyThemeAsync(true);
  const changed = !sameTheme(fileTheme, nextFileTheme);
  fileTheme = nextFileTheme;
  armThemeWatchers(nextFileTheme);
  if (changed) {
    setCurrentTheme(nextFileTheme, "ghostty");
    broadcastTheme(nextFileTheme);
  }
  return changed;
}

function startThemeWatcher() {
  armThemeWatchers(fileTheme);
  if (themePollTimer) clearInterval(themePollTimer);
  // The poll exists only for atomic replaces or missing files that fs.watch
  // cannot stay attached to. It stats watched files cheaply and resolves
  // Ghostty only when an mtime/source-set change is observed.
  themePollTimer = setInterval(() => {
    const next = themeSourceMtimes(watchedThemeSources);
    if (!themeMtimesChangedForTest(watchedThemeMtimes, next)) return;
    watchedThemeMtimes = next;
    refreshThemeNow().catch((err) => console.warn(`theme poll refresh failed: ${String(err)}`));
  }, 5000);
}

export function themeMessageForTest(theme: GhosttyTheme): string {
  return JSON.stringify({ kind: "theme", theme: themeForClient(theme), vars: themeVarMap(theme) });
}

// Inject the resolved Ghostty theme as CSS variables at serve time so the
// page paints with the terminal's colors on first frame. `?transparent=1` is
// appended by openers that created the browser surface with
// transparent_background, so only genuinely transparent surfaces get an alpha
// body; `?opacity=` is a dogfood override.
function renderPage(url: URL, prefix = AUTH_PREFIX): string {
  if (!cmuxThemeOverride) {
    fileTheme = resolveGhosttyTheme();
    currentTheme = fileTheme;
  }
  const transparent = url.searchParams.get("transparent") === "1";
  const override = parseFloat(url.searchParams.get("opacity") ?? "");
  // In opaque mode html paints the same solid bg as body, so nothing behind
  // the webview (a terminal surface) can composite through the transparent
  // document root. In transparent mode html stays clear on purpose so
  // background-opacity/blur show through.
  const css = `:root { ${themeCssVars(currentTheme, { transparent, opacity: Number.isNaN(override) ? undefined : override })} }`;
  // Shell: theme vars first (so the first paint is the terminal bg), the
  // static stylesheet, a mount point, and the bundled React app (Base UI).
  const script = url.pathname === "/gallery" ? "gallery.js" : "app.js";
  const base = prefix ? `${prefix}/` : "/";
  return `<!doctype html>
<html lang="en"><head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>cmux agent</title>
<base href="${base}">
<script>window.__AGENT_CHAT_BASE__=${JSON.stringify(prefix)};</script>
<link rel="stylesheet" href="app.css">
<style>${css}</style>
</head><body>
<div id="root"></div>
<script type="module" src="${script}"></script>
</body></html>`;
}

export function renderPageForTest(pathname: string, prefix = ""): string {
  return renderPage(new URL(`http://127.0.0.1${pathname}`), prefix);
}

interface StaticAsset {
  route: string;
  bytes: ArrayBuffer;
  gzip: ArrayBuffer;
  type: string;
}

// Bundle the frontend entries with Bun. Built once at startup and cached by
// default; rebuilt on request only when CMUX_AGENT_UI_DEV=1 (dev iteration).
let assetCache: Map<string, StaticAsset> | null = null;
let cssAssetCache: StaticAsset | null = null;
let assetBuildPromise: Promise<Map<string, StaticAsset>> | null = null;
let cssAssetPromise: Promise<StaticAsset> | null = null;
let bundleBuildCount = 0;
let cssReadCount = 0;

function arrayBufferOf(bytes: Uint8Array): ArrayBuffer {
  return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength) as ArrayBuffer;
}

function makeAsset(route: string, bytes: ArrayBuffer, type: string): StaticAsset {
  return { route, bytes, gzip: arrayBufferOf(Bun.gzipSync(bytes)), type };
}

function formatBytes(n: number): string {
  if (n > 1024 * 1024) return `${(n / 1024 / 1024).toFixed(2)} MB`;
  if (n > 1024) return `${Math.round(n / 1024)} KB`;
  return `${n} B`;
}

function bundleSizeLine(assets: Map<string, StaticAsset>): string {
  const app = assets.get("/app.js");
  const gallery = assets.get("/gallery.js");
  const part = (name: string, asset?: StaticAsset) => asset
    ? `${name} ${formatBytes(asset.bytes.byteLength)} raw / ${formatBytes(asset.gzip.byteLength)} gzip`
    : `${name} missing`;
  return `bundle ready: ${part("app.js", app)}; ${part("gallery.js", gallery)}`;
}

export async function buildBundles(): Promise<Map<string, StaticAsset>> {
  if (assetCache && process.env.CMUX_AGENT_UI_DEV !== "1") return assetCache;
  if (assetBuildPromise && process.env.CMUX_AGENT_UI_DEV !== "1") return assetBuildPromise;
  assetBuildPromise = buildBundlesFresh().finally(() => {
    assetBuildPromise = null;
  });
  return assetBuildPromise;
}

async function buildBundlesFresh(): Promise<Map<string, StaticAsset>> {
  bundleBuildCount += 1;
  const out = await Bun.build({
    entrypoints: [`${ROOT}/src/main.tsx`, `${ROOT}/src/gallery-main.tsx`],
    target: "browser",
    minify: true,
    splitting: true,
    outdir: `/tmp/cmux-agent-ui-${process.pid}`,
    define: { "process.env.NODE_ENV": '"production"' },
  });
  if (!out.success) {
    const msg = out.logs.map((l) => String(l)).join("\n");
    throw new Error("bundle failed:\n" + msg);
  }
  const assets = new Map<string, StaticAsset>();
  for (const output of out.outputs) {
    const base = pathBasename(output.path);
    const route = base === "main.js" ? "/app.js" : base === "gallery-main.js" ? "/gallery.js" : `/${base}`;
    const bytes = await output.arrayBuffer();
    assets.set(route, makeAsset(route, bytes, "application/javascript; charset=utf-8"));
  }
  assetCache = assets;
  console.log(bundleSizeLine(assets));
  return assets;
}

export async function cssAsset(): Promise<StaticAsset> {
  if (cssAssetCache && process.env.CMUX_AGENT_UI_DEV !== "1") return cssAssetCache;
  if (cssAssetPromise && process.env.CMUX_AGENT_UI_DEV !== "1") return cssAssetPromise;
  cssAssetPromise = cssAssetFresh().finally(() => {
    cssAssetPromise = null;
  });
  return cssAssetPromise;
}

async function cssAssetFresh(): Promise<StaticAsset> {
  cssReadCount += 1;
  const bytes = await Bun.file(`${ROOT}/public/app.css`).arrayBuffer();
  cssAssetCache = makeAsset("/app.css", bytes, "text/css; charset=utf-8");
  return cssAssetCache;
}

export function resetAssetCachesForTest() {
  assetCache = null;
  cssAssetCache = null;
  assetBuildPromise = null;
  cssAssetPromise = null;
  bundleBuildCount = 0;
  cssReadCount = 0;
}

export function assetCacheStatsForTest() {
  return { bundleBuildCount, cssReadCount };
}

function acceptsGzip(req: Request): boolean {
  return /\bgzip\b/.test(req.headers.get("accept-encoding") ?? "");
}

function assetResponse(req: Request, asset: StaticAsset): Response {
  if (acceptsGzip(req)) {
    return new Response(asset.gzip, {
      headers: {
        "content-type": asset.type,
        "content-encoding": "gzip",
        "vary": "Accept-Encoding",
        "cache-control": "no-cache",
      },
    });
  }
  return new Response(asset.bytes, {
    headers: {
      "content-type": asset.type,
      "vary": "Accept-Encoding",
      "cache-control": "no-cache",
    },
  });
}

function startServer() {
  const server = Bun.serve<WsData>({
    port: PORT,
    hostname: "127.0.0.1",
    async fetch(req, srv) {
    // Host and Origin first: a malformed Host can make req.url unparsable.
    if (!hasTrustedHost(req, srv.port) || !hasTrustedOrigin(req, srv.port)) {
      return new Response("forbidden", { status: 403 });
    }
    const originalUrl = new URL(req.url);
    if (originalUrl.pathname === "/healthz") return new Response("ok");
    // A one-time open code (`open-codes.ts`): spent by this request whatever
    // its result, and redirects only to a page route under the token.
    const openCode = /^\/o\/([A-Za-z0-9_-]{1,128})$/.exec(originalUrl.pathname);
    if (openCode && req.method === "GET" && !originalUrl.search) {
      const target = openCodes.redeem(openCode[1]);
      if (!target) return new Response("not found", { status: 404 });
      return new Response(null, { status: 302, headers: { location: prefixedPath(target), "cache-control": "no-store" } });
    }
    const url = stripAuthPrefix(originalUrl);
    if (!url) return new Response("not found", { status: 404 });
    if (url.pathname === "/ws") {
      return srv.upgrade(req, { data: { subscribed: null } })
        ? undefined
        : new Response("upgrade failed", { status: 400 });
    }
    if (url.pathname === "/app.js" || url.pathname === "/gallery.js" || /^\/chunk-[\w-]+\.js$/.test(url.pathname)) {
      try {
        const asset = (await buildBundles()).get(url.pathname);
        if (!asset) return new Response("not found", { status: 404 });
        return assetResponse(req, asset);
      } catch (err) {
        return new Response(`console.error(${JSON.stringify(String(err))})`, {
          status: 500,
          headers: { "content-type": "application/javascript; charset=utf-8" },
        });
      }
    }
    if (url.pathname === "/app.css") {
      return assetResponse(req, await cssAsset());
    }
    if (url.pathname === "/api/theme" && req.method === "POST") {
      try {
        const theme = validateCmuxThemePayload(await req.json());
        // cmux's payload has no accent field, so a push must not clobber the
        // file-configured agent-chat-accent override.
        if (!theme.accent) theme.accent = fileTheme.accent ?? null;
        setCurrentTheme(theme, "cmux");
        broadcastTheme(theme);
        return Response.json(themeForClient(theme));
      } catch (err) {
        return Response.json({ error: err instanceof Error ? err.message : String(err) }, { status: 400 });
      }
    }
    if (url.pathname === "/api/theme") {
      if (!cmuxThemeOverride) {
        fileTheme = resolveGhosttyTheme();
        currentTheme = fileTheme;
        armThemeWatchers(fileTheme);
      }
      return Response.json(themeForClient(currentTheme));
    }
    // REST for the CLI: create a session (optionally with a first prompt) and
    // get back its id/url; list sessions.
    // A one-time code for `cmux open`, whose argv other processes can read.
    if (url.pathname === "/api/open-code" && req.method === "POST") {
      const body = await req.json().catch(() => ({}));
      const code = typeof body?.path === "string" ? openCodes.issue(body.path) : null;
      if (!code) return Response.json({ error: "path is not a page of this server" }, { status: 400 });
      return Response.json({ url: `http://127.0.0.1:${srv.port}/o/${code}` }, { headers: { "cache-control": "no-store" } });
    }
    if (url.pathname === "/api/sessions" && req.method === "POST") {
      const body = await req.json().catch(() => ({}));
      const provider = String(body.provider ?? "claude");
      const prompt = String(body.prompt ?? "").trim();
      const cwd = String(body.cwd || DEFAULT_CWD);
      const title = prompt ? (prompt.length > 64 ? prompt.slice(0, 64) + "…" : prompt) : `${provider} chat`;
      let sess: Session;
      try {
        await assertCwd(cwd);
        const autoApprove = body.autoApprove !== false;
        const options = applyAutoApproveDefaults(provider, autoApprove, parseOptions(body.options));
        sess = createSession(provider, cwd, autoApprove, title, await sanitizeStartOptions(provider, cwd, options));
      } catch (err) {
        return Response.json({ error: String(err) }, { status: 400 });
      }
      refreshSession(sess);
      if (prompt) sendPrompt(sess, prompt);
      return Response.json({ id: sess.id, url: `http://127.0.0.1:${server.port}${prefixedPath(`/s/${sess.id}`)}` });
    }
    const terminalMatch = url.pathname.match(/^\/terminal\/([0-9A-Fa-f-]{8,64})\/?$/);
    if (terminalMatch && req.method === "GET") {
      const source = resolveSurfaceTranscript(terminalMatch[1]);
      if (!source) return transcriptNotFoundPage();
      const sess = ensureTranscriptSession(source);
      scheduleTranscriptDispose(sess);
      return new Response(null, { status: 302, headers: { location: `${prefixedPath(`/s/${sess.id}`)}${url.search}` } });
    }
    if (url.pathname === "/api/sessions" && req.method === "GET") {
      return Response.json([...sessions.values()].sort((a, b) => b.createdAt - a.createdAt).map(sessionListSummary));
    }
    return new Response(renderPage(url), { headers: { "content-type": "text/html; charset=utf-8" } });
    },
    websocket: {
      open(ws) {
      allSockets.add(ws);
      ws.send(JSON.stringify({
        kind: "hello",
        providers: PROVIDERS.map(providerInfo),
        harnessCatalogs,
        harnesses: [
          ...harnessRecommendations(),
          ...discoverHarnesses({ cwd: process.env.CMUX_AGENT_UI_CWD ?? DEFAULT_CWD }),
        ],
        capabilities: capabilitiesMap(),
        defaultCwd: process.env.CMUX_AGENT_UI_CWD ?? DEFAULT_CWD,
        keys: keyConfig,
      }));
      ws.send(JSON.stringify({
        kind: "sessions",
        // Queued message bodies go only to the session's own page.
    sessions: [...sessions.values()].sort((a, b) => b.createdAt - a.createdAt).map((s) => {
      const { queuedMessages: _queued, ...summary } = sessionSummary(s) as ReturnType<typeof sessionSummary> & { queuedMessages?: unknown };
      return summary;
    }),
      }));
      },
      close(ws) {
      allSockets.delete(ws);
      const sid = ws.data.subscribed;
      const sess = sid ? sessions.get(sid) : undefined;
      if (sess) {
        sess.sockets.delete(ws);
        scheduleTranscriptDispose(sess);
      }
      },
      message(ws, raw) {
      let msg: any;
      try {
        msg = JSON.parse(String(raw));
      } catch {
        return;
      }
      try {
        handleSessionMessage(ws, msg);
      } catch (err) {
        sendWsError(ws, String(msg.op ?? ""), err);
      }
      },
    },
  });

  // Warm the bundle so the first page load doesn't pay the build cost, and so
  // a build error surfaces at startup rather than as a blank page.
  buildBundles().then(
    () => {},
    (err) => console.error(String(err)),
  );

  for (const p of PROVIDERS) {
    refreshCatalog(p.id, process.env.CMUX_AGENT_UI_CWD ?? DEFAULT_CWD).catch((err) => {
      console.warn(`catalog warm failed for ${p.id}: ${String(err)}`);
    });
  }
  agentModelCatalog.subscribe(() => {
    applyAgentModelCatalog().catch((err) => console.warn(`model catalog apply failed: ${String(err)}`));
  });
  agentModelCatalog.refreshIfStale().catch((err) => console.warn(`model catalog refresh failed: ${String(err)}`));
  setInterval(() => {
    agentModelCatalog.refreshIfStale().catch((err) => console.warn(`model catalog refresh failed: ${String(err)}`));
  }, 60_000);
  startThemeWatcher();
  // The token file comes first: a launcher that sees the state file may read it.
  writeTokenFile(server.port)
    .then(() => writeStateFile(server.port))
    .catch((err) => console.error(`failed to write agent-chat token or state file: ${String(err)}`));

  console.log(`cmux-agent-ui listening on http://127.0.0.1:${server.port}`);
}

function sendWsError(ws: Bun.ServerWebSocket<WsData>, op: string, err: unknown) {
  sendWsErrorDetails(ws, op, err);
}

function safeReason(err: unknown): string {
  const text = String(err instanceof Error ? err.message : err).toLowerCase();
  if (text.includes("working directory") || text.includes("enoent")) return "working directory is unavailable";
  if (text.includes("unknown provider")) return "unknown provider";
  if (text.includes("no session")) return "no session is available";
  if (text.includes("invalid path")) return "invalid path";
  if (text.includes("not reported")) return "file was not reported by this session";
  if (text.includes("not a git")) return "not a git repository";
  if (text.includes("timed out") || text.includes("timeout")) return "request timed out";
  if (text.includes("permission") || text.includes("auth") || text.includes("forbidden")) return "permission or authentication failed";
  if (text.includes("support")) return "operation is not supported";
  return "unexpected error";
}

function safeErrorMessage(op: string, err: unknown, context: { provider?: string } = {}): string {
  const reason = safeReason(err);
  if (op === "start") return `Failed to start ${context.provider ?? "agent"}: ${reason}`;
  if (op === "fork") return `Failed to fork chat: ${reason}`;
  if (op === "get-file-diff") return `Failed to load diff: ${reason}`;
  if (op === "send") return `Failed to send message: ${reason}`;
  if (op === "set-option") return `Failed to update option: ${reason}`;
  return `Request failed: ${reason}`;
}

function sendWsErrorDetails(
  ws: Pick<Bun.ServerWebSocket<WsData>, "send">,
  op: string,
  err: unknown,
  details: { provider?: string; requestId?: string; sessionId?: string; path?: string; cwd?: string } = {},
) {
  console.error(`[agent-chat] ${op || "request"} failed`, err);
  const { provider, ...publicDetails } = details;
  ws.send(JSON.stringify({ kind: "error", op, message: safeErrorMessage(op, err, { provider }), ...publicDetails }));
}

/** Handles diff validation and replies for the WebSocket route. */
export function sendFileDiffResponse(
  ws: Pick<Bun.ServerWebSocket<WsData>, "data" | "send">,
  msg: { sessionId?: unknown; path?: unknown; requestId?: unknown },
  sess?: Pick<Session, "id" | "cwd" | "internal">,
) {
  const path = String(msg.path ?? "");
  const requestId = typeof msg.requestId === "string" && msg.requestId ? msg.requestId : undefined;
  if (!path) {
    sendWsErrorDetails(ws, "get-file-diff", new Error("invalid path"), { sessionId: String(msg.sessionId ?? ""), path, requestId });
    return;
  }
  if (!sess) {
    sendWsErrorDetails(ws, "get-file-diff", new Error("no session"), { sessionId: String(msg.sessionId ?? ""), path, requestId });
    return;
  }
  if (ws.data.subscribed !== sess.id) {
    sendWsErrorDetails(ws, "get-file-diff", new Error("no session"), { sessionId: sess.id, path, requestId });
    return;
  }
  let safePath: string;
  try {
    safePath = resolveFileDiffPath(sess.cwd, path);
    assertFileDiffAllowed(sess, safePath);
  } catch (err) {
    sendWsErrorDetails(ws, "get-file-diff", err, { sessionId: sess.id, path, requestId });
    return;
  }
  return Promise.resolve(fileDiff(sess.cwd, safePath))
    .then((diff) => ws.send(JSON.stringify({ kind: "file-diff", sessionId: sess.id, path: safePath, diff, requestId })))
    .catch((err) => sendWsErrorDetails(ws, "get-file-diff", err, { sessionId: sess.id, path, requestId }));
}

/** Replies on the same command-discovery path used by the WebSocket route. */
export async function sendCommandCatalogResponse(
  ws: Pick<Bun.ServerWebSocket<WsData>, "send">,
  msg: { provider?: unknown; cwd?: unknown; requestId?: unknown },
) {
  const provider = String(msg.provider ?? "");
  const cwd = String(msg.cwd || DEFAULT_CWD);
  const requestId = typeof msg.requestId === "string" ? msg.requestId : undefined;
  try {
    const groups = await cachedCommands(provider, cwd);
    ws.send(JSON.stringify({ kind: "commands-list", provider, cwd, requestId, groups }));
  } catch (err) {
    sendWsErrorDetails(ws, "list-commands", err, { provider, cwd, requestId });
  }
}

/** `null` declines; otherwise one string answer per question id. */
export function parseQuestionAnswers(raw: unknown): AgentQuestionAnswers | null | undefined {
  if (raw === null) return null;
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return undefined;
  // Null prototype: a `__proto__` question id stays an own answer.
  const answers: AgentQuestionAnswers = Object.create(null);
  for (const [id, value] of Object.entries(raw)) {
    if (typeof value !== "string") return undefined;
    answers[id] = value;
  }
  return answers;
}

export function handleSessionMessage(ws: Bun.ServerWebSocket<WsData>, msg: any) {
  switch (msg.op) {
    case "start": {
      const prompt = String(msg.prompt ?? "").trim();
      if (!prompt) return;
      const requestId = typeof msg.requestId === "string" ? msg.requestId : undefined;
      const cwd = String(msg.cwd || DEFAULT_CWD);
      const title = prompt.length > 64 ? prompt.slice(0, 64) + "…" : prompt;
      const provider = String(msg.provider);
      const conversationId = typeof msg.conversationId === "string" && msg.conversationId ? msg.conversationId : undefined;
      const parentSessionId = typeof msg.parentSessionId === "string" && msg.parentSessionId ? msg.parentSessionId : undefined;
      const autoApprove = msg.autoApprove !== false;
      const rawOptions = applyAutoApproveDefaults(provider, autoApprove, parseOptions(msg.options));
      pruneStartRequests();
      const existing = requestId ? startRequests.get(requestId) : undefined;
      let request = existing;
      const startPromise = existing?.promise ?? Promise.resolve(assertCwd(cwd).then(() => sanitizeStartOptions(provider, cwd, rawOptions))).then((options) => {
        if (request?.stopped) throw new Error("agent start cancelled");
        const sess = createSession(provider, cwd, autoApprove, title, options, {
          conversationId,
          parentSessionId,
          startRequestId: requestId,
        });
        if (request) request.session = sess;
        if (requestId) startRequestSessions.set(requestId, { session: sess });
        refreshSession(sess);
        sendPrompt(sess, prompt, requestId ?? crypto.randomUUID());
        return sess;
      });
      if (requestId && !existing) {
        request = { promise: startPromise };
        startRequests.set(requestId, request);
        startPromise.finally(() => {
          request!.settledAt = Date.now();
          setTimeout(() => {
            if (startRequests.get(requestId)?.promise === startPromise) startRequests.delete(requestId);
          }, START_REQUEST_TTL_MS);
        }).catch(() => {});
      }
      return startPromise.then((sess) => {
        subscribe(ws, sess);
        const routing = [...sess.events].reverse().find((evt) => evt.kind === "routing");
        ws.send(JSON.stringify({ kind: "session-created", session: sessionSummary(sess), requestId, routing }));
        if (existing) {
          ws.send(JSON.stringify({
            kind: "history",
            sessionId: sess.id,
            session: sessionSummary(sess),
            events: sess.events,
          }));
        }
      }).catch((err) => {
        if (request?.stopped) ws.send(JSON.stringify({ kind: "start-stopped", requestId }));
        else sendWsErrorDetails(ws, "start", err, { provider, requestId });
      });
    }
    case "check-cwd": {
      const cwd = String(msg.cwd || DEFAULT_CWD);
      const requestId = typeof msg.requestId === "string" ? msg.requestId : undefined;
      const connectionEpoch = typeof msg.connectionEpoch === "number" ? msg.connectionEpoch : undefined;
      Promise.resolve(checkCwd(cwd))
        .then((res) => ws.send(JSON.stringify({
          kind: "cwd-check",
          cwd,
          ...(requestId ? { requestId } : {}),
          ...(connectionEpoch !== undefined ? { connectionEpoch } : {}),
          ...res,
          harnesses: discoverHarnesses({ cwd }),
        })))
        .catch((err) => ws.send(JSON.stringify({ kind: "cwd-check", cwd, ok: false, message: String(err), ...(requestId ? { requestId } : {}), ...(connectionEpoch !== undefined ? { connectionEpoch } : {}) })));
      break;
    }
    case "send": {
      const sess = sessions.get(String(msg.sessionId));
      const prompt = String(msg.prompt ?? "").trim();
      if (!sess || !prompt) return;
      const requestId = typeof msg.requestId === "string" && msg.requestId ? msg.requestId : crypto.randomUUID();
      sendPrompt(sess, prompt, requestId);
      break;
    }
    case "subscribe": {
      const sessionId = String(msg.sessionId);
      const existing = sessions.get(sessionId);
      const sess = existing
        ? refreshExistingTranscriptSession(existing)
        : resolveTranscriptSessionById(sessionId);
      if (!sess) {
        ws.send(JSON.stringify({ kind: "no-session", sessionId: msg.sessionId }));
        return;
      }
      subscribe(ws, sess);
      ws.send(JSON.stringify({
        kind: "history",
        sessionId: sess.id,
        session: sessionSummary(sess),
        events: sess.events,
      }));
      refreshSession(sess);
      break;
    }
    case "focus-terminal": {
      const sess = sessions.get(String(msg.sessionId));
      if (!sess?.transcript) return;
      Promise.resolve(focusTranscriptTerminal(sess)).then((res) => {
        if (!res.ok) sess.emit({ kind: "error", message: `Couldn't focus the terminal: ${res.error}` });
      });
      break;
    }
    case "stop": {
      if (typeof msg.requestId === "string" && !msg.sessionId) {
        const request = startRequests.get(msg.requestId);
        const sessionRecord = startRequestSessions.get(msg.requestId);
        if (request && !request.stopped) {
          // Creation and the first send run synchronously together. If they
          // won the race, route Stop to the created session's adapter.
          if (request.session) request.session.adapter.stop(request.session);
          request.stopped = true;
          if (sessionRecord) sessionRecord.stopped = true;
        } else if (sessionRecord && !sessionRecord.stopped) {
          sessionRecord.session.adapter.stop(sessionRecord.session);
          sessionRecord.stopped = true;
        }
        ws.send(JSON.stringify({ kind: "start-stopped", requestId: msg.requestId }));
        break;
      }
      const sess = sessions.get(String(msg.sessionId));
      sess?.adapter.stop(sess);
      break;
    }
    case "answer-question": {
      const sess = sessions.get(String(msg.sessionId));
      const questionId = typeof msg.questionId === "string" ? msg.questionId : "";
      const answers = parseQuestionAnswers(msg.answers);
      if (!sess || !questionId || answers === undefined) return;
      try {
        if (!sess.adapter.answerQuestion) throw new Error(`${sess.provider} does not take answers`);
        sess.adapter.answerQuestion(sess, questionId, answers);
      } catch (err) {
        // The adapter's own message names the question; it carries no input.
        sess.emit({ kind: "error", message: `Couldn't answer: ${err instanceof Error ? err.message : String(err)}` });
        // The card waits on the outcome; let it be answered again.
        ws.send(JSON.stringify({ kind: "answer-refused", sessionId: sess.id, questionId }));
      }
      break;
    }
    case "set-option": {
      const sess = sessions.get(String(msg.sessionId));
      const id = String(msg.id ?? "");
      const value = msg.value;
      if (!sess || !id || (typeof value !== "string" && typeof value !== "boolean")) return;
      Promise.resolve(sess.adapter.setOption(sess, id, value)).catch((err) => {
        console.error("[agent-chat] set-option failed", err);
        sess.emit({ kind: "error", message: safeErrorMessage("set-option", err) });
      });
      break;
    }
    case "fork": {
      const sess = sessions.get(String(msg.sessionId));
      if (!sess) {
        sendWsErrorDetails(ws, "fork", new Error("no session"), { sessionId: String(msg.sessionId ?? "") });
        return;
      }
      const requestId = typeof msg.requestId === "string" && msg.requestId ? msg.requestId : undefined;
      pruneSessionActionRequests();
      const key = requestId ? `fork:${sess.id}:${requestId}` : undefined;
      const existing = key ? sessionActionRequests.get(key) : undefined;
      const action = existing?.promise ?? Promise.resolve(forkSession(sess));
      if (key && !existing) {
        sessionActionRequests.set(key, { createdAt: Date.now(), promise: action });
        action.finally(() => {
          setTimeout(() => {
            if (sessionActionRequests.get(key)?.promise === action) sessionActionRequests.delete(key);
          }, START_REQUEST_TTL_MS);
        }).catch(() => {});
      }
      action
        .then((fork) => ws.send(JSON.stringify({ kind: "session-forked", session: sessionSummary(fork), ...(requestId ? { requestId } : {}) })))
        .catch((err) => {
          sess.emit({ kind: "error", message: safeErrorMessage("fork", err) });
          sendWsErrorDetails(ws, "fork", err, { sessionId: sess.id });
        });
      break;
    }
    case "handoff": {
      const sess = sessions.get(String(msg.sessionId));
      if (!sess) {
        sendWsErrorDetails(ws, "handoff", new Error("no session"), { sessionId: String(msg.sessionId ?? "") });
        return;
      }
      const requestId = typeof msg.requestId === "string" && msg.requestId ? msg.requestId : undefined;
      pruneSessionActionRequests();
      const key = requestId ? `handoff:${sess.id}:${requestId}` : undefined;
      const existing = key ? sessionActionRequests.get(key) : undefined;
      const action = existing?.promise ?? Promise.resolve(handoffSession(sess));
      if (key && !existing) {
        sessionActionRequests.set(key, { createdAt: Date.now(), promise: action });
        action.finally(() => {
          setTimeout(() => {
            if (sessionActionRequests.get(key)?.promise === action) sessionActionRequests.delete(key);
          }, START_REQUEST_TTL_MS);
        }).catch(() => {});
      }
      action
        .then((child) => ws.send(JSON.stringify({ kind: "session-handoff", session: sessionSummary(child), sourceSessionId: sess.id, ...(requestId ? { requestId } : {}) })))
        .catch((err) => {
          sess.emit({ kind: "error", message: safeErrorMessage("handoff", err) });
          sendWsErrorDetails(ws, "handoff", err, { sessionId: sess.id });
        });
      break;
    }
    case "list-options": {
      const provider = String(msg.provider ?? "");
      if (!adapters.has(provider)) {
        sendWsError(ws, "list-options", `unknown provider: ${provider}`);
        return;
      }
      const cwd = String(msg.cwd || DEFAULT_CWD);
      Promise.resolve(catalogOptions(provider, cwd))
        .then((options) => ws.send(JSON.stringify({ kind: "options-list", provider, options })))
        .catch((err) => sendWsError(ws, "list-options", err));
      break;
    }
    case "list-commands": {
      void sendCommandCatalogResponse(ws, msg);
      break;
    }
    case "list-files": {
      const cwd = String(msg.cwd || DEFAULT_CWD);
      Promise.resolve(cachedFiles(cwd))
        .then((files) => ws.send(JSON.stringify({ kind: "files-list", cwd, files })))
        .catch((err) => sendWsError(ws, "list-files", err));
      break;
    }
    case "get-file-diff": {
      sendFileDiffResponse(ws, msg, sessions.get(String(msg.sessionId)));
      break;
    }
    case "delete": {
      const sess = sessions.get(String(msg.sessionId));
      if (!sess) return;
      sess.adapter.dispose(sess);
      sessions.delete(sess.id);
      if (sess.startRequestId && startRequestSessions.get(sess.startRequestId)?.session === sess) {
        startRequestSessions.delete(sess.startRequestId);
      }
      broadcastSessions();
      break;
    }
  }
}

function subscribe(ws: Bun.ServerWebSocket<WsData>, sess: Session) {
  const prev = ws.data.subscribed;
  const prevSess = prev ? sessions.get(prev) : undefined;
  if (prevSess && prevSess !== sess) {
    prevSess.sockets.delete(ws);
    scheduleTranscriptDispose(prevSess);
  }
  ws.data.subscribed = sess.id;
  sess.sockets.add(ws);
  cancelTranscriptDispose(sess);
}

process.on("SIGINT", () => {
  for (const sess of sessions.values()) sess.adapter.dispose(sess);
  process.exit(0);
});

if (import.meta.main) startServer();
