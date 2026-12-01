// l10n-allow-file: gallery fixtures (machine names, plan names and move reasons), not shipped UI.
//
// The composer's machine chip (MachineChip.tsx), centered in the composer's bottom row: on a device,
// setting up a move to Cloud, on Cloud with its card, Move to a device, paused, a failed move with
// Retry, and moving back (Capturing, Restoring); then three placements of the chip (center ships).
// Leo, 2026-12-01: "that area is where we can have our machine sort of drop down thing", "maybe we
// can put it in the middle? of our composer area".
//
// References: another product's chip under its composer ("<device> · Worktree" with a status dot;
// "Cloud · Setting up" with Cancel move to cloud; the Cloud card with size, vCPU, RAM and disk, Awake,
// CPU and memory, Move to a device; "Capturing" then "Restoring" on the way back), whose machine
// could not be resized after the fact (Resize waits: "keep it more simple ... without bothering about
// the resizing").
import { useLayoutEffect } from "react";
import { componentEntry } from "../../../gallery/format";
import type { Play } from "../../../gallery/play";
import { setCloudMachinesForTest, setCloudMachinesForTestAccount } from "../cloudMachines";
import type { HeaderMoveTarget } from "../header/headerState";
import type { OffloadKind } from "../environments";
import type { MoveView, PlaceState } from "../place/placeModel";
import { MachineChipView, type MachineChipActions } from "./MachineChip";
import type { MachineChipWhere } from "./machineChipModel";
import type { MachineResources } from "../machineResources";

const actions: MachineChipActions = {
  move: () => undefined,
  moveTo: () => undefined,
  cancel: () => undefined,
  retry: () => undefined,
};

const MOVE: MoveView = {
  session: "s",
  direction: "toCloud",
  trigger: "person",
  from: "Studio",
  to: "Cloud",
  state: "moving",
  step: "machine",
  stepIndex: 1,
  stepCount: 8,
  startedMs: 0,
  elapsedMs: 2100,
  budgetMs: 10_000,
  overBudget: false,
  canCancel: true,
  finishing: false,
  runsAt: "local",
  carries: [],
  interruptsTurn: false,
  canRetry: false,
};

const STATUS = {
  session_id: "s",
  home: "cloud",
  phase: "running",
  shape: { vcpu: 4, memory_gib: 8 },
  size: { mode: "auto" },
  sleep: { mode: "auto" },
} as const;

const LOCAL: PlaceState = { mode: "local", at: "local" };
const CLOUD: PlaceState = { mode: "cloud", at: "cloud", cloudName: "atlas-box", status: STATUS };

const TARGETS: readonly HeaderMoveTarget[] = [
  { id: "vm-2", label: "gpu-box", kind: "cloud" },
  { id: "vm-3", label: "build-box", kind: "cloud", reason: "Paused for your spending limit" },
];

/// Where the chip sits in the composer: centered in the bottom row (ships), after the model picker,
/// or on its own line under the field.
type Placement = "center" | "after-model" | "below-field";

type StageProps = {
  machine: MachineChipWhere;
  place?: PlaceState;
  offloads?: readonly OffloadKind[];
  targets?: readonly HeaderMoveTarget[];
  /// The account's record of the Cloud machine, so the menu opens on its card.
  card?: boolean;
  /// The machine's last reading, for the card's meters.
  resources?: MachineResources;
  placement?: Placement;
};

const READING: MachineResources = { ramFreeGB: 5.1, load1: 1.2, coresBusy: 1, cores: 4, busy: false, lowMemory: false };

const fake = { padding: "2px 8px", borderRadius: 8, opacity: 0.7, whiteSpace: "nowrap" } as const;

function Stage({ machine, place, offloads, targets, card, resources, placement = "center" }: StageProps) {
  useLayoutEffect(() => {
    setCloudMachinesForTestAccount(true);
    setCloudMachinesForTest(
      card
        ? [{ id: "vm-1", name: "atlas-box", stage: "running", size: { cpu: 4, memoryMb: 16384, diskMb: 65536 } }]
        : [],
    );
  }, [card]);
  const chip = (
    <MachineChipView
      machine={machine}
      localName="Studio"
      {...(place ? { place } : {})}
      {...(resources ? { resources } : {})}
      {...(offloads ? { offloads } : {})}
      {...(targets ? { targets } : {})}
      actions={actions}
    />
  );
  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        justifyContent: "flex-end",
        height: "100%",
        boxSizing: "border-box",
        padding: "0 12px 12px",
      }}
    >
      <div className="acpmux-composer" style={{ display: "flex", flexDirection: "column", gap: 6, padding: 8 }}>
        <div style={{ ...fake, padding: "6px 8px" }}>Ask anything</div>
        {placement === "below-field" && <div style={{ display: "flex" }}>{chip}</div>}
        <div style={{ position: "relative", display: "flex", alignItems: "center", gap: 6 }}>
          <span style={fake}>+</span>
          <span style={fake}>Opus 4.5</span>
          {placement === "after-model" && chip}
          {placement === "center" && (
            <span className="acpmux-machine-chip-slot" data-place="center">
              {chip}
            </span>
          )}
          <span style={{ ...fake, marginLeft: "auto" }}>Send</span>
        </div>
      </div>
    </div>
  );
}

const open: Play = async (ctx) => {
  await ctx.click({ selector: 'button[data-menu="Machine"]' });
};

const openDevices: Play = async (ctx) => {
  await open(ctx);
  await ctx.hover({ role: "menuitem", name: /Move to a device/ });
};

const STUDIO: MachineChipWhere = { kind: "local", name: "Studio" };
const ATLAS: MachineChipWhere = { kind: "cloud", name: "atlas-box" };
const ON_CLOUD = {
  machine: ATLAS,
  place: CLOUD,
  offloads: ["bringBack"],
  targets: TARGETS,
  card: true,
  resources: READING,
} as const;

export default componentEntry<StageProps>({
  id: "agent-pane.machine-chip",
  title: "Machine chip in the composer",
  area: "Agent pane",
  covers: ["agent-session/acpmux/machine/MachineChip.tsx#MachineChipView"],
  pane: true,
  load: async () => Stage,
  widths: { narrow: 360, normal: 640, wide: 900 },
  height: 460,
  variants: {
    "on-device": {
      note: "Shipped: a chat on this Mac, centered in the bottom row: the device's name and a green dot.",
      props: { machine: STUDIO, place: LOCAL, offloads: ["move"] },
    },
    "on-device-open": {
      note: "Its menu: the machine, Move to Cloud.",
      props: { machine: STUDIO, place: LOCAL, offloads: ["move"] },
      play: open,
    },
    "setting-up": {
      note: "Move to Cloud picked: the chat still runs here while its machine is set up; the dot pulses. The menu offers Cancel.",
      props: { machine: STUDIO, place: { ...LOCAL, move: MOVE } },
      play: open,
    },
    "on-cloud": {
      note: "On Cloud: the machine's name and a green dot.",
      props: ON_CLOUD,
    },
    "on-cloud-card": {
      note: "Its menu opens on the machine card (size, Awake, load and memory), then Move to a device.",
      props: ON_CLOUD,
      play: open,
    },
    "move-to-device": {
      note: "Move to a device: Studio (this Mac), then the other Cloud machines by name; one that would refuse is greyed with why.",
      props: ON_CLOUD,
      play: openDevices,
    },
    paused: {
      note: "Paused while idle: a grey dot and Paused; the card offers Wake machine.",
      props: { ...ON_CLOUD, place: { ...CLOUD, status: { ...STATUS, phase: "sleeping" } } },
      play: open,
    },
    failed: {
      note: "The last move failed: red dot and Move failed; one muted line says why, then Retry. Move to Cloud stays out while Retry is offered.",
      props: {
        machine: STUDIO,
        place: {
          ...LOCAL,
          move: { ...MOVE, state: "failed", canCancel: false, canRetry: true, reason: "The network dropped" },
        },
        offloads: ["move"],
      },
      play: open,
    },
    "failed-on-cloud": {
      note: "A move back failed on Cloud: Move to a device stays, then the reason on one truncated line (full text on hover), then Retry.",
      props: {
        ...ON_CLOUD,
        place: {
          ...CLOUD,
          move: {
            ...MOVE,
            direction: "toLocal",
            to: "Studio",
            state: "failed",
            canCancel: false,
            canRetry: true,
            runsAt: "cloud",
            reason: "Restore failed at download: the snapshot archive could not be fetched from the machine",
          },
        },
      },
      play: open,
    },
    capturing: {
      note: "Moving back to Studio: Capturing on the machine, then Restoring here.",
      props: {
        machine: ATLAS,
        place: {
          ...CLOUD,
          move: { ...MOVE, direction: "toLocal", to: "Studio", step: "freeze", stepIndex: 3, runsAt: "cloud" },
        },
      },
    },
    "placement-center": {
      note: "Placement, shipped: centered in the bottom row between the left controls and Send.",
      props: { ...ON_CLOUD, placement: "center" },
    },
    "placement-after-model": {
      note: "Placement: in the left controls, after the model picker. Moves when the model name changes width.",
      props: { ...ON_CLOUD, placement: "after-model" },
    },
    "placement-below-field": {
      note: "Placement: its own line under the field, over the bottom row. Costs a line of height.",
      props: { ...ON_CLOUD, placement: "below-field" },
    },
  },
});
