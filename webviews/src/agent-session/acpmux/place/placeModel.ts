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

/// The copy's phases a bridging step names (`moves::seed::Progress::phase`).
export const BRIDGE_PHASES = ["upload", "clone", "fetch", "bundle", "checkout", "submodules", "lfs", "copy"] as const;
export type BridgePhase = (typeof BRIDGE_PHASES)[number];

/// One bridging step: the work inside a move step that carries the chat's folder across (Rust's
/// `place::bridge::Bridge`), with its counts and time.
export interface MoveBridge {
  readonly step: MoveStep;
  readonly phase: BridgePhase;
  readonly state: "running" | "done";
  readonly ms: number;
  readonly unit?: "files" | "bytes" | "objects";
  readonly done?: number;
  readonly total?: number;
  /// Bytes a second so far.
  readonly rate?: number;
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
  /// The bridging steps so far, in order (none before the copy reports, or from an app that sends none).
  readonly bridges?: readonly MoveBridge[];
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
const AUTO_REASONS: readonly AutoReason[] = ["sleep", "lowBattery", "memory", "disk", "away", "longTurn"];
const CARRY_KINDS: readonly CarryKind[] = ["history", "turn", "queue", "draft", "branch", "changes"];
const CARRY_HOWS: readonly CarryHow[] = ["carried", "continues", "interrupted"];
const STATES: readonly MoveStateName[] = ["moving", "live", "failed", "cancelled"];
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
const FAILURE_CAUSES: readonly MoveFailureCause[] = ["agentNotOnTarget", "refused", "timedOut", "other"];

/// Rust's `failure`, or none when it is not one this page knows.
function moveFailureOf(value: unknown): MoveFailure | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const raw = value as Record<string, unknown>;
  if (!(FAILURE_CAUSES as readonly unknown[]).includes(raw.cause)) return undefined;
  const word = (key: string) =>
    typeof raw[key] === "string" && (raw[key] as string).trim() ? { [key]: raw[key] as string } : {};
  return { cause: raw.cause as MoveFailureCause, ...word("code"), ...word("agent"), ...word("said") };
}

const num = (value: unknown, fallback: number): number =>
  typeof value === "number" && Number.isFinite(value) ? value : fallback;
const text = (value: unknown): string => (typeof value === "string" ? value : "");

function triggerOf(value: unknown): MoveTrigger {
  if (value === "evacuate") return "evacuate";
  const auto = (value as { auto?: unknown } | null)?.auto;
  if (typeof auto === "string" && (AUTO_REASONS as readonly string[]).includes(auto))
    return { auto: auto as AutoReason };
  return "person";
}

function carriesOf(value: unknown): MoveCarry[] {
  if (!Array.isArray(value)) return [];
  return value.flatMap((entry: unknown): MoveCarry[] => {
    const raw = (entry ?? {}) as Record<string, unknown>;
    if (!(CARRY_KINDS as readonly unknown[]).includes(raw.kind)) return [];
    const how = (CARRY_HOWS as readonly unknown[]).includes(raw.how) ? (raw.how as CarryHow) : "carried";
    return [
      {
        kind: raw.kind as CarryKind,
        how,
        ...(typeof raw.count === "number" ? { count: raw.count } : {}),
        ...(typeof raw.name === "string" && raw.name ? { name: raw.name } : {}),
      },
    ];
  });
}

const BRIDGE_UNITS = ["files", "bytes", "objects"] as const;

function bridgesOf(value: unknown): MoveBridge[] {
  if (!Array.isArray(value)) return [];
  return value.flatMap((entry: unknown): MoveBridge[] => {
    const raw = (entry ?? {}) as Record<string, unknown>;
    if (!(MOVE_STEPS as readonly unknown[]).includes(raw.step)) return [];
    if (!(BRIDGE_PHASES as readonly unknown[]).includes(raw.phase)) return [];
    const unit = (BRIDGE_UNITS as readonly unknown[]).includes(raw.unit) ? (raw.unit as MoveBridge["unit"]) : undefined;
    const total = typeof raw.total === "number" && raw.total > 0 ? raw.total : undefined;
    return [
      {
        step: raw.step as MoveStep,
        phase: raw.phase as BridgePhase,
        state: raw.state === "done" ? "done" : "running",
        ms: num(raw.ms, 0),
        ...(unit && total ? { unit, total, done: Math.min(num(raw.done, 0), total) } : {}),
        ...(typeof raw.rate === "number" && raw.rate > 0 ? { rate: raw.rate } : {}),
      },
    ];
  });
}

/// The bridging steps of `step` (the running one by default).
export function bridgesOfStep(move: MoveView, step: MoveStep = move.step): MoveBridge[] {
  return (move.bridges ?? []).filter((bridge) => bridge.step === step);
}

/// A bridge's done share in 0...1, none when it counts nothing.
export function bridgeFraction(bridge: MoveBridge): number | undefined {
  if (!bridge.total) return undefined;
  return Math.min(1, Math.max(0, (bridge.done ?? 0) / bridge.total));
}

/// The move the app reports, or none when the value is not one (a half-written push draws nothing).
export function moveOf(value: unknown): MoveView | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const raw = value as Record<string, unknown>;
  const step = (MOVE_STEPS as readonly unknown[]).includes(raw.step) ? (raw.step as MoveStep) : undefined;
  const state = (STATES as readonly unknown[]).includes(raw.state) ? (raw.state as MoveStateName) : undefined;
  if (!step || !state) return undefined;
  const direction: MoveDirection = raw.direction === "toLocal" ? "toLocal" : "toCloud";
  const chipState = (CHIP_STATES as readonly unknown[]).includes(raw.chipState)
    ? (raw.chipState as MoveChipState)
    : undefined;
  const carries = carriesOf(raw.carries);
  const failure = moveFailureOf(raw.failure);
  const bridges = bridgesOf(raw.bridges);
  return {
    session: text(raw.session),
    direction,
    trigger: triggerOf(raw.trigger),
    from: text(raw.from),
    to: text(raw.to),
    state,
    ...(chipState ? { chipState } : {}),
    step,
    stepIndex: num(raw.stepIndex, MOVE_STEPS.indexOf(step)),
    stepCount: num(raw.stepCount, MOVE_STEPS.length),
    // The app's `startedMs` is its monotonic clock (uptime), not wall time, so `Date.now() - startedMs`
    // is meaningless here. Its `elapsedMs` is current when it sends: the page ticks from arrival.
    startedMs: Date.now() - num(raw.elapsedMs, 0),
    elapsedMs: num(raw.elapsedMs, 0),
    budgetMs: num(raw.budgetMs, 10_000),
    overBudget: raw.overBudget === true,
    canCancel: raw.canCancel === true,
    finishing: raw.finishing === true,
    runsAt: raw.runsAt === "cloud" ? "cloud" : "local",
    carries,
    interruptsTurn: raw.interruptsTurn === true || carries.some((carry) => carry.how === "interrupted"),
    ...(typeof raw.reason === "string" && raw.reason ? { reason: raw.reason } : {}),
    ...(failure ? { failure } : {}),
    canRetry: raw.canRetry === true,
    ...(bridges.length > 0 ? { bridges } : {}),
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

function blockedOf(value: unknown): HybridBlocked | undefined {
  const why = value && typeof value === "object" ? (value as Record<string, unknown>).why : undefined;
  return (BLOCKED_WHYS as readonly unknown[]).includes(why) ? { why: why as HybridBlockedWhy } : undefined;
}

function holdersOf(value: unknown): SlotHolder[] | undefined {
  if (!Array.isArray(value)) return undefined;
  const holders = value.flatMap((entry: unknown): SlotHolder[] => {
    const raw = (entry ?? {}) as Record<string, unknown>;
    return typeof raw.session === "string" && raw.session ? [{ session: raw.session, title: text(raw.title) }] : [];
  });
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
  if (!(MODES as readonly unknown[]).includes(raw.mode)) return undefined;
  const move = moveOf(raw.move);
  const blocked = blockedOf(raw.blocked);
  const holders = holdersOf(raw.holders);
  const start = hybridStartOf(raw.start);
  const keep = keepOf(raw.keep);
  const status = computerStatusOf(raw.status);
  const modes = Array.isArray(raw.modes)
    ? MODES.filter((mode) => (raw.modes as readonly unknown[]).includes(mode))
    : undefined;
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

function evacuateChatsOf(value: unknown): EvacuateChat[] | undefined {
  if (!Array.isArray(value)) return undefined;
  return value.flatMap((entry: unknown): EvacuateChat[] => {
    const raw = (entry ?? {}) as Record<string, unknown>;
    if (!(CHAT_STATES as readonly unknown[]).includes(raw.state)) return [];
    const step = (MOVE_STEPS as readonly unknown[]).includes(raw.step) ? (raw.step as MoveStep) : undefined;
    return [
      {
        session: text(raw.session),
        title: text(raw.title),
        state: raw.state as EvacuateChatState,
        ...(step ? { step } : {}),
        ...(typeof raw.reason === "string" && raw.reason ? { reason: raw.reason } : {}),
      },
    ];
  });
}

export function evacuateOf(value: unknown): EvacuateState | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const raw = value as Record<string, unknown>;
  const chats = evacuateChatsOf(raw.chats);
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
    startedMs: Date.now() - num(raw.elapsedMs, 0),
    elapsedMs: num(raw.elapsedMs, 0),
  };
}

/// The Evacuate's counts: from `chats` when the app sent them (waiting and moving are both still to
/// do), else the app's own numbers.
export function evacuateCounts(state: EvacuateState): { running: number; done: number; failed: number; total: number } {
  const { chats } = state;
  if (!chats) return { running: state.running, done: state.done, failed: state.failed, total: state.total };
  const count = (...names: EvacuateChatState[]) => chats.filter((chat) => names.includes(chat.state)).length;
  return { running: count("queued", "moving"), done: count("live"), failed: count("failed"), total: chats.length };
}

/// Nothing to draw but the idle button: no Evacuate has run, or it left no chats.
export function evacuateIdle(state: EvacuateState | undefined): boolean {
  return !state || evacuateCounts(state).total === 0;
}

export function evacuateRunning(state: EvacuateState | undefined): boolean {
  return !!state && evacuateCounts(state).running > 0;
}

/// The chats that failed, for Retry.
export function failedSessions(state: EvacuateState): string[] {
  return (state.chats ?? []).filter((chat) => chat.state === "failed" && chat.session).map((chat) => chat.session);
}

/// One mark per chat for the segmented bar; counts alone give done, then moving, then failed, then waiting.
export function evacuateSegments(state: EvacuateState): EvacuateChatState[] {
  if (state.chats) return state.chats.map((chat) => chat.state);
  const { running, done, failed, total } = evacuateCounts(state);
  const waiting = Math.max(0, total - done - failed - running);
  return [
    ...Array<EvacuateChatState>(done).fill("live"),
    ...Array<EvacuateChatState>(failed).fill("failed"),
    ...Array<EvacuateChatState>(running).fill("moving"),
    ...Array<EvacuateChatState>(waiting).fill("queued"),
  ];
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
  const turn = move.carries.filter((carry) => carry.kind === "turn");
  return [...turn, ...move.carries.filter((carry) => carry.kind !== "turn")];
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
  return state.direction === "toLocal" ? 0 : evacuateCounts(state).done;
}
