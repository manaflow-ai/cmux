// l10n-allow-file: gallery fixtures (machine names and the stand-in chips' words), not shipped UI.
//
// Where a started chat runs, in its composer's bottom row: the row as it shipped on 2026-12-03 and the
// designs weighed against it. Leo, 2026-12-04, on two screenshots of that row ("Bypass permissions",
// "<this Mac> ▾", an empty ring, the model, "Local ▾", and a menu with Move to Cloud over the Cloud choice):
// "oh shit lmao what is this", "ay go test thsi shit out more and go ask neon + go think yourselves what
// would be better ui/ux here", "why's our laptop icon so dinky man... what happened...".
//
// `a-*` ships wherever the composer draws the machine chip (behind `labs.autoCloud` since #74266): one chip names the machine and opens one menu with its moves and the chat's place
// (Local, AutoCloud, Cloud); AutoCloud adds a word; no separate place chip; no Move to Cloud over the Cloud
// choice; the ring draws from the first reading; the laptop at its 20 x 16 view box's ink.
import { useLayoutEffect, type ReactNode } from "react";
import { componentEntry } from "../../../gallery/format";
import type { Play } from "../../../gallery/play";
import { setCloudMachinesForTest, setCloudMachinesForTestAccount } from "../cloudMachines";
import { ContextRing } from "../ComposerPickers";
import { PlaceControl } from "../place/PlaceControl";
import type { PlaceMode, PlaceState } from "../place/placeModel";
import { MachineChipView, type MachineChipActions, type MachineChoices } from "./MachineChip";
import type { MachineChipWhere } from "./machineChipModel";
import "./composerWhere.gallery.css";

const actions: MachineChipActions = {
  move: () => undefined,
  moveTo: () => undefined,
  cancel: () => undefined,
  retry: () => undefined,
};

const THIS_MAC = "Studio";
const HERE: MachineChipWhere = { kind: "local", name: THIS_MAC };
const ATLAS: MachineChipWhere = { kind: "cloud", name: "atlas-box" };
const MODES: readonly PlaceMode[] = ["local", "auto", "cloud"];
const placeAt = (mode: PlaceMode, at: "local" | "cloud" = mode === "cloud" ? "cloud" : "local"): PlaceState => ({
  mode,
  at,
  modes: MODES,
  ...(at === "cloud" ? { cloudName: "atlas-box" } : {}),
});

const choicesFor = (pin: PlaceMode): MachineChoices => ({ modes: MODES, pin, setPin: () => undefined });

type Design = "before" | "a" | "b" | "c" | "neon-two-tier";

type StageProps = {
  design: Design;
  pin?: PlaceMode;
  /// The chat runs on another machine (a Cloud VM): C shows the machine only then.
  away?: boolean;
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

function Stage({ design, pin = "local", away = false, used }: StageProps) {
  useLayoutEffect(() => {
    setCloudMachinesForTestAccount(true);
    setCloudMachinesForTest(
      away ? [{ id: "vm-1", name: "atlas-box", stage: "ready", size: { cpu: 4, memoryMb: 16384, diskMb: 65536 } }] : [],
    );
  }, [away]);
  const machine = away || pin === "cloud" ? ATLAS : HERE;
  const place = placeAt(pin);
  const mode = <span style={fake}>⛨ Bypass permissions ▾</span>;
  const model = <span style={fake}>✳ Opus 5.5 Medium</span>;
  const send = <span style={{ ...fake, marginLeft: "auto" }}>↑</span>;
  const chip = (withChoices: boolean) => (
    <MachineChipView
      machine={machine}
      localName={THIS_MAC}
      place={place}
      offloads={machine.kind === "cloud" ? ["bringBack"] : ["move"]}
      actions={actions}
      {...(withChoices ? { choices: choicesFor(pin) } : {})}
    />
  );
  const center = (node: ReactNode) => (
    <span className="acpmux-machine-chip-slot" data-place="center">
      {node}
    </span>
  );
  let row: ReactNode;
  let under: ReactNode = null;
  if (design === "before") {
    row = (
      <Row>
        {mode}
        {center(chip(false))}
        <Ring used={used} />
        {model}
        <PlaceControl place={place} look="menu" onMode={() => undefined} />
        {send}
      </Row>
    );
  } else if (design === "a") {
    row = (
      <Row>
        {mode}
        {center(chip(true))}
        <Ring used={used} />
        {model}
        {send}
      </Row>
    );
  } else if (design === "b") {
    // The machine, then the place as three segments beside it.
    row = (
      <Row>
        {mode}
        {center(
          <span className="composer-where-gallery__pair">
            {chip(false)}
            <PlaceControl place={place} look="segmented" onMode={() => undefined} />
          </span>,
        )}
        <Ring used={used} />
        {model}
        {send}
      </Row>
    );
  } else if (design === "c") {
    // The place only; the machine's name only when the chat is not on this Mac.
    row = (
      <Row>
        {mode}
        {center(away ? chip(true) : <PlaceControl place={place} look="menu" onMode={() => undefined} />)}
        <Ring used={used} />
        {model}
        {send}
      </Row>
    );
  } else {
    // Neon's C: per-turn controls in the box; where it runs and the context on a quiet line under it.
    row = (
      <Row>
        {mode}
        {model}
        {send}
      </Row>
    );
    under = (
      <div className="composer-where-gallery__under">
        {chip(true)}
        <span style={{ marginLeft: "auto", display: "inline-flex", alignItems: "center", gap: 4 }}>
          <Ring used={used} />
          {used !== undefined && <span style={fake}>{Math.round(used * 100)}%</span>}
        </span>
      </div>
    );
  }
  return (
    <div className={`composer-where-gallery composer-where-gallery--${design}`}>
      <div className="acpmux-composer composer-where-gallery__box">
        <div style={{ ...fake, padding: "var(--ds-space-1) var(--ds-space-2)" }}>Ask anything</div>
        {row}
      </div>
      {under}
    </div>
  );
}

const openMachine: Play = async (ctx) => {
  await ctx.click({ selector: 'button[data-menu="Machine"]' });
};
const openPlace: Play = async (ctx) => {
  await ctx.click({ selector: 'button[data-menu="Place"]' });
};

export default componentEntry<StageProps>({
  id: "agent-pane.composer-where",
  title: "Where a started chat runs, in its composer's bottom row",
  area: "Agent pane",
  covers: ["agent-session/acpmux/machine/MachineChip.tsx#MachineChipView"],
  pane: true,
  styles: () => Promise.all([import("../styles.css"), import("../modelPicker.css")]),
  load: async () => Stage,
  widths: { narrow: 420, normal: 720, wide: 960 },
  height: 460,
  variants: {
    before: {
      note: "As shipped 2026-12-03: two chips that both say where the chat runs (the machine, centered, and Local at the end), each with a laptop drawn at 11.5 x 6.5 px of ink, and an empty ring before the first usage report.",
      props: { design: "before" },
    },
    "before-machine-open": {
      note: "Before: the machine's menu offers Move to Cloud, while the Local chip's menu offers Cloud: two ways to the same move.",
      props: { design: "before" },
      play: openMachine,
    },
    "before-place-open": {
      note: "Before: the Local chip's own menu, Local, AutoCloud and Cloud.",
      props: { design: "before" },
      play: openPlace,
    },
    "a-local": {
      note: "Ships (A). One chip: this Mac's name, its laptop at the name's cap height. No place chip; the ring draws nothing until the first reading, holding its slot.",
      props: { design: "a" },
    },
    "a-open": {
      note: "Ships (A). Its menu: the machine, then Where this chat runs (Local, AutoCloud, Cloud). Picking Cloud is the move: no Move to Cloud row.",
      props: { design: "a" },
      play: openMachine,
    },
    "a-autocloud": {
      note: "Ships (A). AutoCloud on: the chip adds the word, the one place that changes what happens next.",
      props: { design: "a", pin: "auto", used: 0.34 },
    },
    "a-cloud": {
      note: "Ships (A). On Cloud: the Cloud machine's name and icon; Local in the menu brings it back.",
      props: { design: "a", pin: "cloud", used: 0.34 },
    },
    "a-cloud-open": {
      note: "Ships (A). On Cloud, open: the machine card, then the place choices; This Mac is not offered twice.",
      props: { design: "a", pin: "cloud", used: 0.34 },
      play: openMachine,
    },
    "b-segmented": {
      note: "B: the machine and the place as segments side by side. One click to any place, but about 300 px wide: it crowds the model at a split pane's width, and the machine still looks like a second picker.",
      props: { design: "b", used: 0.34 },
    },
    "c-place-only": {
      note: "C: the place only (Local ▾); the machine's name only when the chat is not on this Mac. Least text, but a chat on this Mac never names it, and the place menu has no machine moves.",
      props: { design: "c", used: 0.34 },
    },
    "c-away": {
      note: "C, a chat on a Cloud machine: the machine chip comes back, so the row changes shape with where the chat runs.",
      props: { design: "c", pin: "cloud", away: true, used: 0.34 },
    },
    "neon-two-tier": {
      note: "Neon's C: the box keeps per-turn controls (mode, model, send); where it runs and context with a % on a quiet line under it. Clearest grouping, one more line under every composer.",
      props: { design: "neon-two-tier", used: 0.34 },
    },
  },
});
