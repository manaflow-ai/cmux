// What the chat's place controls and its move progress read from `pane.tabState`'s `place` (the app
// writes it from cmux-cloud-start-core `moves::place`, serde camelCase). Pure: parsing and wording
// only. The decisions (when a move starts, when Auto moves, what carries) are Rust's.
import type { HybridBlocked, HybridBlockedWhy, SlotHolder } from "../hybrid/hybridModel";
import type { StringKey } from "../i18n";
import { hybridStartOf, type HybridStart } from "../hybrid/hybridModel";
import { computerStatusOf, type ComputerStatus } from "../auto/computerStatus";
import { autoSizeRowsOf, type AutoSizeRow } from "../autosize/autosizeModel";

export type PlaceMode = "local" | "cloud" | "auto";
export type PlaceAt = "local" | "cloud";
export type MoveDirection = "toCloud" | "toLocal";
export type MoveStateName = "moving" | "live" | "failed" | "cancelled";
export type MoveChipState =
  | "settingUp"
  | "copying"
  | "switching"
  | "capturing"
  | "restoring"
  | "partial"
  | "failed"
  | "notMoved";
/// Why a move stopped (Rust `moves::place::failure::Cause`).
export type MoveFailureCause = "agentNotOnTarget" | "refused" | "timedOut" | "other";
/// A stopped move's cause as Rust read it from the reason (`moves::place::failure::Failure`).
export interface MoveFailure {
  readonly cause: MoveFailureCause;
  /// The refusal's code (`transfer.harness`): the tooltip's, never shown alone.
  readonly code?: string;
  /// The agent profile the destination lacks.
  readonly agent?: string;
  /// The destination's own words after its code.
  readonly said?: string;
}
export const MOVE_STEPS = ["preflight", "machine", "sync", "freeze", "carry", "commit", "attach", "release"] as const;
export type MoveStep = (typeof MOVE_STEPS)[number];
export type AutoReason = "sleep" | "lowBattery" | "memory" | "disk" | "away" | "longTurn";
export type MoveTrigger = "person" | "evacuate" | { auto: AutoReason };
export type CarryKind = "history" | "turn" | "queue" | "draft" | "branch" | "changes";
export type CarryHow = "carried" | "continues" | "interrupted";

export interface MoveCarry {
  readonly kind: CarryKind;
  readonly how: CarryHow;
  readonly count?: number;
  readonly name?: string;
}

export interface MoveView {
  readonly session: string;
  readonly direction: MoveDirection;
  readonly trigger: MoveTrigger;
  readonly from: string;
  readonly to: string;
  readonly state: MoveStateName;
  /// Rust's chip state key (`moves::place::ChipState`), when sent by the app.
  readonly chipState?: MoveChipState;
  readonly step: MoveStep;
  readonly stepIndex: number;
  readonly stepCount: number;
  readonly startedMs: number;
  readonly elapsedMs: number;
  readonly budgetMs: number;
  readonly overBudget: boolean;
  readonly canCancel: boolean;
  readonly finishing: boolean;
  readonly runsAt: PlaceAt;
  readonly carries: readonly MoveCarry[];
  readonly interruptsTurn: boolean;
  readonly reason?: string;
  /// Why it stopped, from Rust; absent from an older app.
  readonly failure?: MoveFailure;
  readonly canRetry: boolean;
}

export interface PlaceState {
  readonly mode: PlaceMode;
  readonly at: PlaceAt;
  readonly cloudName?: string;
  readonly move?: MoveView;
  /// Why the cloud control cannot change the place now (Rust `priority::control`); none when it can.
  readonly blocked?: HybridBlocked;
  /// Every slot is held: the chats holding them (Rust `priority::control`, `Admit::Full`).
  readonly holders?: readonly SlotHolder[];
  /// A hybrid start under way or just ended (RFD 0078): the chat started here while its Cloud
  /// machine boots. The three-state control draws it.
  readonly start?: HybridStart;
  /// Keep Running (high priority) under a known plan (Rust `priority::control`'s `keep`, `priority::view`).
  readonly keep?: PlaceKeep;
  /// RFD 0080's one computer status for the chat (Rust `cloud_computer_status_live`): what the status line says.
  readonly status?: ComputerStatus;
  /// The choices the control offers (the app's `CloudPlaceFlows.offeredModes`): all three under Cloud Toggle,
  /// Local and Auto under AutoCloud alone (AutoCloud off or on for this chat), none while both are off.
  /// Missing from an older app: the control reads Cloud Toggle's switch, as before.
  readonly modes?: readonly PlaceMode[];
  /// RFD 0080 piece 4: what AutoSize did to the chat's computer (Rust `autosize_row::Row`, oldest first), behind
  /// `cmux.cloud.autosizeRows`; absent while there is none.
  readonly autosize?: readonly AutoSizeRow[];
}

/// Keep Running's state for one chat: asked for (`priority`), holding a slot (`lit`) or waiting for one, and the plan's slots.
export interface PlaceKeep {
  readonly priority: "normal" | "high";
  readonly lit: boolean;
  readonly waiting: boolean;
  readonly used: number;
  readonly total: number;
}

export type EvacuateChatState = "queued" | "moving" | "live" | "failed" | "cancelled";

/// One chat of a running Evacuate: it moves to its own Cloud VM, up to a few at once.
export interface EvacuateChat {
  readonly session: string;
  readonly title: string;
  readonly state: EvacuateChatState;
  readonly step?: MoveStep;
  readonly reason?: string;
}

/// The session list's Evacuate: the counts, and (when the app sends them) one entry per chat and the
/// clock. `chats` is optional: counts alone still draw the summary and the bar.
export interface EvacuateState {
  readonly running: number;
  readonly done: number;
  readonly failed: number;
  readonly total: number;
  readonly chats?: readonly EvacuateChat[];
  /// Which way the chats move; `toLocal` is Bring Back to This Mac. Default `toCloud`.
  readonly direction?: MoveDirection;
  /// How many chats Bring Back could bring home now (the app counts); none hides the button.
  readonly canBringBack?: number;
  readonly startedMs?: number;
  readonly elapsedMs?: number;
}

const MODES: readonly PlaceMode[] = ["local", "cloud", "auto"];
const MODE_SET: ReadonlySet<unknown> = new Set(MODES);
const AUTO_REASONS: readonly AutoReason[] = ["sleep", "lowBattery", "memory", "disk", "away", "longTurn"];
const AUTO_REASON_SET: ReadonlySet<unknown> = new Set(AUTO_REASONS);
const CARRY_KINDS: readonly CarryKind[] = ["history", "turn", "queue", "draft", "branch", "changes"];
const CARRY_KIND_SET: ReadonlySet<unknown> = new Set(CARRY_KINDS);
const CARRY_HOWS: readonly CarryHow[] = ["carried", "continues", "interrupted"];
const CARRY_HOW_SET: ReadonlySet<unknown> = new Set(CARRY_HOWS);
const STATES: readonly MoveStateName[] = ["moving", "live", "failed", "cancelled"];
const STATE_SET: ReadonlySet<unknown> = new Set(STATES);
const CHIP_STATES: readonly MoveChipState[] = [
  "settingUp",
  "copying",
  "switching",
  "capturing",
  "restoring",
  "partial",
  "failed",
  "notMoved",
];
const CHIP_STATE_SET: ReadonlySet<unknown> = new Set(CHIP_STATES);
const FAILURE_CAUSES: readonly MoveFailureCause[] = ["agentNotOnTarget", "refused", "timedOut", "other"];
const FAILURE_CAUSE_SET: ReadonlySet<unknown> = new Set(FAILURE_CAUSES);
const MOVE_STEP_INDEX: ReadonlyMap<unknown, number> = new Map(MOVE_STEPS.map((step, index) => [step, index]));

/// Rust's `failure`, or none when it is not one this page knows.
function moveFailureOf(value: unknown): MoveFailure | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const raw = value as Record<string, unknown>;
  if (!FAILURE_CAUSE_SET.has(raw.cause)) return undefined;
  const out: { cause: MoveFailureCause; code?: string; agent?: string; said?: string } = {
    cause: raw.cause as MoveFailureCause,
  };
  if (typeof raw.code === "string" && raw.code.trim()) out.code = raw.code;
  if (typeof raw.agent === "string" && raw.agent.trim()) out.agent = raw.agent;
  if (typeof raw.said === "string" && raw.said.trim()) out.said = raw.said;
  return out;
}

const num = (value: unknown, fallback: number): number =>
  typeof value === "number" && Number.isFinite(value) ? value : fallback;
const text = (value: unknown): string => (typeof value === "string" ? value : "");

function triggerOf(value: unknown): MoveTrigger {
  if (value === "evacuate") return "evacuate";
  const auto = (value as { auto?: unknown } | null)?.auto;
  if (typeof auto === "string" && AUTO_REASON_SET.has(auto)) return { auto: auto as AutoReason };
  return "person";
}

function carriesOf(value: unknown): MoveCarry[] {
  if (!Array.isArray(value)) return [];
  const out: MoveCarry[] = [];
  for (let i = 0; i < value.length; i += 1) {
    const entry = value[i];
    if (!entry || typeof entry !== "object") continue;
    const raw = entry as Record<string, unknown>;
    if (!CARRY_KIND_SET.has(raw.kind)) continue;
    const how = CARRY_HOW_SET.has(raw.how) ? (raw.how as CarryHow) : "carried";
    const carry: { kind: CarryKind; how: CarryHow; count?: number; name?: string } = {
      kind: raw.kind as CarryKind,
      how,
    };
    if (typeof raw.count === "number") carry.count = raw.count;
    if (typeof raw.name === "string" && raw.name) carry.name = raw.name;
    out.push(carry);
  }
  return out;
}

/// The move the app reports, or none when the value is not one (a half-written push draws nothing).
export function moveOf(value: unknown): MoveView | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const raw = value as Record<string, unknown>;
  const defaultStepIndex = MOVE_STEP_INDEX.get(raw.step);
  if (defaultStepIndex === undefined || !STATE_SET.has(raw.state)) return undefined;
  const step = raw.step as MoveStep;
  const state = raw.state as MoveStateName;
  const direction: MoveDirection = raw.direction === "toLocal" ? "toLocal" : "toCloud";
  const chipState = CHIP_STATE_SET.has(raw.chipState) ? (raw.chipState as MoveChipState) : undefined;
  const carries = carriesOf(raw.carries);
  const failure = moveFailureOf(raw.failure);
  const elapsedMs = num(raw.elapsedMs, 0);
  let interruptsTurn = raw.interruptsTurn === true;
  if (!interruptsTurn) {
    for (let i = 0; i < carries.length; i += 1) {
      if (carries[i]!.how === "interrupted") {
        interruptsTurn = true;
        break;
      }
    }
  }
  return {
    session: text(raw.session),
    direction,
    trigger: triggerOf(raw.trigger),
    from: text(raw.from),
    to: text(raw.to),
    state,
    ...(chipState ? { chipState } : {}),
    step,
    stepIndex: num(raw.stepIndex, defaultStepIndex),
    stepCount: num(raw.stepCount, MOVE_STEPS.length),
    // The app's `startedMs` is its monotonic clock (uptime), not wall time, so `Date.now() - startedMs`
    // is meaningless here. Its `elapsedMs` is current when it sends: the page ticks from arrival.
    startedMs: Date.now() - elapsedMs,
    elapsedMs,
    budgetMs: num(raw.budgetMs, 10_000),
    overBudget: raw.overBudget === true,
    canCancel: raw.canCancel === true,
    finishing: raw.finishing === true,
    runsAt: raw.runsAt === "cloud" ? "cloud" : "local",
    carries,
    interruptsTurn,
    ...(typeof raw.reason === "string" && raw.reason ? { reason: raw.reason } : {}),
    ...(failure ? { failure } : {}),
    canRetry: raw.canRetry === true,
  };
}

/// `tabState.place`, or none when the app sends none (a chat the moves do not cover).
const BLOCKED_WHYS = [
  "signed-out",
  "no-plan",
  "no-cloud",
  "hours-spent",
  "trial-ended",
  "offline",
  "move-failed",
  "slept",
  "trial-full",
] as const satisfies readonly HybridBlockedWhy[];
const BLOCKED_WHY_SET: ReadonlySet<unknown> = new Set(BLOCKED_WHYS);

function blockedOf(value: unknown): HybridBlocked | undefined {
  const why = value && typeof value === "object" ? (value as Record<string, unknown>).why : undefined;
  return BLOCKED_WHY_SET.has(why) ? { why: why as HybridBlockedWhy } : undefined;
}

function holdersOf(value: unknown): SlotHolder[] | undefined {
  if (!Array.isArray(value)) return undefined;
  const holders: SlotHolder[] = [];
  for (let i = 0; i < value.length; i += 1) {
    const entry = value[i];
    if (!entry || typeof entry !== "object") continue;
    const raw = entry as Record<string, unknown>;
    if (typeof raw.session === "string" && raw.session) {
      holders.push({ session: raw.session, title: text(raw.title) });
    }
  }
  return holders.length > 0 ? holders : undefined;
}

function count(value: unknown): number {
  return typeof value === "number" && Number.isFinite(value) && value >= 0 ? Math.floor(value) : 0;
}

function keepOf(value: unknown): PlaceKeep | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const raw = value as Record<string, unknown>;
  return {
    priority: raw.priority === "high" ? "high" : "normal",
    lit: raw.lit === true,
    waiting: raw.waiting === true,
    used: count(raw.used),
    total: count(raw.total),
  };
}

export function placeOf(value: unknown): PlaceState | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const raw = value as Record<string, unknown>;
  if (!MODE_SET.has(raw.mode)) return undefined;
  const move = moveOf(raw.move);
  const blocked = blockedOf(raw.blocked);
  const holders = holdersOf(raw.holders);
  const start = hybridStartOf(raw.start);
  const keep = keepOf(raw.keep);
  const status = computerStatusOf(raw.status);
  let modes: PlaceMode[] | undefined;
  if (Array.isArray(raw.modes)) {
    let hasLocal = false;
    let hasCloud = false;
    let hasAuto = false;
    const rawModes = raw.modes as readonly unknown[];
    for (let i = 0; i < rawModes.length; i += 1) {
      const m = rawModes[i];
      if (m === "local") hasLocal = true;
      else if (m === "cloud") hasCloud = true;
      else if (m === "auto") hasAuto = true;
    }
    modes = [];
    if (hasLocal) modes.push("local");
    if (hasCloud) modes.push("cloud");
    if (hasAuto) modes.push("auto");
  }
  const autosize = autoSizeRowsOf(raw.autosize);
  return {
    mode: raw.mode as PlaceMode,
    at: raw.at === "cloud" ? "cloud" : "local",
    ...(typeof raw.cloudName === "string" && raw.cloudName ? { cloudName: raw.cloudName } : {}),
    ...(move ? { move } : {}),
    ...(blocked ? { blocked } : {}),
    ...(holders ? { holders } : {}),
    ...(start ? { start } : {}),
    ...(keep ? { keep } : {}),
    ...(status ? { status } : {}),
    ...(modes ? { modes } : {}),
    ...(autosize ? { autosize } : {}),
  };
}

const CHAT_STATES: readonly EvacuateChatState[] = ["queued", "moving", "live", "failed", "cancelled"];
const CHAT_STATE_SET: ReadonlySet<unknown> = new Set(CHAT_STATES);

function evacuateChatsOf(value: unknown): EvacuateChat[] | undefined {
  if (!Array.isArray(value)) return undefined;
  const out: EvacuateChat[] = [];
  for (let i = 0; i < value.length; i += 1) {
    const entry = value[i];
    if (!entry || typeof entry !== "object") continue;
    const raw = entry as Record<string, unknown>;
    if (!CHAT_STATE_SET.has(raw.state)) continue;
    const step = MOVE_STEP_INDEX.has(raw.step) ? (raw.step as MoveStep) : undefined;
    const chat: {
      session: string;
      title: string;
      state: EvacuateChatState;
      step?: MoveStep;
      reason?: string;
    } = {
      session: text(raw.session),
      title: text(raw.title),
      state: raw.state as EvacuateChatState,
    };
    if (step) chat.step = step;
    if (typeof raw.reason === "string" && raw.reason) chat.reason = raw.reason;
    out.push(chat);
  }
  return out;
}

export function evacuateOf(value: unknown): EvacuateState | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const raw = value as Record<string, unknown>;
  const chats = evacuateChatsOf(raw.chats);
  const elapsedMs = num(raw.elapsedMs, 0);
  return {
    running: num(raw.running, 0),
    done: num(raw.done, 0),
    failed: num(raw.failed, 0),
    total: num(raw.total, 0),
    ...(chats ? { chats } : {}),
    ...(raw.direction === "toLocal" ? { direction: "toLocal" as const } : {}),
    // An explicit 0 is the app's answer (none left to bring back), never a cue to fall back to the last run's count.
    ...(typeof raw.canBringBack === "number" && Number.isFinite(raw.canBringBack) && raw.canBringBack >= 0
      ? { canBringBack: Math.floor(raw.canBringBack) }
      : {}),
    // `startedMs` is rebased as in `moveOf`: the app's value is its monotonic clock, so it is ignored.
    startedMs: Date.now() - elapsedMs,
    elapsedMs,
  };
}

/// The Evacuate's counts: from `chats` when the app sent them (waiting and moving are both still to
/// do), else the app's own numbers.
export function evacuateCounts(state: EvacuateState): { running: number; done: number; failed: number; total: number } {
  const { chats } = state;
  if (!chats) return { running: state.running, done: state.done, failed: state.failed, total: state.total };
  let running = 0;
  let done = 0;
  let failed = 0;
  for (let i = 0; i < chats.length; i += 1) {
    const s = chats[i]!.state;
    if (s === "queued" || s === "moving") running += 1;
    else if (s === "live") done += 1;
    else if (s === "failed") failed += 1;
  }
  return { running, done, failed, total: chats.length };
}

/// Nothing to draw but the idle button: no Evacuate has run, or it left no chats.
export function evacuateIdle(state: EvacuateState | undefined): boolean {
  if (!state) return true;
  return state.chats ? state.chats.length === 0 : state.total === 0;
}

export function evacuateRunning(state: EvacuateState | undefined): boolean {
  if (!state) return false;
  const chats = state.chats;
  if (!chats) return state.running > 0;
  for (let i = 0; i < chats.length; i += 1) {
    const s = chats[i]!.state;
    if (s === "queued" || s === "moving") return true;
  }
  return false;
}

/// The chats that failed, for Retry.
export function failedSessions(state: EvacuateState): string[] {
  const chats = state.chats;
  if (!chats || chats.length === 0) return [];
  const out: string[] = [];
  for (let i = 0; i < chats.length; i += 1) {
    const chat = chats[i]!;
    if (chat.state === "failed" && chat.session) out.push(chat.session);
  }
  return out;
}

/// One mark per chat for the segmented bar; counts alone give done, then moving, then failed, then waiting.
export function evacuateSegments(state: EvacuateState): EvacuateChatState[] {
  if (state.chats) {
    const chats = state.chats;
    const out: EvacuateChatState[] = [];
    for (let i = 0; i < chats.length; i += 1) out.push(chats[i]!.state);
    return out;
  }
  const { running, done, failed, total } = state;
  const waiting = Math.max(0, total - done - failed - running);
  const out: EvacuateChatState[] = [];
  for (let i = 0; i < done; i += 1) out.push("live");
  for (let i = 0; i < failed; i += 1) out.push("failed");
  for (let i = 0; i < running; i += 1) out.push("moving");
  for (let i = 0; i < waiting; i += 1) out.push("queued");
  return out;
}

/// The Evacuate's clock now: ticks from `startedMs` while chats move, the app's `elapsedMs` after.
export function evacuateElapsed(state: EvacuateState, nowMs: number): number {
  const base = state.elapsedMs ?? 0;
  if (!evacuateRunning(state) || state.startedMs === undefined) return base;
  return Math.max(base, nowMs - state.startedMs, 0);
}

/// The step's label key: the machine step reads differently going to this Mac.
export function stepKey(step: MoveStep, direction: MoveDirection): StringKey {
  if (step === "machine" && direction === "toLocal") return "place.step.machineLocal";
  return `place.step.${step}` as StringKey;
}

/// What a move is doing now. One that counts no steps (Cloud v2's) says it waits for the person's Cloud machine in the
/// words a Cloud start has for it.
export function moveStepKey(move: Pick<MoveView, "step" | "direction" | "stepCount">): StringKey {
  if (!move.stepCount && move.step === "machine" && move.direction === "toCloud") return "cloudStart.stage.machine";
  return stepKey(move.step, move.direction);
}

export function triggerKey(trigger: MoveTrigger): StringKey | undefined {
  if (trigger === "person") return undefined;
  if (trigger === "evacuate") return "place.trigger.evacuate";
  return `place.trigger.${trigger.auto}` as StringKey;
}

/// The move's clock now: ticks from `startedMs` while it runs, the app's `elapsedMs` once it ended.
export function elapsedNow(move: MoveView, nowMs: number): number {
  if (move.state !== "moving") return move.elapsedMs;
  return Math.max(move.elapsedMs, nowMs - move.startedMs, 0);
}

/// "4.2": seconds with one decimal under 10 s, whole seconds above.
export function seconds(ms: number): string {
  const value = Math.max(0, ms) / 1000;
  return value < 10 ? value.toFixed(1) : String(Math.round(value));
}

/// The carries as the card lists them, in the order the app sent. A turn that interrupts is listed
/// first so it is read before the freeze.
export function orderedCarries(move: MoveView): MoveCarry[] {
  const carries = move.carries;
  const len = carries.length;
  if (len <= 1) return carries.slice();
  let seenNonTurn = false;
  let needsReorder = false;
  for (let i = 0; i < len; i += 1) {
    if (carries[i]!.kind === "turn") {
      if (seenNonTurn) {
        needsReorder = true;
        break;
      }
    } else {
      seenNonTurn = true;
    }
  }
  if (!needsReorder) return carries.slice();
  const out: MoveCarry[] = [];
  for (let i = 0; i < len; i += 1) {
    const carry = carries[i]!;
    if (carry.kind === "turn") out.push(carry);
  }
  for (let i = 0; i < len; i += 1) {
    const carry = carries[i]!;
    if (carry.kind !== "turn") out.push(carry);
  }
  return out;
}

/// Which looks of the card draw which part is a design question; what is true is not: Cancel only
/// while `canCancel`, Retry only on a failure.
export function moveActions(move: MoveView): { cancel: boolean; retry: boolean; finishing: boolean } {
  return {
    cancel: move.state === "moving" && move.canCancel && !move.finishing,
    retry: move.state === "failed" && move.canRetry,
    finishing: move.state === "moving" && move.finishing,
  };
}

/// Where the chat runs, named: the move's own words for the old and new place, else the mode's.
export function runsAtName(move: MoveView): string {
  const toCloud = move.direction === "toCloud";
  const [cloudName, localName] = toCloud ? [move.to, move.from] : [move.from, move.to];
  return move.runsAt === "cloud" ? cloudName : localName;
}

/// The Rust gate: a failure at or after `attach` leaves the chat at the new place.
export function landedOnFailure(move: MoveView): boolean {
  return move.state === "failed" && move.runsAt === (move.direction === "toCloud" ? "cloud" : "local");
}

/// How many chats Bring Back to This Mac offers: the app's count, else (after an Evacuate to Cloud)
/// the chats that arrived.
export function bringBackCount(state: EvacuateState | undefined): number {
  if (!state) return 0;
  if (state.canBringBack !== undefined) return state.canBringBack;
  if (state.direction === "toLocal") return 0;
  const chats = state.chats;
  if (!chats) return state.done;
  let done = 0;
  for (let i = 0; i < chats.length; i += 1) {
    if (chats[i]!.state === "live") done += 1;
  }
  return done;
}
