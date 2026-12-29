// What the composer's machine chip says (MachineChip.tsx): where the chat runs, the state of a move
// in flight, and which machine controls the app offers now. Pure: it reads what the app already sends
// (`pane.tabState`'s `place`, `moves` and `moveTargets`; the chat's own machine from chatMachine.ts)
// and never decides anything. Moves and pauses are Rust's
// (cmux-cloud-start-core `moves`, `computer_status`); this only picks the words and which rows draw.
//
// Leo, 2026-12-01: "that area is where we can have our machine sort of drop down thing".
import type { CloudMachine } from "../cloudMachines";
import type { OffloadKind, OffloadReasons } from "../environments";
import type { HeaderMoveTarget } from "../header/headerState";
import type { HybridBlocked, HybridPin } from "../hybrid/hybridModel";
import { machinePlaceGate, machinePlaceOpen } from "../hybrid/machinePlace";
import type { StringKey, Translate } from "../i18n";
import { MOVE_STEPS, type MoveView, type PlaceState } from "../place/placeModel";
import { isRawMachineId } from "../machineCardText";
import { releaseFlagOn } from "../../../experiments/releaseFlags";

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
  | "paused"
  | "reconnecting"
  // From the account's record of the Cloud machine, when no move and no app status says more
  // (machineChipStateWith): on its way up, failed, or being deleted (grey, no word).
  | "waking"
  | "machineFailed"
  | "leaving";

/// The dot's tint: green, busy (pulses), grey, red.
export type MachineChipDot = "live" | "busy" | "idle" | "error";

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
      return "paused";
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
  if (stage === "paused" || stage === "pausing") return "paused";
  if (WAKING.has(stage)) return "waking";
  if (stage === "failed") return "machineFailed";
  if (stage === "deleting") return "leaving";
  return state;
}

export function machineChipDot(state: MachineChipState): MachineChipDot {
  if (state === "ready") return "live";
  if (state === "paused" || state === "leaving") return "idle";
  if (state === "failed" || state === "partial" || state === "notMoved" || state === "machineFailed") return "error";
  return "busy";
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
  paused: "machineCard.asleep",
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
    devices: !moving && hasDevice,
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

/// Whether Session Info's machine row has at least one menu item to show (a Cloud machine card, place
/// choices, an active/failed move, an applicable offload, or another target device). Matches
/// MachineChip.tsx so non-Cloud rows never render an empty dropdown for local-only or self-only targets.
export function hasMachineRowMenu({
  machine,
  shownName,
  place,
  hasChoices = false,
  offloads = [],
  targets = [],
}: {
  machine: MachineChipWhere;
  shownName?: string | undefined;
  place?: PlaceState | undefined;
  hasChoices?: boolean | undefined;
  offloads?: readonly OffloadKind[] | undefined;
  targets?: readonly HeaderMoveTarget[] | undefined;
}): boolean {
  const where = machineWhere(place, machine);
  if (where.kind === "cloud" || hasChoices) return true;
  const localTarget = where.kind !== "local" ? targets.find((target) => target.kind === "local") : undefined;
  const devices = otherMoveTargets(targets, where, shownName);
  return anyMachineMenuRow(
    machineMenuRows({
      onCloud: false,
      move: place?.move,
      status: place?.status,
      canMoveToCloud: offloads.includes("move"),
      canBringBack: offloads.includes("bringBack") || Boolean(localTarget),
      devices: devices.length,
    }),
  );
}

/// Where the chat runs now: a move in flight still runs where it was (`runsAt`) until it commits.
export function machineWhere(place: PlaceState | undefined, machine: MachineChipWhere): MachineChipWhere {
  if (!place) return machine;
  if (place.at === "cloud") return { kind: "cloud", ...(place.cloudName ? { name: place.cloudName } : {}) };
  return machine.kind === "cloud" ? { kind: "local" } : machine;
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

/// Which transport runs a 1-click move row in Session Info's machine dropdown.
export type MachineMoveActionKind = "offload-move" | "offload-bringBack" | "target" | "place-cloud" | "place-local";

/// Whether a move row belongs to the primary Local/Cloud actions or the separate Remote/SSH group.
export type MachineMoveGroup = "primary" | "remote";

/// One symmetric, OS-neutral move row (`Move to Cloud` / `Move to Cloud (<name>)`, `Move to Local`,
/// or `Move to <name>` for Remote/Mesh/SSH machines) for Session Info's top-right machine dropdown
/// (both web and native).
export type MachineMoveItem = {
  readonly id: string;
  readonly label: string;
  readonly direction: "toCloud" | "toLocal";
  readonly targetKind: "local" | "cloud" | "ssh";
  readonly group: MachineMoveGroup;
  readonly runKind: MachineMoveActionKind;
  readonly targetId?: string;
  readonly disabled?: boolean;
  readonly subtitle?: string;
};

/// Label for moving a chat to a named Cloud machine when multiple Cloud machines exist:
/// `Move to Cloud (<name>)` when a friendly Cloud machine name is known, else `Move to Cloud`.
/// Never exposes raw machine ids.
export function moveToCloudLabel(name: string | undefined, t: Translate): string {
  const friendly = shownMachineName(name);
  return friendly ? t("machineChip.moveToCloudNamed", { name: friendly }) : t("composer.moveToCloud");
}

/// Label for moving a chat to a Remote / Mesh / SSH machine (`Move to <name>`).
/// Never labels a non-Cloud remote host as "Move to Cloud (...)".
export function moveToRemoteLabel(name: string | undefined, t: Translate): string {
  const trimmed = name?.trim();
  return trimmed ? t("machineChip.moveTo", { name: trimmed }) : t("composer.moveToMenu");
}

/// The single active (non-failed, non-deleting) Cloud machine when exactly one exists in the account list.
export function defaultCloudTarget<T extends Pick<CloudMachine, "name" | "stage">>(
  cloudMachines: readonly T[] | undefined,
): T | undefined {
  if (!cloudMachines?.length) return undefined;
  const active = cloudMachines.filter((machine) => machine.stage !== "deleting" && machine.stage !== "failed");
  return active.length === 1 ? active[0] : undefined;
}

/// The single default active Cloud machine/Home name when exactly one non-failed, non-deleting
/// Cloud machine exists in the account list.
export function defaultCloudTargetName(
  cloudMachines: readonly Pick<CloudMachine, "name" | "stage">[] | undefined,
): string | undefined {
  const active = defaultCloudTarget(cloudMachines);
  return active ? shownMachineName(active.name) : undefined;
}

/// Pending move state tracked in Session Info after a click, before host state confirms completion/failure.
export type PendingMachineMove = {
  readonly session: string;
  readonly direction: "toCloud" | "toLocal";
  readonly startedMs: number;
  readonly fromKind: MachineChipWhere["kind"];
  readonly fromName: string | undefined;
  readonly sawHostMoving: boolean;
};

/// Advances or clears `pending` from host `place` and `machine` state so immediate-acceptance replies
/// (`{ ran: true }` without `completed: true`) keep controls pending until the host reports completion,
/// failure, or a machine change.
export function reconcilePendingMachineMove(
  pending: PendingMachineMove | undefined,
  session: string | undefined,
  machine: MachineChipWhere,
  place: PlaceState | undefined,
): PendingMachineMove | undefined {
  if (!pending || !session || pending.session !== session) return undefined;
  if (machine.kind !== pending.fromKind || (machine.name ?? undefined) !== pending.fromName) return undefined;
  const hostMoving = place?.move?.state === "moving" || place?.status?.phase === "moving";
  if (hostMoving) return pending.sawHostMoving ? pending : { ...pending, sawHostMoving: true };
  if (place?.move?.state === "failed" || place?.status?.phase === "move_failed") return undefined;
  if (place?.move?.state === "live") return undefined;
  if (pending.sawHostMoving) return undefined;
  return pending;
}

/// Synthesizes an in-flight `moving` `PlaceState` while a direct RPC (`pane.moveToMachine` / `action.run`)
/// is pending before the host pushes `place.move`, shared by web `MachineRowMenu` and native `NativeSessionInfo`.
export function syntheticMovingPlace(
  base: PlaceState | undefined,
  session: string,
  direction: "toCloud" | "toLocal",
  startedMs: number,
  machine: MachineChipWhere,
): PlaceState {
  const move: MoveView = {
    session,
    direction,
    trigger: "person",
    from: machine.name ?? "",
    to: "",
    state: "moving",
    step: "sync",
    stepIndex: 3,
    stepCount: 8,
    startedMs,
    elapsedMs: 0,
    budgetMs: 0,
    overBudget: false,
    canCancel: false,
    finishing: false,
    runsAt: direction === "toCloud" ? "local" : "cloud",
    carries: [],
    interruptsTurn: false,
    canRetry: false,
  };
  return {
    mode: base?.mode ?? (machine.kind === "cloud" ? "cloud" : "local"),
    at: base?.at ?? (machine.kind === "cloud" ? "cloud" : "local"),
    ...(base?.cloudName ? { cloudName: base.cloudName } : {}),
    ...(base?.modes ? { modes: base.modes } : {}),
    ...(base?.blocked ? { blocked: base.blocked } : {}),
    move,
  };
}

/// Computes the 1-click bidirectional move rows (`Move to Cloud` / `Move to Cloud (<name>)`,
/// `Move to Local`, and `Move to <name>` for Remote/Mesh/SSH machines) for Session Info's top-right
/// machine dropdown. Symmetric, OS-neutral, and never mislabels Remote/Mesh/SSH hosts as Cloud or
/// leaks legacy "AutoCloud" or "Move to This Mac" labels.
export function machineMoveItems(
  {
    where,
    shownName,
    moving,
    retrying,
    offloads,
    offloadReasons,
    targets,
    cloudMachines,
    choices,
    cloudEnabled = releaseFlagOn("cloudRelease"),
  }: {
    where: MachineChipWhere;
    shownName?: string | undefined;
    moving: boolean;
    retrying: boolean;
    offloads: readonly OffloadKind[];
    offloadReasons: OffloadReasons;
    targets: readonly HeaderMoveTarget[];
    cloudMachines?: readonly Pick<CloudMachine, "id" | "name" | "stage" | "cloudRegistryId">[] | undefined;
    choices?: { modes: readonly HybridPin[]; pin: HybridPin; blocked?: HybridBlocked | undefined } | undefined;
    cloudEnabled?: boolean;
  },
  t: Translate,
): MachineMoveItem[] {
  const items: MachineMoveItem[] = [];
  if (retrying && !moving) return items;

  const onRemote = where.kind === "cloud" || where.kind === "ssh";
  const otherTargets = otherMoveTargets(targets, where, shownName);
  const cloudTargets = cloudEnabled ? otherTargets.filter((target) => target.kind === "cloud") : [];
  const sshTargets = otherTargets.filter((target) => target.kind === "ssh");

  const pushRemoteTargets = () => {
    for (const target of sshTargets) {
      const disabled = moving || target.reason !== undefined;
      const subtitle = target.reason?.trim() ? target.reason : !disabled ? target.status : undefined;
      items.push({
        id: `move-remote:${target.id}`,
        label: moveToRemoteLabel(target.label, t),
        direction: "toCloud",
        targetKind: "ssh",
        group: "remote",
        runKind: "target",
        targetId: target.id,
        ...(disabled ? { disabled: true } : {}),
        ...(subtitle ? { subtitle } : {}),
      });
    }
  };

  if (!onRemote) {
    const defaultCloud = defaultCloudTarget(cloudMachines);
    const cloudName = defaultCloud ? shownMachineName(defaultCloud.name) : undefined;
    const defaultCloudIds = new Set(
      [defaultCloud?.id, defaultCloud?.cloudRegistryId]
        .filter((value): value is string => Boolean(value?.trim()))
        .map((value) => value.trim()),
    );
    const canDefaultCloud = cloudEnabled && (offloads.includes("move") || Boolean(choices?.modes.includes("cloud")));
    // Only suppress the default Cloud move when an explicit Cloud target matches its stable
    // destination ID (never match by display name, so an SSH machine sharing a name with a Cloud
    // machine never hides the real Cloud move).
    const coveredByTarget =
      defaultCloudIds.size > 0
        ? cloudTargets.some((target) => defaultCloudIds.has(target.id.trim()))
        : cloudTargets.length > 0;
    const includeDefaultCloud = canDefaultCloud && !coveredByTarget;
    const multipleCloudTargets = cloudTargets.length + (includeDefaultCloud ? 1 : 0) > 1;

    for (const target of cloudTargets) {
      const disabled = moving || target.reason !== undefined;
      const subtitle = target.reason?.trim() ? target.reason : !disabled ? target.status : undefined;
      items.push({
        id: `move-cloud:${target.id}`,
        label: multipleCloudTargets ? moveToCloudLabel(target.label, t) : t("composer.moveToCloud"),
        direction: "toCloud",
        targetKind: "cloud",
        group: "primary",
        runKind: "target",
        targetId: target.id,
        ...(disabled ? { disabled: true } : {}),
        ...(subtitle ? { subtitle } : {}),
      });
    }

    if (includeDefaultCloud) {
      const gate =
        choices?.blocked && !machinePlaceOpen("cloud", choices.blocked) ? machinePlaceGate(choices.blocked) : undefined;
      const refusal = offloadReasons.move;
      const disabled = moving || refusal !== undefined || gate !== undefined;
      const subtitle = refusal?.trim() ? refusal : gate ? t(gate.note) : undefined;
      items.push({
        id: "move-cloud",
        label: multipleCloudTargets ? moveToCloudLabel(cloudName, t) : t("composer.moveToCloud"),
        direction: "toCloud",
        targetKind: "cloud",
        group: "primary",
        runKind: offloads.includes("move") ? "offload-move" : "place-cloud",
        ...(disabled ? { disabled: true } : {}),
        ...(subtitle ? { subtitle } : {}),
      });
    }

    pushRemoteTargets();
    return items;
  }

  // On a remote or Cloud machine: direct 1-click top-level Move to Local.
  const localTarget = targets.find((target) => target.kind === "local");
  const canBringBack = offloads.includes("bringBack");
  const canPlaceLocal = Boolean(choices?.modes.includes("local"));
  if (localTarget) {
    const disabled = moving || localTarget.reason !== undefined;
    const subtitle = localTarget.reason?.trim() ? localTarget.reason : undefined;
    items.push({
      id: "move-local",
      label: t("machineChip.moveToLocal"),
      direction: "toLocal",
      targetKind: "local",
      group: "primary",
      runKind: "target",
      targetId: localTarget.id,
      ...(disabled ? { disabled: true } : {}),
      ...(subtitle ? { subtitle } : {}),
    });
  } else if (canBringBack) {
    const disabled = moving || offloadReasons.bringBack !== undefined;
    const subtitle = offloadReasons.bringBack?.trim() ? offloadReasons.bringBack : undefined;
    items.push({
      id: "move-local",
      label: t("machineChip.moveToLocal"),
      direction: "toLocal",
      targetKind: "local",
      group: "primary",
      runKind: "offload-bringBack",
      ...(disabled ? { disabled: true } : {}),
      ...(subtitle ? { subtitle } : {}),
    });
  } else if (canPlaceLocal) {
    const disabled = moving || offloadReasons.bringBack !== undefined;
    const subtitle = offloadReasons.bringBack?.trim() ? offloadReasons.bringBack : undefined;
    items.push({
      id: "move-local",
      label: t("machineChip.moveToLocal"),
      direction: "toLocal",
      targetKind: "local",
      group: "primary",
      runKind: "place-local",
      ...(disabled ? { disabled: true } : {}),
      ...(subtitle ? { subtitle } : {}),
    });
  }

  const multipleCloudTargets = where.kind === "cloud" ? cloudTargets.length > 0 : cloudTargets.length > 1;
  for (const target of cloudTargets) {
    const disabled = moving || target.reason !== undefined;
    const subtitle = target.reason?.trim() ? target.reason : !disabled ? target.status : undefined;
    items.push({
      id: `move-cloud:${target.id}`,
      label: multipleCloudTargets ? moveToCloudLabel(target.label, t) : t("composer.moveToCloud"),
      direction: "toCloud",
      targetKind: "cloud",
      group: "primary",
      runKind: "target",
      targetId: target.id,
      ...(disabled ? { disabled: true } : {}),
      ...(subtitle ? { subtitle } : {}),
    });
  }

  pushRemoteTargets();
  return items;
}
