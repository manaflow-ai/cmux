// What the composer's machine chip says (MachineChip.tsx): where the chat runs, the state of a move
// in flight, and which machine controls the app offers now. Pure: it reads what the app already sends
// (`pane.tabState`'s `place`, `moves` and `moveTargets`; the chat's own machine from chatMachine.ts)
// and never decides anything. Moves and pauses are Rust's
// (cmux-cloud-start-core `moves`, `computer_status`); this only picks the words and which rows draw.
//
// Leo, 2026-12-01: "that area is where we can have our machine sort of drop down thing".
import type { HeaderMoveTarget } from "../header/headerState";
import type { StringKey, Translate } from "../i18n";
import { MOVE_STEPS, type MoveView, type PlaceState } from "../place/placeModel";
import { isRawMachineId } from "../machineCardText";
import type { MachineResources } from "../machineResources";

/// The chip's state word and dot. `ready` draws no word: the name says it.
export type MachineChipState =
  | "ready"
  | "settingUp"
  | "copying"
  | "switching"
  | "capturing"
  | "restoring"
  | "partial"
  | "failed"
  /// The destination refused the move (Rust `ChipState::NotMoved`): the chat never left.
  | "notMoved"
  | "asleep"
  | "reconnecting"
  // From the account's record of the Cloud machine, when no move and no app status says more
  // (machineChipStateWith): on its way up, failed, or being deleted (grey, no word).
  | "waking"
  | "machineFailed"
  | "leaving";

/// The dot, as Rust's `machine_chip::MachineChipDot`: none at rest (the machine's icon says it is there), one
/// steady yellow dot for every busy state (no pulse), grey while asleep or leaving, red on a failure.
export type MachineChipDot = "none" | "busy" | "idle" | "error";

export type MachineChipWhere = {
  kind: "local" | "cloud" | "ssh";
  /// The machine's name; absent when nothing names it (the chip then says This Mac or Cloud).
  name?: string;
};

const SYNC_INDEX = MOVE_STEPS.indexOf("sync");
const FREEZE_INDEX = MOVE_STEPS.indexOf("freeze");
const COMMIT_INDEX = MOVE_STEPS.indexOf("commit");

/// A move's state word. To Cloud: Setting up (the machine), Copying (the folder), then Moving. Back to a
/// device: Capturing (freeze and carry on the machine), then Restoring. A move that stopped after its
/// files began copying is partly copied; before that, it failed.
function moveState(move: MoveView): MachineChipState {
  const index = move.stepIndex;
  if (move.state === "failed") return index >= SYNC_INDEX ? "partial" : "failed";
  if (move.direction === "toLocal") return index >= COMMIT_INDEX ? "restoring" : "capturing";
  if (index < SYNC_INDEX) return "settingUp";
  return index < FREEZE_INDEX ? "copying" : "switching";
}

/// The chip's state from the app's place and the chat's machine.
export function machineChipState(place: PlaceState | undefined): MachineChipState {
  const move = place?.move;
  if (move && (move.state === "moving" || move.state === "failed")) return move.chipState ?? moveState(move);
  switch (place?.status?.phase) {
    case "preparing":
      return "settingUp";
    case "moving":
      return place.status.move?.direction === "to_mac" ? "capturing" : "copying";
    case "move_failed":
      return "failed";
    case "reconnecting":
      return "reconnecting";
    case "sleeping":
    case "paused_spend_cap":
    case "paused_pool_spent":
      return "asleep";
    default:
      return "ready";
  }
}

/// `CloudMachineStage` names of a machine on its way up (machineCardModel.ts STARTING).
const WAKING = new Set(["requesting", "creating", "booting", "connecting", "resuming"]);

/// The chip's state once the account's record of the chat's Cloud machine (`stage`, cloudMachines.ts)
/// is read too. A move or the app's own status wins; with neither, a machine that is asleep, waking,
/// failed or being deleted says so on the chip, as its card does one click away, instead of a green
/// dot over a card that reads Asleep.
export function machineChipStateWith(state: MachineChipState, stage: string | undefined): MachineChipState {
  if (state !== "ready" || !stage) return state;
  if (stage === "paused" || stage === "pausing") return "asleep";
  if (WAKING.has(stage)) return "waking";
  if (stage === "failed") return "machineFailed";
  if (stage === "deleting") return "leaving";
  return state;
}

export function machineChipDot(state: MachineChipState): MachineChipDot {
  if (state === "ready") return "none";
  if (state === "asleep" || state === "leaving") return "idle";
  if (state === "failed" || state === "partial" || state === "notMoved" || state === "machineFailed") return "error";
  return "busy";
}

/// The chip's whole status, the one answer the composer's chip (MachineChip.tsx) and Session Info's machine row
/// (session-info/native/environment.ts) both draw: Rust's `machine_chip` (cmux-cloud-start-core), whose table
/// (`machine_chip_cases.json`) this model's test runs too. A move first, then the app's status, then the machine's
/// own stage (the account's record, cloudMachines.ts).
export type MachineChipStatus = { state: MachineChipState; dot: MachineChipDot; word?: StringKey };

export function machineChipStatus(place: PlaceState | undefined, stage: string | undefined): MachineChipStatus {
  const state = machineChipStateWith(machineChipState(place), stage);
  const word = STATE_WORDS[state];
  return { state, dot: machineChipDot(state), ...(word ? { word } : {}) };
}

/// What the machine card may show for `state`: an asleep, leaving or failed machine is never Awake and shows no
/// reading from before it stopped (those meters are stale); else the peer's link and last reading as they are.
export function machineCardReadings<R>(
  state: MachineChipState,
  connected: boolean | undefined,
  resources: R | undefined,
): { connected?: boolean; resources?: R } {
  if (state === "asleep" || state === "leaving" || state === "machineFailed") return { connected: false };
  const link = connected !== undefined ? connected : resources ? true : undefined;
  return { ...(link !== undefined ? { connected: link } : {}), ...(resources ? { resources } : {}) };
}

/// The state's word; none for `ready` (the name says it) and `leaving` (a grey dot, no claim).
export const STATE_WORDS: Readonly<Partial<Record<MachineChipState, StringKey>>> = {
  settingUp: "machineChip.state.settingUp",
  copying: "machineChip.state.copying",
  switching: "machineChip.state.switching",
  capturing: "machineChip.state.capturing",
  restoring: "machineChip.state.restoring",
  partial: "machineChip.state.partial",
  failed: "machineChip.state.failed",
  notMoved: "machineChip.state.notMoved",
  asleep: "machineCard.asleep",
  reconnecting: "machineChip.state.reconnecting",
  waking: "machineCard.waking",
  machineFailed: "machineCard.failed",
};

/// The machine's name as the chip may show it: none for a missing name or a raw id, so the chip says
/// Cloud or This Mac (and the card its size) rather than "chat-9e1847ba4db343bc". The name is fixed at
/// its source too; this is the chip's own floor.
export function shownMachineName(name: string | undefined): string | undefined {
  const text = name?.trim();
  return text && !isRawMachineId(text) ? text : undefined;
}

/// The machine a move is going to, as its Cancel row names it: the move's own `to` when it is a name, else
/// Cloud going up and this Mac coming back. Never the machine the chat is leaving: "Cancel move to <this Mac>"
/// on a chat moving off this Mac reads as the opposite move.
export function moveDestinationName(move: Pick<MoveView, "to" | "direction">, thisMac: string, cloud: string): string {
  return shownMachineName(move.to) ?? (move.direction === "toLocal" ? thisMac : cloud);
}

/// Which rows the menu draws under the machine's head, from the move and what the app offers.
export type MachineMenuRows = {
  /// Cancel, while a move runs and can still be cancelled.
  cancel: boolean;
  /// Move to Cloud, on a device.
  toCloud: boolean;
  /// Move to a device, with its submenu, on Cloud.
  devices: boolean;
  /// On Cloud with no device the chat can move to: one line says so instead of an empty menu.
  nowhere: boolean;
  /// The last move failed: its reason line.
  failed: boolean;
  /// Retry, under the reason line.
  retry: boolean;
};

export function machineMenuRows({
  onCloud,
  move,
  status,
  canMoveToCloud,
  canBringBack,
  devices,
}: {
  onCloud: boolean;
  move: (Pick<MoveView, "state" | "canCancel" | "canRetry"> & { finishing?: boolean }) | undefined;
  status?: PlaceState["status"];
  canMoveToCloud: boolean;
  canBringBack: boolean;
  devices: number;
}): MachineMenuRows {
  const moving = move?.state === "moving" || status?.phase === "moving";
  const failed = move?.state === "failed" || (!moving && status?.phase === "move_failed");
  const cancel =
    move?.state === "moving"
      ? move.canCancel && !move.finishing
      : status?.phase === "moving" && status.move?.cancellable === true;
  const retry = move?.state === "failed" ? move.canRetry : !moving && status?.phase === "move_failed";
  const hasDevice = canBringBack || devices > 0;
  return {
    cancel,
    // Retry stands in for Move to Cloud after a failed move: never two rows that start the same move.
    toCloud: !moving && !retry && !onCloud && canMoveToCloud,
    devices: !moving && onCloud && hasDevice,
    nowhere: !moving && onCloud && !hasDevice,
    failed,
    retry,
  };
}

/// The other devices this chat can move to: non-local targets excluding the machine the chat already
/// runs on (matched case-insensitively by id or label, as the app matches peers to Cloud machines).
export function otherMoveTargets(
  targets: readonly HeaderMoveTarget[],
  where: MachineChipWhere,
  shownName?: string,
): HeaderMoveTarget[] {
  const current = new Set(
    [where.name, shownName]
      .filter((value): value is string => Boolean(value?.trim()))
      .map((value) => value.trim().toLowerCase()),
  );
  return targets.filter((target) => {
    if (target.kind === "local") return false;
    if (current.has(target.id.trim().toLowerCase())) return false;
    if (current.has(target.label.trim().toLowerCase())) return false;
    return true;
  });
}

/// Whether any row follows the head: the separator under it draws only then.
export function anyMachineMenuRow(rows: MachineMenuRows): boolean {
  return rows.cancel || rows.toCloud || rows.devices || rows.nowhere || rows.failed || rows.retry;
}

/// Where the chat runs now: a move in flight still runs where it was (`runsAt`) until it commits.
export function machineWhere(place: PlaceState | undefined, machine: MachineChipWhere): MachineChipWhere {
  if (!place) return machine;
  if (place.at === "cloud") return { kind: "cloud", ...(place.cloudName ? { name: place.cloudName } : {}) };
  return machine.kind === "cloud" ? { kind: "local" } : machine;
}

/// A peer's last reading as the machine card reads it (the composer chip's MachineChipMount and Session Info): with no
/// one-minute load the load meter is left out (`cores: 0`) instead of a made-up "0 of N cores busy".
export function machineCardResources(reading: MachineResources | undefined): MachineResources | undefined {
  if (!reading) return undefined;
  return reading.load1 !== undefined ? reading : { ...reading, cores: 0, coresBusy: 0 };
}

/// The menu's lines for a failed move: a headline that says what happened and, when there is more
/// to say, a detail line under it. Both wrap; neither is ever the raw refusal (`acpmux refused the
/// request: transfer.harness`). The cause is Rust's (`move.failure`); an older app sends none, and
/// its reason is shown as before.
export type FailedLines = {
  headline: { key: StringKey; params?: Record<string, string> };
  detail?: { key: StringKey; params?: Record<string, string> } | undefined;
};

export function failedLines(
  move: Pick<MoveView, "reason" | "failure" | "to" | "from" | "direction">,
  names: { thisMac: string; cloud: string },
): FailedLines {
  const machine = moveDestinationName(move, names.thisMac, names.cloud);
  const from = shownMachineName(move.from) ?? (move.direction === "toLocal" ? names.cloud : names.thisMac);
  const failure = move.failure;
  if (failure?.cause === "agentNotOnTarget")
    return {
      headline: { key: "machineChip.notMoved.agent", params: { machine } },
      detail: failure.agent
        ? { key: "machineChip.notMoved.agentDetail", params: { agent: failure.agent, machine, from } }
        : { key: "machineChip.notMoved.stays", params: { from } },
    };
  if (failure?.cause === "refused")
    return {
      headline: { key: "machineChip.notMoved.refused", params: { machine } },
      detail: failure.said
        ? { key: "machineChip.notMoved.said", params: { said: failure.said, from } }
        : { key: "machineChip.notMoved.stays", params: { from } },
    };
  return move.reason
    ? { headline: { key: "machineChip.lastFailed", params: { reason: move.reason } } }
    : { headline: { key: "machineChip.lastFailedPlain" } };
}

/// The failed move's words as one line, for a native menu whose disabled entry is its only note row.
export function failedText(
  move: Pick<MoveView, "reason" | "failure" | "to" | "from" | "direction">,
  t: Translate,
  thisMac: string,
): string {
  const lines = failedLines(move, { thisMac, cloud: t("place.cloud") });
  const headline = t(lines.headline.key, lines.headline.params);
  return lines.detail ? `${headline}. ${t(lines.detail.key, lines.detail.params)}` : headline;
}
