// cmux Cloud classic VMs in the composer's machine list. The app lists the account's classic VMs beside its Cloud
// machines (`cloudMachine.list` rows with `classic: true`, cloudMachines.ts), and says whether the account can move
// them to cmux Cloud (`classicMove`). A classic VM runs no cmux Cloud chat, so its row is never a chat pick: it reads
// Classic and its state, and lists its own actions under it:
//   Move to cmux Cloud    `cloudMachine.migrate`: the app's sheet says what is copied, and the move takes every
//                         classic VM of the account at once (only while `classicMove` is `available`); while it runs,
//                         Moving to cmux Cloud…, greyed
//   Resume / Open terminal  `cloudMachine.resume` (paused) or `.open` (a terminal workspace on it), runCloudMachine
// A row's own pick runs the first of them. Once the move ends the app stops listing the classic VMs; with exactly one
// new cmux Cloud machine that Cloud v2 lists, the new chat starts there (`setCloudV2MachinePick`).
import {
  cloudMachineAction,
  cloudMachinesHost,
  moveClassicMachines,
  runCloudMachine,
  type ClassicMove,
  type ClassicMoveResult,
  type CloudMachine,
  type MachineRowAction,
} from "./cloudMachines";
import { cloudV2MachineById, type CloudV2MachinePick } from "./cloudV2Machines";
import type { StringKey, Translate } from "./i18n";

type Call = (method: string, params?: Record<string, unknown>) => Promise<unknown>;

/// What a classic row's action does.
export type ClassicActionKind = "move" | "resume" | "open";

/// `CloudMachineStage` names of a machine on its way up, as cloudMachines.ts reads them.
const STARTING = new Set(["requesting", "resuming", "creating", "booting", "connecting"]);

/// The row's state words after Classic: the move while it runs, else its stage.
const STAGE_WORDS: Record<string, StringKey> = {
  paused: "composer.envPaused",
  failed: "switch.failedShort",
};

/// "Classic", or "Classic · Paused", "Classic · Starting…", "Classic · Moving to cmux Cloud…".
export function classicStateLabel(machine: CloudMachine, move: ClassicMove, t: Translate): string {
  const badge = t("composer.envClassic");
  const key: StringKey | undefined =
    move.state === "moving"
      ? "composer.classicMoving"
      : STARTING.has(machine.stage)
        ? "composer.envStarting"
        : STAGE_WORDS[machine.stage];
  return key ? `${badge} · ${t(key)}` : badge;
}

/// The row's actions in order: Move to cmux Cloud (or Moving…, greyed) where the account can move, then Resume while
/// paused or Open terminal; a machine that failed only moves. The Move row says why a chat cannot start here.
export function classicRowActions(
  machine: CloudMachine,
  move: ClassicMove,
  t: Translate,
  run: (kind: ClassicActionKind, machine: CloudMachine) => void,
): MachineRowAction[] {
  const actions: MachineRowAction[] = [];
  const hint = t("composer.classicChatHint");
  if (move.state === "available")
    actions.push({ id: "move", text: t("composer.classicMove"), note: hint, run: () => run("move", machine) });
  if (move.state === "moving")
    actions.push({ id: "move", text: t("composer.classicMoving"), reason: hint, run: () => undefined });
  if (machine.stage !== "failed" && move.state !== "moving") {
    const kind = cloudMachineAction(machine);
    actions.push({
      id: kind,
      text: t(kind === "resume" ? "unavailable.resumeMachine" : "computer.openTerminal"),
      run: () => run(kind, machine),
    });
  }
  return actions;
}

/// What a pick of the classic row itself does: its first action that runs, none while the move runs.
export function classicPrimaryAction(machine: CloudMachine, move: ClassicMove): ClassicActionKind | undefined {
  if (move.state === "available") return "move";
  if (move.state === "moving" || machine.stage === "failed") return undefined;
  return cloudMachineAction(machine);
}

/// The new chat's machine after a move: the one new cmux Cloud machine, when Cloud v2 lists it; none for several (the
/// person picks) or for one not listed yet.
export function importedV2Pick(imported: readonly string[]): CloudV2MachinePick | undefined {
  if (imported.length !== 1) return undefined;
  const machine = cloudV2MachineById(imported[0]);
  return machine ? { id: machine.id, name: machine.name } : undefined;
}

/// Runs a classic row's action. A move that ends with one new cmux Cloud machine hands it to `moved` (the composer
/// picks it for the new chat); Resume and Open go the way any account machine's pick goes (runCloudMachine).
export async function runClassicAction(
  kind: ClassicActionKind,
  machine: CloudMachine,
  moved?: (pick: CloudV2MachinePick) => void,
  call: Call = cloudMachinesHost,
): Promise<ClassicMoveResult | undefined> {
  if (kind !== "move") {
    // runCloudMachine picks resume for a paused machine and open otherwise, as the row offered.
    await runCloudMachine(machine, call);
    return undefined;
  }
  const result = await moveClassicMachines(machine, call);
  if (result.state === "moved") {
    const pick = importedV2Pick(result.imported);
    if (pick) moved?.(pick);
  }
  return result;
}
