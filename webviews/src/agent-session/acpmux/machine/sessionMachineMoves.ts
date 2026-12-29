// The machine menu's moves for a chat outside the composer (Session Info's machine row, MachineRowMenu.tsx): the same
// app actions the composer's chip runs through the pane (`cloudMove`, `cloudBringBack`, `pane.moveToMachine`), bound
// to the chat, and the moves the app offers now from `pane.tabState` (`moves`, `moveReasons`, `moveTargets`), as
// App.tsx reads them.
import { actionRefusal, sayActionRefusal } from "../actionRefusal";
import { callNative } from "../callNative";
import type { CloudMachine } from "../cloudMachines";
import { cloudV2Mover } from "../cloudV2Place";
import { CONNECT_ACTIONS, type OffloadKind, type OffloadReasons } from "../environments";
import type { HeaderMoveTarget } from "../header/headerState";
import { gateAction } from "../hybrid/blockedAction";
import { machinePlaceGate, machinePlaceOpen } from "../hybrid/machinePlace";
import { translate, type Translate } from "../i18n";
import type { PlaceState } from "../place/placeModel";
import type { MachineChipActions, MachineChoices } from "./MachineChip";
import {
  failedText,
  machineMoveItems,
  moveDestinationName,
  shownMachineName,
  type MachineChipWhere,
  type MachineMoveItem,
} from "./machineChipModel";
import { releaseFlagOn } from "../../../experiments/releaseFlags";

/// The moves the chat's right-click menu offers now (`pane.tabState` `moves`): the composer's picker offers the same.
/// With cmux Cloud off by release flag there is no Move to Cloud; Move to Local stays.
export function offloadsOf(moves: readonly string[]): OffloadKind[] {
  return (["move", "bringBack"] as const).filter(
    (kind) => moves.includes(CONNECT_ACTIONS[kind]) && (kind !== "move" || releaseFlagOn("cloudRelease")),
  );
}

type Call = (method: string, params: Record<string, unknown>) => Promise<unknown>;

export type SessionMachineMoveHooks = {
  onStart?: ((direction: "toCloud" | "toLocal") => void) | undefined;
  onSettled?: (() => void) | undefined;
  onError?: ((message: string) => void) | undefined;
};

/// Move to Cloud or Move to Local, and Move to a named machine, for chat `session`; a refusal is said in `say`
/// and reported to `hooks.onError` so Session Info's dropdown can display loading and error states cleanly.
export function sessionMachineMoves(
  session: string,
  say?: (text: string) => void,
  call: Call = callNative,
  hooks?: SessionMachineMoveHooks,
): Pick<MachineChipActions, "move" | "moveTo"> {
  const moveReplyCompleted = (reply: unknown): boolean =>
    Boolean(reply && typeof reply === "object" && (reply as { completed?: unknown }).completed === true);
  const reportFailure = (
    key: "composer.moveToCloud" | "machineChip.moveToLocal" | "composer.moveToMenu",
    error: unknown,
  ) => {
    const fallback = translate("composer.offloadNotRun", { action: translate(key) });
    const safeRefusal = actionRefusal(error);
    const message = safeRefusal ?? fallback;
    if (!safeRefusal) console.warn("[sessionMachineMoves] move failed", error);
    hooks?.onError?.(message);
    if (say) sayActionRefusal(say, () => fallback)(error);
  };
  return {
    move: (kind) => {
      const direction: "toCloud" | "toLocal" = kind === "move" ? "toCloud" : "toLocal";
      const key = kind === "move" ? "composer.moveToCloud" : "machineChip.moveToLocal";
      hooks?.onStart?.(direction);
      const runApp = () =>
        call("action.run", { id: CONNECT_ACTIONS[kind], session }).then(
          (reply) => {
            if (moveReplyCompleted(reply)) hooks?.onSettled?.();
          },
          (error: unknown) => {
            reportFailure(key, error);
            hooks?.onSettled?.();
          },
        );
      // Cloud v2 (cloudV2Place.ts): the bridge's move first; one that is not its own is the app's.
      const v2 = cloudV2Mover();
      void (v2
        ? v2.move(kind, session).then(
            (took) => {
              if (took) hooks?.onSettled?.();
              else return runApp();
            },
            (error: unknown) => {
              reportFailure(key, error);
              hooks?.onSettled?.();
            },
          )
        : runApp());
    },
    moveTo: (machine) => {
      const direction: "toCloud" | "toLocal" = machine === "local" ? "toLocal" : "toCloud";
      const key = machine === "local" ? "machineChip.moveToLocal" : "composer.moveToMenu";
      hooks?.onStart?.(direction);
      void call("pane.moveToMachine", { machine, session }).then(
        (reply) => {
          // Only clear pending when the host awaited completion (`completed: true`). An immediate
          // acceptance reply (`{ ran: true }`) means host work (e.g. SSHChatMoveRun) is still in
          // flight, so controls stay pending until host state reports completion or failure.
          if (moveReplyCompleted(reply)) hooks?.onSettled?.();
        },
        (error: unknown) => {
          reportFailure(key, error);
          hooks?.onSettled?.();
        },
      );
    },
  };
}

/// Runs a resolved `MachineMoveItem` using the existing move actions/place setter without duplicating logic.
export function runMachineMoveItem(
  item: MachineMoveItem,
  actions: Pick<MachineChipActions, "move" | "moveTo">,
  choices?: Pick<MachineChoices, "setPin">,
): void {
  switch (item.runKind) {
    case "offload-move":
      actions.move("move");
      break;
    case "offload-bringBack":
      actions.move("bringBack");
      break;
    case "target":
      if (item.targetId) actions.moveTo(item.targetId);
      break;
    case "place-cloud":
      choices?.setPin("cloud");
      break;
    case "place-local":
      choices?.setPin("local");
      break;
  }
}

/// One entry of the machine menu as a flat list, for the native Session Info row's menu.
export type MachineMenuEntry = {
  id: string;
  label: string;
  subtitle?: string;
  symbol?: string;
  disabled?: boolean;
  separatorBefore?: boolean;
  sectionTitle?: string;
  run(): void;
};

/// The machine menu (MachineChip.tsx) as the flat list a native row's menu shows, in the same order and on the same
/// conditions: Cancel while a move runs; symmetric 1-click Move to Cloud / Move to Cloud (<name>) and Move to Local;
/// the last failed move's error and Retry; and a plan/sign-in gate action when Cloud is gated. Never exposes AutoCloud.
export function machineMenuEntries(
  {
    onCloud,
    where,
    shownName,
    place,
    offloads,
    offloadReasons,
    targets = [],
    cloudMachines,
    actions,
    choices,
    localName,
    moveError,
  }: {
    onCloud: boolean;
    where?: MachineChipWhere | undefined;
    shownName?: string | undefined;
    place: PlaceState | undefined;
    offloads: readonly OffloadKind[];
    offloadReasons: OffloadReasons;
    targets?: readonly HeaderMoveTarget[] | undefined;
    cloudMachines?: readonly Pick<CloudMachine, "id" | "name" | "stage" | "cloudRegistryId">[] | undefined;
    actions: MachineChipActions;
    choices?: MachineChoices | undefined;
    /// This computer's name, for the Cancel row of a move coming back.
    localName?: string | undefined;
    /// Last inline RPC error when the move failed before setting `place.move`.
    moveError?: string | undefined;
  },
  t: Translate,
): MachineMenuEntry[] {
  const resolvedWhere: MachineChipWhere = where ?? { kind: onCloud ? "cloud" : "local" };
  const move = place?.move;
  const moving = move?.state === "moving" || place?.status?.phase === "moving";
  const stopped = move?.state === "failed" || (!moving && place?.status?.phase === "move_failed");
  const canCancel =
    move?.state === "moving"
      ? move.canCancel && !move.finishing
      : place?.status?.phase === "moving" && place.status.move?.cancellable === true;
  const canRetry = move?.state === "failed" ? move.canRetry : !moving && place?.status?.phase === "move_failed";
  const localFallback = shownMachineName(localName) ?? t("place.local");
  const out: MachineMenuEntry[] = [];

  if (moving && canCancel) {
    const cancelMove = move ?? {
      to: "",
      direction: place?.status?.move?.direction === "to_mac" ? ("toLocal" as const) : ("toCloud" as const),
    };
    const to = moveDestinationName(cancelMove, localFallback, t("place.cloud"));
    out.push({ id: "cancel", label: t("machineChip.cancelMove", { to }), run: actions.cancel });
  }

  const moveItems = machineMoveItems(
    {
      where: resolvedWhere,
      shownName,
      moving,
      retrying: canRetry,
      offloads,
      offloadReasons,
      targets,
      cloudMachines,
      choices,
    },
    t,
  );
  const shownLocal = shownMachineName(localName);
  let emittedRemoteSection = false;
  for (const item of moveItems) {
    const symbol =
      item.targetKind === "local"
        ? "laptopcomputer"
        : item.targetKind === "ssh"
          ? "server.rack"
          : "icloud.and.arrow.up";
    const subtitle = item.subtitle ?? (item.direction === "toLocal" && !item.disabled ? shownLocal : undefined);
    const startsRemoteSection = item.group === "remote" && !emittedRemoteSection;
    if (startsRemoteSection) emittedRemoteSection = true;
    out.push({
      id: item.id,
      label: item.label,
      ...(subtitle ? { subtitle } : {}),
      symbol,
      ...(item.disabled ? { disabled: true } : {}),
      ...(startsRemoteSection && out.length > 0 ? { separatorBefore: true } : {}),
      ...(startsRemoteSection ? { sectionTitle: t("machineChip.remoteSection") } : {}),
      run: () => runMachineMoveItem(item, actions, choices),
    });
  }

  // The failed move's reason, as the web menu's muted line: a native menu has no note row, so a disabled entry
  // carries it, right above Retry, instead of a Retry with no word of what went wrong.
  // Insert a divider when breaking out of the Remote section so errors and Cloud gates never nest under "Remote".
  let emittedFailed = false;
  if (stopped && move) {
    emittedFailed = true;
    out.push({
      id: "failed",
      label: failedText(move, t, localFallback),
      disabled: true,
      ...(emittedRemoteSection && out.length > 0 ? { separatorBefore: true } : {}),
      run: () => undefined,
    });
  } else if (moveError?.trim()) {
    emittedFailed = true;
    out.push({
      id: "failed",
      label: moveError.trim(),
      disabled: true,
      ...(emittedRemoteSection && out.length > 0 ? { separatorBefore: true } : {}),
      run: () => undefined,
    });
  }
  if (stopped && canRetry) {
    out.push({
      id: "retry",
      label: t("place.move.retry"),
      ...(emittedRemoteSection && !emittedFailed && out.length > 0 ? { separatorBefore: true } : {}),
      run: actions.retry,
    });
  }

  const gate =
    resolvedWhere.kind === "local" && choices?.blocked && !machinePlaceOpen("cloud", choices.blocked)
      ? machinePlaceGate(choices.blocked)
      : undefined;
  if (gate) {
    out.push({
      id: `place-gate:${gate.why}`,
      label: t(gate.action),
      ...(out.length > 0 ? { separatorBefore: true } : {}),
      run: () => gateAction(gate.why, choices?.say),
    });
  }

  return out;
}
