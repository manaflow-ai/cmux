// l10n-allow-file: gallery fixtures (machine names and the stand-in chips' words), not shipped UI.
//
// Where a started chat runs: the composer's bottom row and Session Info's machine row, side by side, as they shipped
// on 2026-12-03 and as they ship now. Leo, 2026-12-04, on two screenshots of the composer row ("Bypass permissions",
// "<this Mac> ▾", an empty ring, the model, "Local ▾", and a menu with Move to Cloud over the Cloud choice): "oh shit
// lmao what is this", "why's our laptop icon so dinky man... what happened...", then "uhhh we dont need any of the
// machine stuff in the composer. but the session info row can have that".
//
// `after-*`: the composer keeps the mode, the context ring (drawn from the first reading) and the model; the machine
// and its place are Session Info's machine row only, in one of three placements (`menu` ships). The laptop draws at
// its 20 x 16 view box's ink everywhere.
import { useLayoutEffect, useState, type ReactNode } from "react";
import { componentEntry } from "../../../gallery/format";
import type { Play } from "../../../gallery/play";
import { setCloudMachinesForTest, setCloudMachinesForTestAccount } from "../cloudMachines";
import { ContextRing } from "../ComposerPickers";
import type { HybridView } from "../hybrid/hybridModel";
import type { MachinePlaceLook } from "../hybrid/machinePlace";
import { PlaceControl } from "../place/PlaceControl";
import type { PlaceMode, PlaceState } from "../place/placeModel";
import { EnvironmentSection } from "../session-info/EnvironmentSection";
import { SessionInfoPanel } from "../session-info/SessionInfo";
import { MachineChipView, type MachineChipActions } from "./MachineChip";
import type { MachineChipWhere } from "./machineChipModel";
import "./composerWhere.gallery.css";

const actions: MachineChipActions = {
  move: () => undefined,
  moveTo: () => undefined,
  cancel: () => undefined,
  retry: () => undefined,
};

const THIS_MAC = "Studio";
const CLOUD_VM = "atlas-box";
const MODES: readonly PlaceMode[] = ["local", "auto", "cloud"];

type StageProps = {
  /// `before`: the composer's machine chip and place chip, as shipped. `after`: neither.
  design: "before" | "after";
  /// How Session Info's machine row offers the place (hybrid/machinePlace.ts).
  look?: MachinePlaceLook;
  pin?: PlaceMode;
  /// The context reading, as a share of the window; none before the first report.
  used?: number;
};

const fake = { padding: "2px 6px", whiteSpace: "nowrap", color: "var(--agent-muted)" } as const;

function Ring({ used }: { used: number | undefined }) {
  return (
    <ContextRing chat="gallery" {...(used !== undefined ? { used: Math.round(used * 200_000), size: 200_000 } : {})} />
  );
}

function Row({ children }: { children: ReactNode }) {
  return <div className="composer-where-gallery__row">{children}</div>;
}

function Info({ look, pin }: { look: MachinePlaceLook; pin: PlaceMode }) {
  const away = pin === "cloud";
  const [view, setView] = useState<HybridView>({ lit: false, pin, at: away ? "cloud" : "local", used: 1, total: 3 });
  return (
    <SessionInfoPanel width={300} placement="overlay">
      <EnvironmentSection
        summary={{
          sessionId: "composer-where-gallery",
          ...(away
            ? { hostKind: "cloud" as const, host: CLOUD_VM, cwd: "/root/atlas" }
            : { hostKind: "local" as const, cwd: "/Users/demo/Projects/atlas" }),
          branch: "feat/live-view",
        }}
        machineName={THIS_MAC}
        repository="demo/atlas"
        cloud={{ view, setPin: (next) => setView((now) => ({ ...now, pin: next })), modes: MODES }}
        remoteControl={{ on: false, set: () => undefined }}
        machinePlaceLook={look}
      />
    </SessionInfoPanel>
  );
}

function Stage({ design, look = "menu", pin = "local", used }: StageProps) {
  const away = pin === "cloud";
  useLayoutEffect(() => {
    setCloudMachinesForTestAccount(true);
    setCloudMachinesForTest(
      away ? [{ id: "vm-1", name: CLOUD_VM, stage: "ready", size: { cpu: 4, memoryMb: 16384, diskMb: 65536 } }] : [],
    );
  }, [away]);
  const machine: MachineChipWhere = away ? { kind: "cloud", name: CLOUD_VM } : { kind: "local", name: THIS_MAC };
  const place: PlaceState = { mode: pin, at: away ? "cloud" : "local", modes: MODES };
  const mode = <span style={fake}>⛨ Bypass permissions ▾</span>;
  const model = <span style={fake}>✳ Opus 5.5 Medium</span>;
  const send = <span style={{ ...fake, marginLeft: "auto" }}>↑</span>;
  const row =
    design === "before" ? (
      <Row>
        {mode}
        <span className="acpmux-machine-chip-slot" data-place="center">
          <MachineChipView
            machine={machine}
            localName={THIS_MAC}
            place={place}
            offloads={away ? ["bringBack"] : ["move"]}
            actions={actions}
          />
        </span>
        <Ring used={used} />
        {model}
        <PlaceControl place={place} look="menu" onMode={() => undefined} />
        {send}
      </Row>
    ) : (
      <Row>
        {mode}
        <Ring used={used} />
        {model}
        {send}
      </Row>
    );
  return (
    <div className={`composer-where-gallery composer-where-gallery--${design}`}>
      <div className="composer-where-gallery__chat">
        <div className="acpmux-composer composer-where-gallery__box">
          <div style={{ ...fake, padding: "var(--ds-space-1) var(--ds-space-2)" }}>Ask anything</div>
          {row}
        </div>
      </div>
      <div className="acpmux-shell composer-where-gallery__info">
        <Info look={look} pin={pin} />
      </div>
    </div>
  );
}

const openComposerMachine: Play = async (ctx) => {
  await ctx.click({ selector: '.composer-where-gallery__chat button[data-menu="Machine"]' });
};
const openComposerPlace: Play = async (ctx) => {
  await ctx.click({ selector: '.composer-where-gallery__chat button[data-menu="Place"]' });
};
const openInfoMachine: Play = async (ctx) => {
  await ctx.click({ selector: '.composer-where-gallery__info button[data-menu="Machine"]' });
};

export default componentEntry<StageProps>({
  id: "agent-pane.composer-where",
  title: "Where a started chat runs: the composer row and Session Info's machine row",
  area: "Agent pane",
  covers: ["agent-session/acpmux/machine/MachineChip.tsx#MachineChipView"],
  pane: true,
  styles: () => Promise.all([import("../styles.css"), import("../modelPicker.css")]),
  load: async () => Stage,
  widths: { normal: 900, wide: 1100 },
  height: 460,
  variants: {
    before: {
      note: "As shipped 2026-12-03: the composer says where the chat runs twice (the machine chip, and Local at the end), each laptop 11.5 x 6.5 px of ink, and an empty ring before the first usage report. Session Info's row says it a third time.",
      props: { design: "before" },
    },
    "before-machine-open": {
      note: "Before: the composer machine chip's menu offers Move to Cloud, while the Local chip's menu offers Cloud: two ways to one move.",
      props: { design: "before" },
      play: openComposerMachine,
    },
    "before-place-open": {
      note: "Before: the Local chip's own menu, Local, AutoCloud and Cloud.",
      props: { design: "before" },
      play: openComposerPlace,
    },
    "after-menu": {
      note: "Ships. The composer keeps mode, ring and model; the ring draws nothing until the first reading. Session Info's machine row names the machine, its place at the end, and opens one menu.",
      props: { design: "after" },
    },
    "after-menu-open": {
      note: "Ships. The row's menu: the machine, then Where this chat runs (Local and Cloud; AutoCloud too with `labs.autoCloud` on). Picking Cloud is the move, so no Move to Cloud row above it.",
      props: { design: "after" },
      play: openInfoMachine,
    },
    "after-menu-cloud-open": {
      note: "Ships. A chat on a Cloud machine: its name and icon, its card, then the places; Local brings it back, so This Mac is not offered again under Move to a device.",
      props: { design: "after", pin: "cloud", used: 0.34 },
      play: openInfoMachine,
    },
    "after-segmented": {
      note: "Alternative: the three places side by side at the row's end. One click to any place, but tight beside a long machine name in a 300 px panel, and the moves (devices, Cancel, Retry) need a second control.",
      props: { design: "after", look: "segmented", used: 0.34 },
    },
    "after-stacked": {
      note: "Alternative: the row as before, the three places as a full-width line under it. Roomy and always visible, costs a row in every chat's Session Info.",
      props: { design: "after", look: "stacked", used: 0.34 },
    },
  },
});
