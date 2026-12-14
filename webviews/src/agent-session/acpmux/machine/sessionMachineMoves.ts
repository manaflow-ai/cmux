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
import { failedText, moveDestinationName, otherMoveTargets, shownMachineName } from "./machineChipModel";
import type { MachineChipWhere } from "./machineChipModel";
import type { HeaderMoveTarget } from "../header/headerState";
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
export type MachineMenuEntry = { id: string; label: string; disabled?: boolean; checked?: boolean; run(): void };

/// The machine menu (MachineChip.tsx) as the flat list a native row's menu shows, in the same order and on the same
/// conditions: Cancel while a move runs; Move to Cloud on this Mac; Bring Back on Cloud; Retry after a failure; then the
/// place choices, Cloud and AutoCloud greyed behind the plan's gate. Devices by name stay in the web menu's submenu.
export function machineMenuEntries(
  {
    onCloud,
    place,
    offloads,
    offloadReasons,
    actions,
    choices,
    localName,
    devices,
  }: {
    onCloud: boolean;
    place: PlaceState | undefined;
    offloads: readonly OffloadKind[];
    offloadReasons: OffloadReasons;
    actions: MachineChipActions;
    choices?: MachineChoices | undefined;
    /// This Mac's name, for the Cancel row of a move coming back.
    localName?: string | undefined;
    /// The person's Macs the chat can move to (`pane.tabState` `moveTargets`); Cloud rows are not offered here.
    devices?: { targets: readonly HeaderMoveTarget[]; where: MachineChipWhere; name: string } | undefined;
  },
  t: Translate,
): MachineMenuEntry[] {
  const move = place?.move;
  const moving = move?.state === "moving";
  const stopped = move?.state === "failed";
  const out: MachineMenuEntry[] = [];
  if (moving && move.canCancel) {
    const to = moveDestinationName(move, shownMachineName(localName) ?? t("place.thisMac"), t("place.cloud"));
    out.push({ id: "cancel", label: t("machineChip.cancelMove", { to }), run: actions.cancel });
  }
  // The place choices are the moves (`chatPlace.set`): with Cloud among them there is no second Move to Cloud row,
  // and with Local among them no second Bring Back row (the web chooser's rule, MachineChip.tsx).
  const choiceModes = choices ? machinePlaceModes(choices.modes) : [];
  if (!moving && !(stopped && move.canRetry) && !onCloud && offloads.includes("move") && !choiceModes.includes("cloud"))
    out.push({
      id: "move",
      label: t("composer.moveToCloud"),
      ...(offloadReasons.move ? { disabled: true } : {}),
      run: () => actions.move("move"),
    });
  if (!moving && onCloud && offloads.includes("bringBack") && !choiceModes.includes("local"))
    out.push({
      id: "bringBack",
      label: t("composer.bringBackLocal"),
      ...(offloadReasons.bringBack ? { disabled: true } : {}),
      run: () => actions.move("bringBack"),
    });
  // The failed move's reason, as the web menu's muted line: a native menu has no note row, so a disabled entry
  // carries it, right above Retry, instead of a Retry with no word of what went wrong.
  if (stopped)
    out.push({
      id: "failed",
      label: failedText(move, t, shownMachineName(localName) ?? t("place.thisMac")),
      disabled: true,
      run: () => undefined,
    });
  if (stopped && move.canRetry) out.push({ id: "retry", label: t("place.move.retry"), run: actions.retry });
  if (devices) out.push(...deviceEntries(devices, actions, moving, localName, t));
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

/// The device rows: where the chat runs now, checked, then every other connected Mac (Rust lists only connected ones),
/// This Mac among them when the chat runs elsewhere. A pick is `pane.moveToMachine`; "move back" is the same list.
/// None when there is nowhere to go, or the chat runs on Cloud, so the row stays plain.
export function deviceEntries(
  { targets, where, name }: { targets: readonly HeaderMoveTarget[]; where: MachineChipWhere; name: string },
  actions: Pick<MachineChipActions, "moveTo">,
  moving: boolean,
  localName: string | undefined,
  t: Translate,
): MachineMenuEntry[] {
  // A Cloud chat moves nowhere from here: Cloud moves stay off (#76198).
  if (where.kind === "cloud") return [];
  const thisMac = shownMachineName(localName) ?? t("place.thisMac");
  const home = where.kind !== "local" ? targets.filter((target) => target.kind === "local") : [];
  const others = [...home, ...otherMoveTargets(targets, where, name).filter((target) => target.kind === "ssh")];
  if (!others.length) return [];
  const connected = t("composer.envConnected");
  return [
    { id: "device:here", label: name, checked: true, disabled: true, run: () => undefined },
    ...others.map((target) => ({
      id: `device:${target.id}`,
      label: `${target.kind === "local" ? thisMac : target.label} · ${target.status || connected}`,
      ...(moving || target.reason ? { disabled: true } : {}),
      run: () => actions.moveTo(target.id),
    })),
  ];
}
