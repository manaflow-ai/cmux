// What the composer's machine chip says (MachineChip.tsx): where the chat runs, the state of a move
// in flight, and which machine controls the app offers now. Pure: it reads what the app already sends
// (`pane.tabState`'s `place`, `moves` and `moveTargets`; the chat's own machine from chatMachine.ts)
// and never decides anything. Moves, sizes, pauses and the resident agent are Rust's
// (cmux-cloud-start-core `moves`, `computer_status`); this only picks the words and which rows draw.
//
// Leo, 2026-12-01: "that area is where we can have our machine sort of drop down thing ... you
// should be able to like have manually resizing machines, but also have our option of auto resizing
// machines ... if you want the agent to be resident or not. And the like auto pause, auto resume can
// be potentially toggled".
import type { StringKey } from "../i18n";
import { MOVE_STEPS, type MoveView, type PlaceState } from "../place/placeModel";
import type { MachineSize, MachineToggle } from "./machineOffer";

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
  | "paused"
  | "reconnecting";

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
  if (move && (move.state === "moving" || move.state === "failed")) return moveState(move);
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

export function machineChipDot(state: MachineChipState): MachineChipDot {
  if (state === "ready") return "live";
  if (state === "paused") return "idle";
  if (state === "failed" || state === "partial") return "error";
  return "busy";
}

export const STATE_WORDS: Readonly<Record<Exclude<MachineChipState, "ready">, StringKey>> = {
  settingUp: "machineChip.state.settingUp",
  copying: "machineChip.state.copying",
  switching: "machineChip.state.switching",
  capturing: "machineChip.state.capturing",
  restoring: "machineChip.state.restoring",
  partial: "machineChip.state.partial",
  failed: "machineChip.state.failed",
  paused: "machineChip.state.paused",
  reconnecting: "machineChip.state.reconnecting",
};

export const SIZE_WORDS: Readonly<Record<MachineSize["id"], StringKey>> = {
  small: "machineChip.size.small",
  medium: "machineChip.size.medium",
  large: "machineChip.size.large",
  xlarge: "machineChip.size.xlarge",
};

/// Where the chat runs now: a move in flight still runs where it was (`runsAt`) until it commits.
export function machineWhere(place: PlaceState | undefined, machine: MachineChipWhere): MachineChipWhere {
  if (!place) return machine;
  if (place.at === "cloud") return { kind: "cloud", ...(place.cloudName ? { name: place.cloudName } : {}) };
  return machine.kind === "cloud" ? { kind: "local" } : machine;
}

/// The size toggle's and the pause toggle's state, from the chat's computer status (Rust
/// `computer_status::Size`, `Sleep`): Auto is on; a pinned size or a kept-awake machine is off.
export function machineToggleOn(place: PlaceState | undefined, toggle: MachineToggle): boolean {
  if (toggle === "resident") return place?.machine?.resident === true;
  const status = place?.status;
  if (!status) return true;
  return toggle === "autoSize" ? status.size.mode === "auto" : status.sleep.mode === "auto";
}
