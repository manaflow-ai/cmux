import type { AutoLook } from "./autoWhereModel";
import type { CloudEnvironmentPick } from "./cloudEnvironmentChoice";
import type { StringKey } from "./i18n";
import type { CloudOptionsPick } from "./cloudOptions/types";

/// A Sandboxed send (hq#3367, preview): the composer's environment picker runs a new chat's first
/// message as one task on a throwaway Cloud VM. The host runs it (`sandbox.run`,
/// AgentPaneModel.onSandboxRun) and answers the receipt (`cmux.run.receipt/v1`,
/// web/services/runs/model.ts); nothing of the VM is kept.

/// Where a new chat's first message runs: as a chat, once in a sandbox, or as a chat on a Cloud
/// machine (cloudRun.ts).
export type RunMode = "persistent" | "sandboxed" | "cloud";

/// The picker's Run as rows (EnvironmentPicker `runMode`).
export type RunModeRows = {
  mode: RunMode;
  /// `remember` false: a split's start from the chat it left (chatStartPick.ts), not the person's pick, so
  /// the next new chat's place (lastNewChatPlace.ts) stays.
  onMode(mode: RunMode, options?: { remember?: boolean }): void;
  /// The new chat's Cloud environment (chatCloudEnvironment.ts), held per chat with its mode.
  environment?: CloudEnvironmentPick;
  /// The new chat's Cloud options (cloudOptions/chatCloudOptions.ts): team, size, snapshot, variables, MCP servers.
  cloudOptions?: CloudOptionsPick;
  /// false: Cloud alone, no Sandboxed face (the empty local session already opened).
  sandbox?: false;
  /// Auto (autoWhereModel.ts): the Where menu's first row; when picked, Send asks this machine's
  /// daemon where the chat runs. Mode stays unchanged until it answers. None: no Auto row.
  auto?: AutoRow;
};

/// The Auto row's state: whether picked, its pick, and how it draws. `cloud` (autoCloud.ts): the
/// plan and `cloud.autoCloud` allow Auto's Cloud leg, so the row is a chevron opening Auto, Cloud
/// only and Machine…; absent, one row.
export type AutoRow = { picked: boolean; onPick(on: boolean): void; look: AutoLook; cloud?: boolean };

/// The receipt parts the chat shows; any field may be missing from an older server.
export type SandboxReceipt = {
  status?: string;
  exitCode?: number | null;
  timedOut?: boolean;
  reply?: string | null;
  artifacts?: { name?: string; sizeBytes?: number }[];
  timings?: { totalMs?: number | null; bootMs?: number | null };
  cost?: { vmSeconds?: number | null; estimateUsd?: number | null };
  cleanup?: string;
};

/// The chat's view of one Sandboxed send: running, its receipt, or why it didn't run.
export type SandboxRun =
  | { task: string; state: "running" }
  | { task: string; state: "done"; receipt: SandboxReceipt }
  | { task: string; state: "failed"; code: string };

/// Agents a sandbox can run (web/services/vms/cloudVmRunAdapter.ts CLOUD_VM_AGENTS).
const SANDBOX_AGENTS = new Set(["claude", "codex", "opencode", "pi"]);

/// The sandbox agent for the chat's harness (`claude-code` runs `claude`); undefined lets the
/// server pick.
export function sandboxAgent(harness: string | undefined): string | undefined {
  if (!harness) return undefined;
  const name = harness === "claude-code" ? "claude" : harness;
  return SANDBOX_AGENTS.has(name) ? name : undefined;
}

/// Runs `task` through the host; resolves to the finished view, never rejects.
export async function runSandbox(
  call: (method: string, params: Record<string, unknown>) => Promise<unknown>,
  task: string,
  agent: string | undefined,
  key: string,
): Promise<SandboxRun> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    // The host answers within the 12 min task cap plus teardown; past that, the bridge is gone.
    const lost = new Promise<never>((_, reject) => {
      timer = setTimeout(() => reject({ code: "timeout" }), SANDBOX_PAGE_BOUND_MS);
    });
    const value = (await Promise.race([call("sandbox.run", { task, key, ...(agent ? { agent } : {}) }), lost])) as {
      receipt?: unknown;
    } | null;
    const receipt = pageReceipt(value?.receipt);
    if (!receipt) return { task, state: "failed", code: "bad_response" };
    return { task, state: "done", receipt };
  } catch (error) {
    const { code } = (error ?? {}) as { code?: unknown };
    return {
      task,
      state: "failed",
      code: typeof code === "string" && code ? code : "unavailable",
    };
  } finally {
    if (timer !== undefined) clearTimeout(timer);
  }
}

/// Page wait for the host: 12 min task cap, 3 min teardown margin, 1 min for calls, plus 1 min.
export const SANDBOX_PAGE_BOUND_MS = 17 * 60_000;

/// Refusals before the server could create a Run: nothing runs, so a retry (new key) is fine.
/// Any other failure may hide a live Run, so the chat's one send stays spent and tied to its task.
const DEFINITE_REFUSALS = new Set([
  "attachments",
  "agent",
  "unavailable_now",
  // The host's one-per-tab rule: one runs, or this tab's send already reached Cloud.
  "sandbox_busy",
  "sandbox_spent",
  "labs_off",
  "not_signed_in",
  "cloud_disabled",
  "run_sandbox_unavailable",
  "transport.gesture_required",
  "native.invalid_request",
  "unsupported",
  // Run API refusals made before storing anything (AgentPaneReply.runRequestRefusals); the host
  // sends any other code as `unavailable`.
  "run_task_required",
  "run_agent_invalid",
  "run_image_invalid",
  "run_timeout_invalid",
  "run_attempts_invalid",
  "run_environment_invalid",
  "run_invalid_request",
]);

export function sandboxRetryable(run: SandboxRun): boolean {
  return run.state === "failed" && DEFINITE_REFUSALS.has(run.code);
}

/// The New Tab page's Run rows: Cloud whenever this new chat may still start there (`cloud`, held
/// until the tab's check answers), Sandboxed only while no session opened here (`sandbox`). A model
/// pick of another agent opens that agent's empty session at once; Cloud stays this chat's choice.
/// Without rows the location chip's Cloud is New Cloud Machine, which opened another chat beside
/// this page with the default agent (cmux#45774).
export function newTabRunModeRows(
  rows: RunModeRows,
  offered: { sandbox: boolean; cloud: boolean; sandboxPicked: boolean; cloudPicked: boolean },
): RunModeRows | undefined {
  if (offered.sandbox || offered.sandboxPicked) return rows;
  // Sandboxed can't run once a session opened here: a leftover pick reads as This Mac, so the page
  // never sends through a hidden sandbox (the composer's `sandboxing` rule).
  if (offered.cloud || offered.cloudPicked)
    return { ...rows, ...(rows.mode === "sandboxed" ? { mode: "persistent" as const } : {}), sandbox: false };
  return undefined;
}

/// A refusal the page can tell before asking the host: attachments, or an agent a sandbox can't run.
export function sandboxPageRefusal(attachmentCount: number, harness: string | undefined): string | undefined {
  // Attachments first: a pasted image alone is a send too, and a sandbox can't take it.
  if (attachmentCount > 0) return "attachments";
  return harness && !sandboxAgent(harness) ? "agent" : undefined;
}

/// The host's view of this tab's Sandboxed send (`sandbox.state`, AgentPaneSandboxRuns): none,
/// running, ended (receipt or failure), or `unknown` when no read answered. The host is the truth;
/// the page keeps nothing it decides itself.
export type SandboxHost =
  | { kind: "none" }
  | { kind: "unknown" }
  | { kind: "running"; task: string; key: string }
  | { kind: "ended"; task: string; key: string; run: SandboxRun };

/// Max time for a plain `sandbox.state` read (the host answers at once).
const READ_MS = 15_000;
/// The host's one-send-per-tab refusals.
const HOST_HOLDS_SEND = new Set(["sandbox_busy", "sandbox_spent"]);
const EMPTY_STATE_PARAMS: { wait?: boolean } = {};
const WAIT_STATE_PARAMS: { wait?: boolean } = { wait: true };
const EMPTY_RECORD: Record<string, unknown> = {};

function hasNoOwnKeys(value: object): boolean {
  for (const key in value) {
    if (Object.hasOwn(value, key)) return false;
  }
  return true;
}

/// One pane's Sandboxed send (hq#3367). The host holds the truth per tab and allows one paid send
/// (AgentPaneSandboxRuns); the page reads it at each handshake and after its own send. Its own
/// state is only the send in flight (``mine``, bounded by the page bound) and that send's refusal
/// before any Run (``refusal``; only it puts its prompt back).
export class SandboxTab {
  host: SandboxHost = { kind: "none" };
  /// This page's send in flight, with its attempt (idempotency) key.
  mine?: { task: string; key: string };
  /// A refusal before any Run (this send's answer, or one the page told itself), shown until the
  /// person sends again or picks Persistent.
  refusal?: SandboxRun;
  /// The tab's confirmed receipt (own answer or a read); no failed or stale read replaces it, since
  /// the one paid send is done.
  receipt?: SandboxRun;
  /// The attempt key of ``receipt``.
  private receiptKey?: string;
  mode: RunMode = "persistent";
  /// A read answered (none, running or ended), so Sandboxed can be offered.
  checked = false;
  /// The newest read didn't answer: the chat offers Check again. The last known ``host`` stays
  /// shown, so a possibly live run never drops out of view.
  unread = false;
  /// The attempt the host said reached Cloud (running, or ended other than by a refusal before any
  /// Run). Kept until that attempt's own refusal, so a later failed read can't free the tab's one
  /// paid send.
  private held?: string;
  private listeners = new Set<() => void>();
  private listenersSnapshot: (() => void)[] | null = null;
  private version = 0;
  /// The newest read: an older read's answer is dropped.
  private reads = 0;

  constructor(
    private readonly call: (method: string, params: Record<string, unknown>) => Promise<unknown>,
    /// A refused send's prompt goes back to the composer.
    private readonly restore: (text: string) => void,
  ) {}

  subscribe = (listener: () => void) => {
    this.listeners.add(listener);
    this.listenersSnapshot = null;
    return () => {
      this.listeners.delete(listener);
      this.listenersSnapshot = null;
    };
  };
  snapshot = () => this.version;

  /// The tab's Sandboxed result: send in flight, receipt, host's run, or refusal.
  view(): SandboxRun | undefined {
    if (this.receipt) return this.receipt;
    if (this.mine) return { task: this.mine.task, state: "running" };
    if (this.host.kind === "running") return { task: this.host.task, state: "running" };
    if (this.host.kind === "ended" && !sandboxRetryable(this.host.run)) return this.host.run;
    return this.refusal;
  }

  /// The tab's one paid send is out or used (the host refuses another).
  spent(): boolean {
    const view = this.view();
    return this.held !== undefined || (view !== undefined && !sandboxRetryable(view));
  }

  /// A send runs: a web update's reload waits (bounded by the send's and read's deadlines). This
  /// page's own send holds it until its answer, even after a read found a receipt (a refused send's
  /// prompt returns only with that answer). A host-reported run holds it only while the newest read
  /// answered; after a failure (``unread``) no timer is left to end the hold.
  busy(): boolean {
    return this.mine !== undefined || (this.receipt === undefined && !this.unread && this.host.kind === "running");
  }

  setMode(mode: RunMode) {
    this.mode = mode;
    if (mode !== "sandboxed") this.refusal = undefined;
    this.emit();
  }

  /// A refusal the page tells itself (attachments, unsupported agent, not now): shown in the chat;
  /// the composer keeps the prompt.
  refuse(task: string, code: string) {
    this.refusal = { task, state: "failed", code };
    this.emit();
  }

  /// Sends `text` as the tab's one Sandboxed send; false when one is out or used, or text is empty.
  send(text: string, agent: string | undefined): boolean {
    if (this.spent() || !text.trim()) return false;
    // Reads already out predate this send: drop their answers.
    this.reads += 1;
    const key = crypto.randomUUID();
    this.mine = { task: text, key };
    this.refusal = undefined;
    this.emit();
    void runSandbox(this.call, text, agent, key).then((answer) => {
      // A read already ended this attempt (or the tab moved on): a late answer changes nothing.
      if (this.mine?.key !== key) return;
      // Reads out while it ran predate its answer: dropped. This is the host's own answer; a refusal
      // before any Run puts its prompt back, here only.
      this.reads += 1;
      // A read during this send found another attempt holding the tab (a receipt, or maybe-live run).
      // One paid send per tab, so the host refused this one (`sandbox_spent`), whatever a lost answer says.
      const other = this.receiptKey ?? this.held;
      const done: SandboxRun =
        answer.state !== "done" && !sandboxRetryable(answer) && other && other !== key
          ? { task: text, state: "failed", code: "sandbox_spent" }
          : answer;
      const refused = sandboxRetryable(done);
      if (refused && !this.receipt && this.mode === "sandboxed") this.refusal = done;
      this.take({ kind: "ended", task: text, key, run: done });
      if (refused) this.restore(text);
      // The host already holds this tab's send, or the answer may hide a live Run: read the host.
      const holds = done.state === "failed" && HOST_HOLDS_SEND.has(done.code);
      // The host holds another send: none goes until a read says what it is (or none).
      if (holds) this.held ??= "";
      if (holds || (done.state !== "done" && !sandboxRetryable(done))) void this.read();
    });
    return true;
  }

  /// Reads the host's send (each handshake, Check again, a lost answer). One plain read (15 s) and,
  /// for a running send, one wait read (the page bound). A failed or late read sets `unread` and
  /// keeps the last known state; newer reads win; nothing replaces a confirmed receipt.
  async read(): Promise<void> {
    if (this.receipt) return;
    const id = ++this.reads;
    const answer = await this.state(EMPTY_STATE_PARAMS, READ_MS);
    if (id !== this.reads || this.receipt) return;
    this.take(answer);
    if (answer.kind !== "running") return;
    const done = await this.state(WAIT_STATE_PARAMS, SANDBOX_PAGE_BOUND_MS);
    if (id !== this.reads || this.receipt) return;
    this.take(done);
  }

  /// One answer about an attempt (a read's or the send's own): shows only what it says, never the
  /// composer. An ended attempt retires the in-flight send with the same key. A receipt is kept for
  /// good. A refusal before any Run shows nothing here (``send`` shows its own).
  private take(answer: SandboxHost) {
    if (answer.kind === "ended" && this.mine?.key === answer.key) this.mine = undefined;
    if (answer.kind === "ended" && answer.run.state === "done") {
      if (!this.receipt) {
        this.receipt = answer.run;
        this.receiptKey = answer.key;
      }
      this.refusal = undefined;
    } else if (answer.kind === "running" || (answer.kind === "ended" && !sandboxRetryable(answer.run))) {
      this.refusal = undefined;
    }
    if (answer.kind === "unknown") {
      // No answer says nothing new: keep the last known state, with Check again.
      this.unread = true;
      if (!this.receipt && this.host.kind === "none") this.host = answer;
      this.emit();
      return;
    }
    this.unread = false;
    this.checked = true;
    if (answer.kind === "none") this.held = undefined;
    else if (answer.kind === "running" || (answer.kind === "ended" && !sandboxRetryable(answer.run)))
      this.held = answer.key;
    else if (answer.kind === "ended" && answer.key === this.held) this.held = undefined;
    if (!this.receipt) this.host = answer;
    this.emit();
  }

  private async state(params: { wait?: boolean }, bound: number): Promise<SandboxHost> {
    let timer: ReturnType<typeof setTimeout> | undefined;
    try {
      const value = (await Promise.race([
        this.call("sandbox.state", params),
        new Promise<never>((_, reject) => {
          // l10n-allow: caught below as unknown state; never shown.
          timer = setTimeout(() => reject(new Error("sandbox.state timed out")), bound);
        }),
      ])) as { task?: unknown; key?: unknown; running?: unknown; reply?: unknown } | null;
      // `{}` (or null) is the host's "no send"; anything else that isn't a send is malformed.
      if (!value || (typeof value === "object" && hasNoOwnKeys(value))) return { kind: "none" };
      // No attempt key: can't match this page's send, so malformed.
      if (typeof value.task !== "string" || typeof value.key !== "string" || !value.key) return { kind: "unknown" };
      const key = value.key;
      if (value.running === true) return { kind: "running", task: value.task, key };
      return { kind: "ended", task: value.task, key, run: fromReply(value.task, value.reply) };
    } catch {
      // No bridge, timeout, page-host error: unknown, with Check again. (An app without
      // `sandbox.state` is never read: its handshake lacks `sandboxState`.)
      return { kind: "unknown" };
    } finally {
      clearTimeout(timer);
    }
  }

  private emit() {
    this.version += 1;
    if (this.listeners.size === 0) return;
    if (this.listenersSnapshot === null) {
      this.listenersSnapshot = Array.from(this.listeners);
    }
    const snapshot = this.listenersSnapshot;
    for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
  }
}

/// A host reply envelope (`{ok, value: {receipt}}` or `{ok: false, error: {code}}`) as a send.
function fromReply(task: string, reply: unknown): SandboxRun {
  const envelope = (reply ?? EMPTY_RECORD) as {
    ok?: unknown;
    value?: { receipt?: unknown };
    error?: { code?: unknown };
  };
  const receipt = envelope.ok === true ? pageReceipt(envelope.value?.receipt) : undefined;
  if (receipt) return { task, state: "done", receipt };
  const code = envelope.error?.code;
  return { task, state: "failed", code: typeof code === "string" && code ? code : "unavailable" };
}

/// The string key for a failure the chat words itself; others show a generic line (the host's own
/// text can name provider handles, so it's never shown).
export function sandboxFailureKey(code: string): StringKey | undefined {
  switch (code) {
    case "labs_off":
      return "sandbox.error.labsOff";
    case "not_signed_in":
      return "sandbox.error.notSignedIn";
    case "run_sandbox_unavailable":
      return "sandbox.error.notEnabled";
    case "timeout":
      return "sandbox.error.timeout";
    case "unavailable":
    case "bad_response":
      return "sandbox.error.uncertain";
    case "sandbox_busy":
    case "sandbox_spent":
      return "sandbox.error.spent";
    case "cloud_disabled":
      return "sandbox.error.cloudDisabled";
    case "unavailable_now":
      return "sandbox.error.notNow";
    case "attachments":
      return "sandbox.error.attachments";
    case "agent":
      return "sandbox.error.agent";
    default:
      return undefined;
  }
}

function receiptString(from: Record<string, unknown>, key: string): string | undefined {
  const field = from[key];
  return typeof field === "string" ? field : undefined;
}

function receiptNumber(object: unknown, key: string): number | undefined {
  const field = object && typeof object === "object" ? (object as Record<string, unknown>)[key] : undefined;
  return typeof field === "number" && Number.isFinite(field) ? field : undefined;
}

/// The receipt fields the chat shows, each type-checked; a non-receipt is undefined.
function pageReceipt(value: unknown): SandboxReceipt | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const from = value as Record<string, unknown>;
  const receipt: SandboxReceipt = {};
  const status = receiptString(from, "status");
  if (status !== undefined) receipt.status = status;
  const exitCode = receiptNumber(from, "exitCode");
  if (exitCode !== undefined) receipt.exitCode = exitCode;
  if (typeof from.timedOut === "boolean") receipt.timedOut = from.timedOut;
  const reply = receiptString(from, "reply");
  if (reply !== undefined) receipt.reply = reply;
  const cleanup = receiptString(from, "cleanup");
  if (cleanup !== undefined) receipt.cleanup = cleanup;
  const totalMs = receiptNumber(from.timings, "totalMs");
  const bootMs = receiptNumber(from.timings, "bootMs");
  if (totalMs !== undefined || bootMs !== undefined) {
    const timings: NonNullable<SandboxReceipt["timings"]> = {};
    if (totalMs !== undefined) timings.totalMs = totalMs;
    if (bootMs !== undefined) timings.bootMs = bootMs;
    receipt.timings = timings;
  }
  const vmSeconds = receiptNumber(from.cost, "vmSeconds");
  const estimateUsd = receiptNumber(from.cost, "estimateUsd");
  if (vmSeconds !== undefined || estimateUsd !== undefined) {
    const cost: NonNullable<SandboxReceipt["cost"]> = {};
    if (vmSeconds !== undefined) cost.vmSeconds = vmSeconds;
    if (estimateUsd !== undefined) cost.estimateUsd = estimateUsd;
    receipt.cost = cost;
  }
  if (Array.isArray(from.artifacts)) {
    const artifacts: NonNullable<SandboxReceipt["artifacts"]> = [];
    for (let i = 0; i < from.artifacts.length; i += 1) {
      const artifact = from.artifacts[i];
      if (!artifact || typeof artifact !== "object") continue;
      const item: { name?: string; sizeBytes?: number } = {};
      const name = (artifact as { name?: unknown }).name;
      if (typeof name === "string") item.name = name;
      const sizeBytes = receiptNumber(artifact, "sizeBytes");
      if (sizeBytes !== undefined) item.sizeBytes = sizeBytes;
      artifacts.push(item);
    }
    receipt.artifacts = artifacts;
  }
  return receipt;
}
