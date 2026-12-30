// RFD 0080 (AUTO-first agentic computers): the typed state the status line and the popover rows read,
// and the pure functions that turn it into words. React only draws what these return; the daemon
// (acpmux, Rust) owns the state itself. Every word comes from the pane's string table.
import type { StringKey, Translate } from "../i18n";
import { releaseFlagOn } from "../../../experiments/releaseFlags";

export type ComputerHome = "this_mac" | "cloud" | "peer";
export type ComputerPhase =
  | "running"
  | "preparing"
  | "moving"
  | "move_failed"
  | "reconnecting"
  | "sleeping"
  | "paused_spend_cap"
  | "paused_pool_spent"
  | "staying_local_slots_full";
export type MoveFailure = "network_dropped" | "mac_slept" | "refused" | "other";
export type WhyReason =
  | "mac_memory_pressure"
  | "mac_busy"
  | "lid_closed"
  | "grew_for_memory"
  | "person_moved"
  | "slots_full"
  | "spend_cap";

/// Mirrors the daemon's `ComputerStatus` (serde snake_case).
export type ComputerStatus = {
  session_id: string;
  home: ComputerHome;
  phase: ComputerPhase;
  phase_since_ms?: number;
  move?: { direction: "to_cloud" | "to_mac"; cancellable: boolean; failure?: MoveFailure };
  /// Only when the chat has a cloud computer.
  shape?: { vcpu: number; memory_gib: number };
  size: { mode: "auto" } | { mode: "pinned"; vcpu: number; memory_gib: number };
  /// `until_ms` absent means until the person says.
  sleep: { mode: "auto" } | { mode: "keep_awake"; until_ms?: number };
  why?: { at_ms: number; reason: WhyReason; command?: string };
};

export type StatusActionId = "cancel" | "retry" | "raise_limit" | "run_on_mac" | "pause_one" | "upgrade";
export type StatusAction = { id: StatusActionId; label: string };
export type StatusLineText = { text: string; actions: StatusAction[] };

const FAILURE_KEY: Record<MoveFailure, StringKey> = {
  network_dropped: "computer.status.failNetwork",
  mac_slept: "computer.status.failMacSlept",
  refused: "computer.status.failRefused",
  other: "computer.status.failOther",
};

const PLACE_KEY: Record<ComputerHome, StringKey> = {
  this_mac: "computer.place.thisMac",
  cloud: "computer.place.cloud",
  peer: "computer.place.peer",
};

const SIMPLE_WHY_KEY: Record<Exclude<WhyReason, "grew_for_memory" | "person_moved">, StringKey> = {
  mac_memory_pressure: "computer.why.mac_memory_pressure",
  mac_busy: "computer.why.mac_busy",
  lid_closed: "computer.why.lid_closed",
  slots_full: "computer.why.slots_full",
  spend_cap: "computer.why.spend_cap",
};

function isComputerHome(value: unknown): value is ComputerHome {
  return value === "this_mac" || value === "cloud" || value === "peer";
}

function isComputerPhase(value: unknown): value is ComputerPhase {
  switch (value) {
    case "running":
    case "preparing":
    case "moving":
    case "move_failed":
    case "reconnecting":
    case "sleeping":
    case "paused_spend_cap":
    case "paused_pool_spent":
    case "staying_local_slots_full":
      return true;
    default:
      return false;
  }
}

function isMoveFailure(value: unknown): value is MoveFailure {
  return value === "network_dropped" || value === "mac_slept" || value === "refused" || value === "other";
}

function isWhyReason(value: unknown): value is WhyReason {
  switch (value) {
    case "mac_memory_pressure":
    case "mac_busy":
    case "lid_closed":
    case "grew_for_memory":
    case "person_moved":
    case "slots_full":
    case "spend_cap":
      return true;
    default:
      return false;
  }
}

const finite = (value: unknown): value is number => typeof value === "number" && Number.isFinite(value);
const record = (value: unknown): Record<string, unknown> | undefined =>
  value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : undefined;

/// `place.status` as the app sends it (Rust `cloud_computer_status_live`), or none when it is not one. A phase
/// newer than this page (Rust's `paused`) is none too: the line has no words for it, so it draws nothing.
export function computerStatusOf(value: unknown): ComputerStatus | undefined {
  const raw = record(value);
  if (!raw || typeof raw.session_id !== "string" || !raw.session_id) return undefined;
  const home = raw.home;
  const phase = raw.phase;
  if (!isComputerHome(home) || !isComputerPhase(phase)) return undefined;

  const size = record(raw.size);
  const sleep = record(raw.sleep);
  const status: ComputerStatus = {
    session_id: raw.session_id,
    home,
    phase,
    size:
      size?.mode === "pinned" && finite(size.vcpu) && finite(size.memory_gib)
        ? { mode: "pinned", vcpu: size.vcpu, memory_gib: size.memory_gib }
        : { mode: "auto" },
    sleep:
      sleep?.mode === "keep_awake"
        ? finite(sleep.until_ms)
          ? { mode: "keep_awake", until_ms: sleep.until_ms }
          : { mode: "keep_awake" }
        : { mode: "auto" },
  };

  if (finite(raw.phase_since_ms)) status.phase_since_ms = raw.phase_since_ms;

  const move = record(raw.move);
  if (move) {
    const parsedMove: NonNullable<ComputerStatus["move"]> = {
      direction: move.direction === "to_mac" ? "to_mac" : "to_cloud",
      cancellable: move.cancellable === true,
    };
    if (isMoveFailure(move.failure)) parsedMove.failure = move.failure;
    status.move = parsedMove;
  }

  const shape = record(raw.shape);
  if (shape && finite(shape.vcpu) && finite(shape.memory_gib)) {
    status.shape = { vcpu: shape.vcpu, memory_gib: shape.memory_gib };
  }

  const why = record(raw.why);
  if (why && finite(why.at_ms) && isWhyReason(why.reason)) {
    const parsedWhy: NonNullable<ComputerStatus["why"]> = {
      at_ms: why.at_ms,
      reason: why.reason,
    };
    if (typeof why.command === "string" && why.command) parsedWhy.command = why.command;
    status.why = parsedWhy;
  }

  return status;
}

/// Whether the line counts seconds in this phase (the mount ticks then, and only then).
export function statusTicks(status: ComputerStatus): boolean {
  return (status.phase === "preparing" || status.phase === "moving") && status.phase_since_ms !== undefined;
}

/// Whole seconds since the phase began; never negative, none when the daemon sent no start.
export function elapsedSeconds(status: ComputerStatus, nowMs: number): number {
  const since = status.phase_since_ms;
  if (since === undefined) return 0;
  const delta = nowMs - since;
  return delta > 0 ? Math.floor(delta / 1000) : 0;
}

/// What the status line says and offers. Undefined while the chat simply runs where it is: the line
/// is empty then, and takes no room.
export function statusLine(status: ComputerStatus, nowMs: number, t: Translate): StatusLineText | undefined {
  switch (status.phase) {
    case "running":
      return undefined;
    case "preparing":
      return { text: t("computer.status.preparing", { seconds: elapsedSeconds(status, nowMs) }), actions: [] };
    case "moving": {
      const key = status.move?.direction === "to_mac" ? "computer.status.moveToMac" : "computer.status.moveToCloud";
      return {
        text: t(key, { seconds: elapsedSeconds(status, nowMs) }),
        actions: status.move?.cancellable === false ? [] : [{ id: "cancel", label: t("computer.action.cancel") }],
      };
    }
    case "move_failed": {
      const failure = status.move?.failure;
      const head = t("computer.status.moveFailed");
      const stillOn = t("computer.status.stillOn", { place: t(PLACE_KEY[status.home]) });
      return {
        text: failure ? `${head} · ${t(FAILURE_KEY[failure])} · ${stillOn}` : `${head} · ${stillOn}`,
        actions: [{ id: "retry", label: t("computer.action.retry") }],
      };
    }
    case "reconnecting":
      return { text: t("computer.status.reconnecting"), actions: [] };
    case "sleeping":
      return { text: t("computer.status.sleeping"), actions: [] };
    case "paused_spend_cap":
      /// No Upgrade or Raise limit while pricing is off by release flag.
      return {
        text: t("computer.status.pausedSpendCap"),
        actions: releaseFlagOn("pricingRelease")
          ? [
              { id: "raise_limit", label: t("computer.action.raiseLimit") },
              { id: "run_on_mac", label: t("computer.action.runOnMac") },
            ]
          : [{ id: "run_on_mac", label: t("computer.action.runOnMac") }],
      };
    case "paused_pool_spent":
      return {
        text: t("computer.status.pausedPoolSpent"),
        actions: releaseFlagOn("pricingRelease")
          ? [
              { id: "upgrade", label: t("computer.action.upgrade") },
              { id: "run_on_mac", label: t("computer.action.runOnMac") },
            ]
          : [{ id: "run_on_mac", label: t("computer.action.runOnMac") }],
      };
    case "staying_local_slots_full":
      return {
        text: t("computer.status.slotsFull"),
        actions: releaseFlagOn("pricingRelease")
          ? [
              { id: "pause_one", label: t("computer.action.pauseOne") },
              { id: "upgrade", label: t("computer.action.upgrade") },
            ]
          : [{ id: "pause_one", label: t("computer.action.pauseOne") }],
      };
  }
}

/// The compact chip's one-word form: the text up to its first separator, so it never outgrows a pill.
export function statusChipText(line: StatusLineText): string {
  const sep = line.text.indexOf(" · ");
  return sep === -1 ? line.text : line.text.slice(0, sep);
}

export type SizeRow = {
  auto: boolean;
  pinned: boolean;
  /// The size sentence; absent until the chat has a cloud computer (a pin alone still reads).
  note?: string;
};

/// The Size row: "now 2 vCPU · 4 GB, grows as it works" once there is a cloud computer, the pin when pinned.
export function sizeRow(status: ComputerStatus, t: Translate): SizeRow {
  if (status.size.mode === "pinned") {
    const { vcpu, memory_gib: memory } = status.size;
    return { auto: false, pinned: true, note: t("computer.size.pinned", { vcpu, memory }) };
  }
  const note = status.shape
    ? t("computer.size.now", { vcpu: status.shape.vcpu, memory: status.shape.memory_gib })
    : undefined;
  return note ? { auto: true, pinned: false, note } : { auto: true, pinned: false };
}

export type SleepRow = {
  mode: "auto" | "keep_awake";
  /// Which keep-awake length is running, when it is one of the offered two.
  note: string;
};

/// The Sleep row's note; `formatTime` renders a clock time (the app's locale in the page).
export function sleepRow(status: ComputerStatus, t: Translate, formatTime: (ms: number) => string): SleepRow {
  if (status.sleep.mode === "auto") return { mode: "auto", note: t("computer.sleep.autoNote") };
  const until = status.sleep.until_ms;
  return {
    mode: "keep_awake",
    note:
      until === undefined
        ? t("computer.sleep.keepForever")
        : t("computer.sleep.keepUntil", { time: formatTime(until) }),
  };
}

/// The Why row: one sentence in the person's terms, or none before AUTO has done anything.
export function whyRow(status: ComputerStatus, t: Translate, formatTime: (ms: number) => string): string | undefined {
  const why = status.why;
  if (!why) return undefined;
  const time = formatTime(why.at_ms);
  switch (why.reason) {
    case "grew_for_memory":
      return why.command
        ? t("computer.why.grew_for_command", { time, command: why.command })
        : t("computer.why.grew_for_memory", { time });
    case "person_moved":
      return t("computer.why.person_moved", { time, place: t(PLACE_KEY[status.home]) });
    case "mac_memory_pressure":
    case "mac_busy":
    case "lid_closed":
    case "slots_full":
    case "spend_cap":
      return t(SIMPLE_WHY_KEY[why.reason], { time });
  }
}
