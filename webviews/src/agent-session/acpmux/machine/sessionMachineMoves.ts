// The machine menu's moves for a chat outside the composer (Session Info's machine row, MachineRowMenu.tsx): the same
// app actions the composer's chip runs through the pane (`cloudMove`, `cloudBringBack`, `pane.moveToMachine`), bound
// to the chat, and the moves the app offers now from `pane.tabState` (`moves`, `moveReasons`), as App.tsx reads them.
import { sayActionRefusal } from "../actionRefusal";
import { callNative } from "../callNative";
import { cloudV2Mover } from "../cloudV2Place";
import { CONNECT_ACTIONS, type OffloadKind } from "../environments";
import { translate } from "../i18n";
import type { HybridPin } from "../hybrid/hybridModel";
import { machinePlaceModes, machinePlaceOpen, MACHINE_PLACE_KEYS } from "../hybrid/machinePlace";
import type { PlaceState } from "../place/placeModel";
import type { Translate } from "../i18n";
import type { MachineChipActions, MachineChoices } from "./MachineChip";
import type { HeaderMoveTarget } from "../header/headerState";
import {
  failedText,
  moveDestinationName,
  otherMoveTargets,
  shownMachineName,
  type MachineChipWhere,
} from "./machineChipModel";
import type { OffloadReasons } from "../environments";
import { releaseFlagOn } from "../../../experiments/releaseFlags";

/// The moves the chat's right-click menu offers now (`pane.tabState` `moves`): the composer's picker offers the same.
/// With cmux Cloud off by release flag there is no Move to Cloud; Bring Back Local stays.
export function offloadsOf(moves: readonly string[]): OffloadKind[] {
  return (["move", "bringBack"] as const).filter(
    (kind) => moves.includes(CONNECT_ACTIONS[kind]) && (kind !== "move" || releaseFlagOn("cloudRelease")),
  );
}

type Call = (method: string, params: Record<string, unknown>) => Promise<unknown>;

/// Move to Cloud or back, and Move to a device, for chat `session`; a refusal is said in `say`.
export function sessionMachineMoves(
  session: string,
  say?: (text: string) => void,
  call: Call = callNative,
): Pick<MachineChipActions, "move" | "moveTo"> {
  const fail = (key: "composer.moveToCloud" | "composer.bringBackLocal" | "composer.moveToMenu") =>
    say
      ? sayActionRefusal(say, () => translate("composer.offloadNotRun", { action: translate(key) }))
      : () => undefined;
  return {
    move: (kind) => {
      const app = () =>
        void call("action.run", { id: CONNECT_ACTIONS[kind], session }).catch(
          fail(kind === "move" ? "composer.moveToCloud" : "composer.bringBackLocal"),
        );
      // Cloud v2 (cloudV2Place.ts): the bridge's move first; one that is not its own is the app's.
      const v2 = cloudV2Mover();
      if (!v2) return app();
      void v2.move(kind, session).then(
        (took) => {
          if (!took) app();
        },
        (error: unknown) => say?.(error instanceof Error ? error.message : String(error)),
      );
    },
    moveTo: (machine) => void call("pane.moveToMachine", { machine, session }).catch(fail("composer.moveToMenu")),
  };
}

/// One entry of the machine menu as a flat list, for the native Session Info row's menu.
export type MachineMenuEntry = {
  id: string;
  label: string;
  subtitle?: string;
  symbol?: string;
  disabled?: boolean;
  run(): void;
};

/// The machine menu (MachineChip.tsx) as the flat list a native row's menu shows, in the same order and on the same
/// conditions: Cancel while a move runs; Move to Cloud on this Mac; Move to Local on Cloud or a remote peer; connected
/// remote/Cloud machines by name; Retry after a failure; then the place choices, Cloud and AutoCloud greyed behind the
/// plan's gate.
export function machineMenuEntries(
  {
    onCloud,
    where,
    place,
    offloads,
    offloadReasons,
    targets = [],
    actions,
    choices,
    localName,
  }: {
    onCloud: boolean;
    where?: MachineChipWhere | undefined;
    place: PlaceState | undefined;
    offloads: readonly OffloadKind[];
    offloadReasons: OffloadReasons;
    targets?: readonly HeaderMoveTarget[] | undefined;
    actions: MachineChipActions;
    choices?: MachineChoices | undefined;
    /// This Mac's name, for the Cancel row of a move coming back and the Move to Local subtitle.
    localName?: string | undefined;
  },
  t: Translate,
): MachineMenuEntry[] {
  const move = place?.move;
  const moving = move?.state === "moving";
  const stopped = move?.state === "failed";
  const shownLocal = shownMachineName(localName);
  const effectiveWhere: MachineChipWhere = where ?? { kind: onCloud ? "cloud" : "local" };
  const out: MachineMenuEntry[] = [];
  if (moving && move.canCancel) {
    const to = moveDestinationName(move, shownLocal ?? t("place.thisMac"), t("place.cloud"));
    out.push({ id: "cancel", label: t("machineChip.cancelMove", { to }), run: actions.cancel });
  }
  // The place choices are the moves (`chatPlace.set`): with Cloud among them there is no second Move to Cloud row,
  // and with Local among them no second Move to Local row (the web chooser's rule, MachineChip.tsx).
  const choiceModes = choices ? machinePlaceModes(choices.modes) : [];
  let offeredCloud = false;
  let offeredLocal = false;
  if (
    !moving &&
    !(stopped && move.canRetry) &&
    !onCloud &&
    offloads.includes("move") &&
    !choiceModes.includes("cloud")
  ) {
    offeredCloud = true;
    out.push({
      id: "move",
      label: t("composer.moveToCloud"),
      symbol: "icloud.and.arrow.up",
      ...(offloadReasons.move ? { disabled: true, subtitle: offloadReasons.move } : {}),
      run: () => actions.move("move"),
    });
  }
  if (!moving && onCloud && offloads.includes("bringBack") && !choiceModes.includes("local")) {
    offeredLocal = true;
    out.push({
      id: "bringBack",
      label: t("composer.bringBackLocal"),
      symbol: "laptopcomputer",
      ...(offloadReasons.bringBack
        ? { disabled: true, subtitle: offloadReasons.bringBack }
        : shownLocal
          ? { subtitle: shownLocal }
          : {}),
      run: () => actions.move("bringBack"),
    });
  }
  if (!moving && !(stopped && move.canRetry)) {
    const localTarget = effectiveWhere.kind !== "local" ? targets.find((target) => target.kind === "local") : undefined;
    if (localTarget && !offeredLocal && !choiceModes.includes("local")) {
      offeredLocal = true;
      out.push({
        id: `target:${localTarget.id}`,
        label: t("composer.bringBackLocal"),
        symbol: "laptopcomputer",
        ...(localTarget.reason
          ? { disabled: true, subtitle: localTarget.reason }
          : shownLocal
            ? { subtitle: shownLocal }
            : {}),
        run: () => actions.moveTo(localTarget.id),
      });
    }
    const remoteTargets = otherMoveTargets(
      targets,
      effectiveWhere,
      effectiveWhere.kind === "local" ? shownLocal : undefined,
    );
    const cloudTargets = remoteTargets.filter((target) => target.kind === "cloud");
    for (const target of remoteTargets) {
      const name = shownMachineName(target.label) ?? t("place.cloud");
      const usePlainCloudLabel =
        target.kind === "cloud" && !offeredCloud && !choiceModes.includes("cloud") && cloudTargets.length === 1;
      const subtitle = target.reason
        ? target.reason
        : usePlainCloudLabel
          ? [name !== t("place.cloud") ? name : undefined, target.status].filter(Boolean).join(" · ") || undefined
          : target.status;
      out.push({
        id: `target:${target.id}`,
        label: usePlainCloudLabel ? t("composer.moveToCloud") : t("machineChip.moveTo", { name }),
        symbol: target.kind === "ssh" ? "server.rack" : "icloud.and.arrow.up",
        ...(subtitle ? { subtitle } : {}),
        ...(target.reason ? { disabled: true } : {}),
        run: () => actions.moveTo(target.id),
      });
    }
  }
  // The failed move's reason, as the web menu's muted line: a native menu has no note row, so a disabled entry
  // carries it, right above Retry, instead of a Retry with no word of what went wrong.
  if (stopped)
    out.push({
      id: "failed",
      label: failedText(move, t, shownLocal ?? t("place.thisMac")),
      disabled: true,
      run: () => undefined,
    });
  if (stopped && move.canRetry) out.push({ id: "retry", label: t("place.move.retry"), run: actions.retry });
  if (choices)
    for (const mode of machinePlaceModes(choices.modes))
      out.push({
        id: `place:${mode}`,
        label: t(MACHINE_PLACE_KEYS[mode as HybridPin]),
        ...(machinePlaceOpen(mode, choices.blocked) ? {} : { disabled: true }),
        run: () => choices.setPin(mode),
      });
  return out;
}
