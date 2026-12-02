// l10n-allow-file: gallery-only synthetic machine states drawn as the native rows read.
// Session Info's machine row and card in the App's native panel, from the same functions NativeSessionInfo.tsx runs:
// machineChipStatus (the composer chip's status, Rust's machine_chip table) and environment.ts. Leo, 2026-12-01: "does
// this session info have updated chip or does this need more prs". No green dot at rest, one steady yellow dot for
// every busy state, Asleep, and the chip card's meters.
import { componentEntry } from "../../../../gallery/format";
import { translate } from "../../i18n";
import { machineChipStatus } from "../../machine/machineChipModel";
import type { MachineCardModel } from "../../machineCardModel";
import { MOVES } from "../../place/fixtures";
import { placeOf } from "../../place/placeModel";
import { environmentSection } from "./environment";
import { NativeInfoActions, type NativeInfoRow } from "./model";

type State = "local" | "cloudAwake" | "asleep" | "waking" | "moving" | "failed";

const AWAKE: MachineCardModel = {
  name: "swift-otter",
  specs: { cpu: 4, memoryGB: 16, diskGB: 64 },
  status: "awake",
  usage: {
    kind: "readings",
    load: { load: 1.2, cores: 4, fraction: 0.3 },
    memory: { freeGB: 9.4, usedGB: 6.6, totalGB: 16, fraction: 0.41 },
    disk: { usedGB: 21.5, totalGB: 64, fraction: 0.34 },
  },
};

const FACTS: Record<State, { place: unknown; stage?: string; card?: MachineCardModel; cloud: boolean }> = {
  local: { place: { mode: "local", at: "local" }, cloud: false },
  cloudAwake: { place: { mode: "cloud", at: "cloud" }, stage: "ready", card: AWAKE, cloud: true },
  asleep: {
    place: { mode: "cloud", at: "cloud" },
    stage: "paused",
    card: { name: "swift-otter", specs: AWAKE.specs, status: "paused", usage: { kind: "asleep" } },
    cloud: true,
  },
  waking: {
    place: { mode: "cloud", at: "cloud" },
    stage: "booting",
    card: { name: "swift-otter", specs: AWAKE.specs, status: "starting", usage: { kind: "asleep" } },
    cloud: true,
  },
  moving: { place: { mode: "local", at: "local", move: MOVES.moving }, cloud: false },
  failed: { place: { mode: "local", at: "local", move: MOVES.failed }, cloud: false },
};

const DOT_INK = {
  busy: "var(--agent-warning, #d9a400)",
  idle: "var(--agent-muted, #888)",
  error: "var(--agent-danger, #d33)",
};

function rowsFor(state: State): NativeInfoRow[] {
  const facts = FACTS[state];
  const place = placeOf(facts.place);
  const status = machineChipStatus(place, facts.stage);
  return (
    environmentSection(
      {
        summary: facts.cloud
          ? { sessionId: "s", hostKind: "cloud", host: "swift-otter", cwd: "/root/atlas" }
          : { sessionId: "s", hostKind: "local", cwd: "/Users/demo/Projects/atlas" },
        machineName: "cosmic-gray",
        cloud: {
          view: {
            lit: false,
            pin: facts.cloud ? "cloud" : "local",
            at: facts.cloud ? "cloud" : "local",
            used: 0,
            total: 0,
          },
          setPin: () => undefined,
          modes: ["local", "cloud", "auto"],
          ...(place?.move ? { move: place.move } : {}),
        },
        machineChip: { dot: status.dot, ...(status.word ? { word: translate(status.word) } : {}) },
        ...(facts.card
          ? { machineCard: { model: facts.card, ...(facts.stage === "paused" ? { wake: () => undefined } : {}) } }
          : {}),
      },
      new NativeInfoActions(),
      translate,
    )?.rows ?? []
  ).filter((row) => row.id === "machine" || row.id.startsWith("machine-card") || row.id === "place-move");
}

/// The rows as the native panel lays them out: the title, then at the row's end the chip's dot and its word.
function MachineArea({ state }: { state: State }) {
  return (
    <ul
      data-testid="session-info-machine-area"
      style={{ listStyle: "none", margin: 0, padding: 8, font: "13px system-ui" }}
    >
      {rowsFor(state).map((row) => (
        <li
          key={row.id}
          data-row={row.id}
          data-dot={row.dot ?? "none"}
          style={{
            display: "flex",
            alignItems: "center",
            gap: 6,
            padding: "4px 0",
            paddingInlineStart: (row.indent ?? 0) * 14,
          }}
        >
          <span style={{ flex: 1, minWidth: 0 }}>
            {row.title}
            {row.subtitle && <div style={{ opacity: 0.6, fontSize: 11 }}>{row.subtitle}</div>}
            {row.meter !== undefined && (
              <div style={{ height: 3, background: "color-mix(in srgb, currentColor 14%, transparent)", marginTop: 3 }}>
                <div style={{ height: 3, width: `${row.meter * 100}%`, background: "currentColor", opacity: 0.6 }} />
              </div>
            )}
          </span>
          {row.dot && (
            <span
              aria-hidden="true"
              style={{ width: 6, height: 6, borderRadius: "50%", background: DOT_INK[row.dot], flex: "none" }}
            />
          )}
          {row.trailing && <span style={{ opacity: 0.7 }}>{row.trailing}</span>}
          {row.menu?.length ? <span style={{ opacity: 0.5 }}>⌄</span> : null}
        </li>
      ))}
    </ul>
  );
}

const NOTES: Record<State, string> = {
  local: "This Mac at rest: no dot, the kind word.",
  cloudAwake:
    "Cloud, awake: no green dot on the row or its card; the chip card's meters, memory and disk used of total.",
  asleep: "Asleep on the row and the card, a grey dot, no stale meters, Wake machine.",
  waking: "Waking: one steady yellow dot on the row and the card, never a spinner.",
  moving: "Moving: the chip's word (Copying) and one steady yellow dot on the row and its move line.",
  failed: "A failed move: red on the row and the move line, Retry.",
};

export default componentEntry({
  id: "agent-pane.session-info-machine-area",
  title: "Session Info machine row (chip status)",
  area: "Agent pane",
  pane: true,
  height: 320,
  widths: { normal: 360 },
  covers: [
    "agent-session/acpmux/session-info/native/environment.ts",
    "agent-session/acpmux/machine/machineChipModel.ts",
  ],
  load: async () => MachineArea,
  variants: Object.fromEntries(
    (Object.keys(FACTS) as State[]).map((state) => [
      state,
      {
        note: NOTES[state],
        props: { state },
        play: async (ctx: { waitFor(check: () => boolean): Promise<void>; document: Document }) => {
          await ctx.waitFor(() => !!ctx.document.querySelector('[data-row="machine"]'));
        },
      },
    ]),
  ),
});
