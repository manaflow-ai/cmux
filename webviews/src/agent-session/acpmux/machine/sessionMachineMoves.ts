// The machine menu's moves for a chat outside the composer (Session Info's machine row, MachineRowMenu.tsx): the same
// app actions the composer's chip runs through the pane (`cloudMove`, `cloudBringBack`, `pane.moveToMachine`), bound
// to the chat, and the moves the app offers now from `pane.tabState` (`moves`, `moveReasons`), as App.tsx reads them.
import { sayActionRefusal } from "../actionRefusal";
import { callNative } from "../callNative";
import { CONNECT_ACTIONS, type OffloadKind } from "../environments";
import { translate } from "../i18n";
import type { HybridPin } from "../hybrid/hybridModel";
import { machinePlaceModes, machinePlaceOpen, MACHINE_PLACE_KEYS } from "../hybrid/machinePlace";
import type { PlaceState } from "../place/placeModel";
import type { Translate } from "../i18n";
import type { MachineChipActions, MachineChoices } from "./MachineChip";
import type { OffloadReasons } from "../environments";

/// The moves the chat's right-click menu offers now (`pane.tabState` `moves`): the composer's picker offers the same.
export function offloadsOf(moves: readonly string[]): OffloadKind[] {
  return (["move", "bringBack"] as const).filter((kind) => moves.includes(CONNECT_ACTIONS[kind]));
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
    move: (kind) =>
      void call("action.run", { id: CONNECT_ACTIONS[kind], session }).catch(
        fail(kind === "move" ? "composer.moveToCloud" : "composer.bringBackLocal"),
      ),
    moveTo: (machine) => void call("pane.moveToMachine", { machine, session }).catch(fail("composer.moveToMenu")),
  };
}

/// One entry of the machine menu as a flat list, for the native Session Info row's menu.
export type MachineMenuEntry = { id: string; label: string; disabled?: boolean; run(): void };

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
  }: {
    onCloud: boolean;
    place: PlaceState | undefined;
    offloads: readonly OffloadKind[];
    offloadReasons: OffloadReasons;
    actions: MachineChipActions;
    choices?: MachineChoices | undefined;
  },
  t: Translate,
): MachineMenuEntry[] {
  const move = place?.move;
  const moving = move?.state === "moving";
  const stopped = move?.state === "failed";
  const out: MachineMenuEntry[] = [];
  if (moving && move.canCancel)
    out.push({ id: "cancel", label: t("machineChip.cancelMove", { to: move.to }), run: actions.cancel });
  if (!moving && !(stopped && move.canRetry) && !onCloud && offloads.includes("move"))
    out.push({
      id: "move",
      label: t("composer.moveToCloud"),
      ...(offloadReasons.move ? { disabled: true } : {}),
      run: () => actions.move("move"),
    });
  if (!moving && onCloud && offloads.includes("bringBack"))
    out.push({
      id: "bringBack",
      label: t("composer.bringBackLocal"),
      ...(offloadReasons.bringBack ? { disabled: true } : {}),
      run: () => actions.move("bringBack"),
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
