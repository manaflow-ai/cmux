// l10n-allow-file: gallery fixtures (machine names, plan names and move reasons), not shipped UI.
//
// The composer's machine chip (MachineChip.tsx), in the composer foot where the status dot was: on a
// device, setting up a move to Cloud, on Cloud with its card, the resize sizes, toggles, a failed
// and a partly copied move, and moving back (Capturing, Restoring). Leo, 2026-12-01: "that area is
// where we can have our machine sort of drop down thing".
//
// References: another product's chip under its composer ("<device> · Worktree" with a status dot;
// "Cloud · Setting up" with Cancel move to cloud; the Cloud card with size, vCPU, RAM and disk, Awake,
// CPU and memory, Move to a device; "Capturing" then "Restoring" on the way back), whose machine
// could not be resized after the fact, which Resize here answers.
import { useLayoutEffect } from "react";
import { componentEntry } from "../../../gallery/format";
import type { Play } from "../../../gallery/play";
import { setCloudMachinesForTest, setCloudMachinesForTestAccount } from "../cloudMachines";
import type { HeaderMoveTarget } from "../header/headerState";
import type { OffloadKind } from "../environments";
import type { MoveView, PlaceState } from "../place/placeModel";
import { MachineChipView, type MachineChipActions } from "./MachineChip";
import type { MachineChipWhere } from "./machineChipModel";
import type { MachineOffer } from "./machineOffer";

const actions: MachineChipActions = {
  move: () => undefined,
  moveTo: () => undefined,
  cancel: () => undefined,
  retry: () => undefined,
  resize: () => undefined,
  toggle: () => undefined,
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

const OFFER: MachineOffer = {
  sizes: [
    { id: "small", vcpu: 2, memoryGib: 4, why: "shrink" },
    { id: "medium", vcpu: 4, memoryGib: 8, current: true },
    { id: "large", vcpu: 8, memoryGib: 16 },
    { id: "xlarge", vcpu: 16, memoryGib: 24, why: "plan", plan: "Max" },
  ],
  resizeLive: true,
  toggles: ["autoSize", "autoPause"],
};

const LOCAL: PlaceState = { mode: "local", at: "local" };
const CLOUD: PlaceState = { mode: "cloud", at: "cloud", cloudName: "atlas-box", status: STATUS, machine: OFFER };

const TARGETS: readonly HeaderMoveTarget[] = [
  { id: "vm-2", label: "gpu-box", kind: "cloud" },
  { id: "vm-3", label: "build-box", kind: "cloud", reason: "Paused for your spending limit" },
];

type StageProps = {
  machine: MachineChipWhere;
  place?: PlaceState;
  offloads?: readonly OffloadKind[];
  targets?: readonly HeaderMoveTarget[];
  /// The account's record of the Cloud machine, so the menu opens on its card.
  card?: boolean;
};

function Stage({ machine, place, offloads, targets, card }: StageProps) {
  useLayoutEffect(() => {
    setCloudMachinesForTestAccount(true);
    setCloudMachinesForTest(
      card
        ? [{ id: "vm-1", name: "atlas-box", stage: "running", size: { cpu: 4, memoryMb: 8192, diskMb: 32768 } }]
        : [],
    );
  }, [card]);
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
      <div className="acpmux-composer" style={{ display: "flex", alignItems: "center", gap: 6, padding: 8 }}>
        <MachineChipView
          machine={machine}
          localName="Studio"
          {...(place ? { place } : {})}
          {...(offloads ? { offloads } : {})}
          {...(targets ? { targets } : {})}
          actions={actions}
        />
      </div>
    </div>
  );
}

const open: Play = async (ctx) => {
  await ctx.click({ selector: 'button[data-menu="Machine"]' });
};

const openResize: Play = async (ctx) => {
  await open(ctx);
  await ctx.hover({ role: "menuitem", name: /Resize/ });
};

const STUDIO: MachineChipWhere = { kind: "local", name: "Studio" };
const ATLAS: MachineChipWhere = { kind: "cloud", name: "atlas-box" };

export default componentEntry<StageProps>({
  id: "agent-pane.machine-chip",
  title: "Machine chip in the composer foot",
  area: "Agent pane",
  covers: ["agent-session/acpmux/machine/MachineChip.tsx#MachineChipView"],
  pane: true,
  load: async () => Stage,
  widths: { narrow: 360, normal: 640, wide: 900 },
  height: 420,
  variants: {
    "on-device": {
      note: "A chat on this Mac: the device's name and a green dot, nothing else said.",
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
    copying: {
      note: "The machine is up and the folder copies.",
      props: { machine: STUDIO, place: { ...LOCAL, move: { ...MOVE, step: "sync", stepIndex: 2 } } },
    },
    "on-cloud": {
      note: "On Cloud: the machine's name and a green dot.",
      props: { machine: ATLAS, place: CLOUD, offloads: ["bringBack"], targets: TARGETS, card: true },
    },
    "on-cloud-card": {
      note: "Its menu opens on the machine card (size, Awake, last readings), then Move to Studio, Move to a device, Resize and the toggles.",
      props: { machine: ATLAS, place: CLOUD, offloads: ["bringBack"], targets: TARGETS, card: true },
      play: open,
    },
    resize: {
      note: "Resize: the sizes the plan offers, the current one checked; smaller is greyed (Cloud only grows a machine), a size the plan stops below says which plan has it. Cloud resizes it while it runs.",
      props: { machine: ATLAS, place: CLOUD, offloads: ["bringBack"], card: true },
      play: openResize,
    },
    paused: {
      note: "Paused while idle: a grey dot and Paused; the card offers Wake machine.",
      props: {
        machine: ATLAS,
        place: { ...CLOUD, status: { ...STATUS, phase: "sleeping" } },
        offloads: ["bringBack"],
        card: true,
      },
    },
    failed: {
      note: "A move that failed before any file was copied: red dot, Move failed; Retry with its reason.",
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
    partial: {
      note: "A move that stopped after its files began copying: Partly copied, Retry. The chat still runs here.",
      props: {
        machine: STUDIO,
        place: {
          ...LOCAL,
          move: { ...MOVE, state: "failed", step: "carry", stepIndex: 4, canCancel: false, canRetry: true },
        },
      },
    },
    capturing: {
      note: "Moving back to Studio: Capturing on the machine.",
      props: {
        machine: ATLAS,
        place: {
          ...CLOUD,
          move: { ...MOVE, direction: "toLocal", to: "Studio", step: "freeze", stepIndex: 3, runsAt: "cloud" },
        },
      },
    },
    restoring: {
      note: "Then Restoring on Studio.",
      props: {
        machine: ATLAS,
        place: {
          ...CLOUD,
          move: { ...MOVE, direction: "toLocal", to: "Studio", step: "attach", stepIndex: 6, runsAt: "cloud" },
        },
      },
    },
  },
});
