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
import type { OffloadKind, OffloadReasons } from "../environments";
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

const REFUSAL =
  'Couldn\'t move the chat. acpmux refused the request: transfer.harness: agent "claude-sr2" is not configured here: this machine needs a harness profile named "claude-sr2" (a `harnesses` entry in its acpmux config) before the chat can move to it';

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

const LONG_MACHINE = "atlas-box-for-the-whole-platform-team-shared-staging-and-release-builds-2026";
const RAW_ID = "chat-9e1847ba4db343bc";
const MANY: readonly HeaderMoveTarget[] = Array.from({ length: 30 }, (_, index) => ({
  id: `vm-${index + 2}`,
  label: `box-${String(index + 1).padStart(2, "0")}`,
  kind: "cloud" as const,
}));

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
  /// That record's stage (`ready`, `paused`, `booting`, `failed`, `deleting`) and name.
  stage?: string;
  cardName?: string;
  /// Why the app would refuse each offered move now.
  offloadReasons?: OffloadReasons;
  /// This Mac's name.
  localName?: string;
  /// The machine's last reading, for the card's meters.
  resources?: MachineResources | undefined;
  placement?: Placement;
};

const READING: MachineResources = { ramFreeGB: 5.1, load1: 1.2, coresBusy: 1, cores: 4, busy: false, lowMemory: false };

const fake = { padding: "2px 8px", borderRadius: 8, opacity: 0.7, whiteSpace: "nowrap" } as const;

function Stage({
  machine,
  place,
  offloads,
  targets,
  card,
  stage = "ready",
  cardName = "atlas-box",
  offloadReasons,
  localName = "Studio",
  resources,
  placement = "center",
}: StageProps) {
  useLayoutEffect(() => {
    setCloudMachinesForTestAccount(true);
    setCloudMachinesForTest(
      card ? [{ id: "vm-1", name: cardName, stage, size: { cpu: 4, memoryMb: 16384, diskMb: 65536 } }] : [],
    );
  }, [card, cardName, stage]);
  const chip = (
    <MachineChipView
      machine={machine}
      localName={localName}
      {...(place ? { place } : {})}
      {...(offloadReasons ? { offloadReasons } : {})}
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
      <div
        className="acpmux-composer"
        style={{
          display: "flex",
          flexDirection: "column",
          gap: "var(--ds-space-1)",
          padding: "var(--ds-space-2)",
          container: "composer / inline-size",
        }}
      >
        <div style={{ ...fake, padding: "var(--ds-space-1) var(--ds-space-2)" }}>Ask anything</div>
        {placement === "below-field" && <div style={{ display: "flex" }}>{chip}</div>}
        <div style={{ position: "relative", display: "flex", alignItems: "center", gap: "var(--ds-space-1)" }}>
          {/* Before the chip in the row, as the pane's mode chip is (machineChip.css `order`). */}
          <span style={{ ...fake, order: -3 }}>+</span>
          <span style={{ ...fake, order: -3 }}>Opus 4.5</span>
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
  // The menu is the composer's quick menu (modelPicker.css: its row height, its width and its scroll).
  styles: () => Promise.all([import("../styles.css"), import("../modelPicker.css")]),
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
    // Leo's move to Cloud, 2026-12-03: "move to cloud and back, the ui that gemini did isn't in, and it is taking 40+
    // seconds with nothing happening". The Cloud machine refused the chat's agent profile.
    "not-moved-agent": {
      note: "The Cloud machine refused the chat's agent profile: Not moved and a red dot; the menu says why in plain words, wrapped, and where the chat still is. No Retry: it would be refused the same way; Move to Cloud stays for after the profile is fixed.",
      props: {
        machine: { kind: "local", name: "cosmic-gray" },
        localName: "cosmic-gray",
        place: {
          ...LOCAL,
          move: {
            ...MOVE,
            from: "cosmic-gray",
            to: "Cloud Machine 5",
            state: "failed",
            chipState: "notMoved",
            step: "carry",
            stepIndex: 4,
            canCancel: false,
            canRetry: false,
            reason: REFUSAL,
            failure: { cause: "agentNotOnTarget", code: "transfer.harness", agent: "claude-sr2" },
          },
        },
        offloads: ["move"],
      },
      play: open,
    },
    "not-moved-refused": {
      note: "The machine turned the move down for another reason: Not moved, its own words under it, then Retry (a second try can get past it).",
      props: {
        machine: STUDIO,
        place: {
          ...LOCAL,
          move: {
            ...MOVE,
            to: "atlas-box",
            state: "failed",
            chipState: "notMoved",
            step: "freeze",
            stepIndex: 3,
            canCancel: false,
            canRetry: true,
            reason: "Couldn't move the chat. acpmux refused the request: transfer.busy: the chat is in the middle of a turn",
            failure: { cause: "refused", code: "transfer.busy", said: "the chat is in the middle of a turn" },
          },
        },
        offloads: ["move"],
      },
      play: open,
    },
    "partly-copied-long-reason": {
      note: "A copy that stopped part way: Partly copied, and the whole long reason wrapped on as many lines as it needs, never cut mid-word; then Retry.",
      props: {
        machine: STUDIO,
        place: {
          ...LOCAL,
          move: {
            ...MOVE,
            to: "Cloud Machine 5",
            state: "failed",
            chipState: "partial",
            step: "sync",
            stepIndex: 2,
            canCancel: false,
            canRetry: true,
            reason:
              "Couldn't move the chat. The copy of ~/Projects/cmux to Cloud Machine 5 stopped at 61% when the connection dropped; the files already copied stay on the machine for the next try",
            failure: { cause: "other" },
          },
        },
        offloads: ["move"],
      },
      play: open,
    },
    "failed-on-cloud": {
      note: "A move back failed on Cloud: Move to a device stays, then the whole reason, wrapped, then Retry.",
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
    "long-names": {
      note: "Very long machine and device names: the chip cuts the name and keeps its dot, word and chevron; the menu cuts each name at its width, with the whole name on hover.",
      props: {
        ...ON_CLOUD,
        machine: { kind: "cloud", name: LONG_MACHINE },
        place: { ...CLOUD, cloudName: LONG_MACHINE },
        cardName: LONG_MACHINE,
        localName: "Studio of the second floor design team, east wing",
        targets: [
          { id: "vm-2", label: "gpu-box-for-the-nightly-render-farm-and-everything-else-we-run-on-it", kind: "cloud" },
          { id: "vm-3", label: "build-box", kind: "cloud" },
        ],
      },
      play: openDevices,
    },
    "raw-id-name": {
      note: "The app names the machine by an id (chat-9e1847ba4db343bc): the chip says Cloud and the card its size, never the id; a device named by an id reads Cloud too.",
      props: {
        ...ON_CLOUD,
        machine: { kind: "cloud", name: RAW_ID },
        place: { ...CLOUD, cloudName: RAW_ID },
        cardName: RAW_ID,
        targets: [{ id: "vm-2", label: "chat-0f3a9c1d77e24b6a", kind: "cloud" }, ...TARGETS],
      },
      play: openDevices,
    },
    "no-device": {
      note: "On Cloud with no way back and no other machine: one line says so, not a card over an empty menu.",
      props: { ...ON_CLOUD, offloads: [], targets: [] },
      play: open,
    },
    "one-device": {
      note: "One device: this Mac alone in the submenu.",
      props: { ...ON_CLOUD, targets: [] },
      play: openDevices,
    },
    "many-devices": {
      note: "Thirty machines: the submenu scrolls inside the window, this Mac first.",
      props: { ...ON_CLOUD, targets: MANY },
      play: openDevices,
    },
    "device-states": {
      note: "Devices that would refuse say why under their name (offline, paused, deleting) on every build; one that would take the chat says its state.",
      props: {
        ...ON_CLOUD,
        targets: [
          { id: "vm-2", label: "gpu-box", kind: "cloud", status: "Awake" },
          { id: "vm-3", label: "build-box", kind: "cloud", reason: "Offline: last seen 3 hours ago" },
          { id: "vm-4", label: "render-box", kind: "cloud", reason: "Paused for your spending limit" },
          { id: "vm-5", label: "old-box", kind: "cloud", reason: "This machine is being deleted" },
        ],
      },
      play: openDevices,
    },
    "no-folder": {
      note: "A chat with no folder on the machine to copy: Move to this Mac is greyed with that reason, not refused after the click.",
      props: {
        ...ON_CLOUD,
        targets: [],
        offloadReasons: { bringBack: "This chat has no folder on the machine to copy." },
      },
      play: openDevices,
    },
    "signed-out": {
      note: "Signed out: Move to Cloud is greyed and says to sign in.",
      props: {
        machine: STUDIO,
        place: LOCAL,
        offloads: ["move"],
        offloadReasons: { move: "Sign in to cmux to move this chat to Cloud" },
      },
      play: open,
    },
    "machine-asleep": {
      note: "The account says the machine is asleep and the app sends no status: the chip is grey and says Paused, as its card says Asleep and offers Wake machine.",
      props: {
        ...ON_CLOUD,
        place: { mode: "cloud", at: "cloud", cloudName: "atlas-box" },
        stage: "paused",
        resources: undefined,
      },
      play: open,
    },
    "machine-waking": {
      note: "The machine is on its way up: the dot pulses and the chip says Waking.",
      props: {
        ...ON_CLOUD,
        place: { mode: "cloud", at: "cloud", cloudName: "atlas-box" },
        stage: "booting",
        resources: undefined,
      },
      play: open,
    },
    "machine-failed": {
      note: "The machine failed: a red dot and Failed on the chip and its card.",
      props: {
        ...ON_CLOUD,
        place: { mode: "cloud", at: "cloud", cloudName: "atlas-box" },
        stage: "failed",
        resources: undefined,
      },
      play: open,
    },
    "machine-deleting": {
      note: "The machine is being deleted: a grey dot and no claim that it is up.",
      props: {
        ...ON_CLOUD,
        place: { mode: "cloud", at: "cloud", cloudName: "atlas-box" },
        stage: "deleting",
        resources: undefined,
      },
      play: open,
    },
    finishing: {
      note: "A move past the point it can be cancelled: the head and its state, and no separator over nothing.",
      props: {
        machine: STUDIO,
        place: { ...LOCAL, move: { ...MOVE, step: "attach", stepIndex: 6, canCancel: false, finishing: true } },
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
