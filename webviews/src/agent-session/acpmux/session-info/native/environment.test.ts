// Session Info's native machine area (environment.ts), as the web's: the plan's gate, the chat's move from the
// composer chip's own state, and a Cloud chat's machine card. Leo, 2026-12-01: "i feel like the session info could
// still use something like that"; "cuz this area could also have the move to cloud/local we just have to make sure
// we have the state".
import { expect, test } from "bun:test";
import { translate } from "../../i18n";
import { MOVES } from "../../place/fixtures";
import type { SessionInfoCloudControl } from "../../hybrid/SessionInfoCloud";
import { environmentSection, type EnvironmentInput } from "./environment";
import { NativeInfoActions } from "./model";
import { machineChipStatus } from "../../machine/machineChipModel";
import { placeOf, type PlaceState } from "../../place/placeModel";
import type { MachineCardModel } from "../../machineCardModel";

const cloud = (extra: Partial<SessionInfoCloudControl> = {}): SessionInfoCloudControl => ({
  view: { lit: false, pin: "local", at: "local", used: 0, total: 0 },
  setPin: () => undefined,
  modes: ["local", "cloud", "auto"],
  ...extra,
});

const CLOUD_SUMMARY = { sessionId: "s", hostKind: "cloud", host: "swift-otter", cwd: "/root/atlas" } as const;

function rows(input: Partial<EnvironmentInput>) {
  return (
    environmentSection(
      {
        summary: { sessionId: "s", hostKind: "local", cwd: "/Users/demo/Projects/atlas" },
        machineName: "Studio Mac",
        ...input,
      },
      new NativeInfoActions(),
      translate,
    )?.rows ?? []
  );
}

test("no plan: Cloud and AutoCloud are greyed in the machine row's menu, Local stays, and the gate row offers Subscribe", () => {
  const all = rows({ cloud: cloud({ blocked: { why: "no-plan" } }) });
  const machine = all.find((row) => row.id === "machine");
  expect(machine?.menu?.map((item) => item.disabled === true)).toEqual([false, true, true]);
  const gate = all.find((row) => row.id === "place-gate");
  expect(gate?.title).toBe(translate("hybrid.gate.no-plan"));
  expect(gate?.buttons?.[0]?.label).toBe(translate("cloudStart.plans.subscribe"));
});

test("a failed move: the failure, where the chat still runs, and Retry; a running one: its step and Cancel", () => {
  const failed = rows({ cloud: cloud({ move: MOVES.failed }) }).find((row) => row.id === "place-move");
  expect(failed?.title).toBe(translate("place.move.failed"));
  expect(failed?.tone).toBe("failed");
  expect(failed?.buttons?.map((button) => button.label)).toEqual([translate("place.move.retry")]);
  const moving = rows({ cloud: cloud({ move: MOVES.moving }) }).find((row) => row.id === "place-move");
  // The chip's steady yellow dot, never a spinner (no pulse while it moves).
  expect(moving?.dot).toBe("busy");
  expect(moving?.working).toBeUndefined();
  expect(failed?.dot).toBe("error");
  expect(moving?.buttons?.map((button) => button.label)).toEqual([translate("place.move.cancel")]);
});

test("a Cloud chat's card: the size and state, its meters, and Wake machine when it sleeps", () => {
  const awake = rows({
    summary: CLOUD_SUMMARY,
    machineCard: {
      model: {
        name: "swift-otter",
        specs: { cpu: 4, memoryGB: 16, diskGB: 64 },
        status: "awake",
        usage: {
          kind: "readings",
          load: { load: 1, cores: 4, fraction: 0.25 },
          memory: { freeGB: 8, totalGB: 16, fraction: 0.5 },
        },
      },
    },
  });
  expect(awake.find((row) => row.id === "machine-card")?.trailing).toBe(translate("machineCard.awake"));
  expect(awake.find((row) => row.id === "machine-card-load")?.meter).toBe(0.25);
  expect(awake.find((row) => row.id === "machine-card-memory")?.meter).toBe(0.5);
  const asleep = rows({
    summary: CLOUD_SUMMARY,
    machineCard: { model: { name: "swift-otter", status: "paused", usage: { kind: "asleep" } }, wake: () => undefined },
  });
  expect(asleep.find((row) => row.id === "machine-card-wake")?.title).toBe(translate("machineCard.wake"));
  expect(asleep.some((row) => row.id === "machine-card-load")).toBe(false);
});

test("the machine row's choices alone keep Remote Control's row", () => {
  const all = rows({ cloud: cloud(), remoteControl: { on: false, set: () => undefined } });
  expect(all.some((row) => row.id === "remoteControl")).toBe(true);
});

// Leo, 2026-12-01, on Session Info's machine row: "does this session info have updated chip or does this need more
// prs". The row and its card draw the composer chip's own status (machineChipStatus, Rust's machine_chip table): no
// green dot at rest, one steady yellow dot for every busy state, Asleep, and the chip card's meters (disk, used of total).
const AWAKE: MachineCardModel = {
  name: "swift-otter",
  specs: { cpu: 4, memoryGB: 16, diskGB: 64 },
  status: "awake",
  usage: {
    kind: "readings",
    load: { load: 1, cores: 4, fraction: 0.25 },
    memory: { freeGB: 8, usedGB: 8, totalGB: 16, fraction: 0.5 },
    disk: { usedGB: 20, totalGB: 64, fraction: 0.3125 },
  },
};

function machineArea(place: PlaceState | undefined, stage: string | undefined, card?: MachineCardModel) {
  const status = machineChipStatus(place, stage);
  const all = rows({
    summary: card || stage ? CLOUD_SUMMARY : undefined,
    cloud: cloud(place?.move ? { move: place.move } : {}),
    machineChip: { dot: status.dot, ...(status.word ? { word: translate(status.word) } : {}) },
    ...(card ? { machineCard: { model: card } } : {}),
  });
  const pick = (id: string) => all.find((row) => row.id === id);
  return { machine: pick("machine"), card: pick("machine-card"), move: pick("place-move"), all };
}

test("Session Info's machine row draws the composer chip's status: local, Cloud awake, asleep, moving, failed", () => {
  // Local at rest: no dot, the kind word.
  const local = machineArea(placeOf({ mode: "local", at: "local" }), undefined);
  expect(local.machine?.dot).toBeUndefined();
  // Cloud awake: no dot on the row nor on its card, never a green ("done") tone.
  const awake = machineArea(placeOf({ mode: "cloud", at: "cloud" }), "ready", AWAKE);
  expect(awake.machine?.dot).toBeUndefined();
  expect(awake.card?.dot).toBeUndefined();
  expect(awake.card?.tone).toBeUndefined();
  expect(awake.card?.trailing).toBe(translate("machineCard.awake"));
  // The chip card's meters: memory and disk as used of total.
  expect(awake.all.find((row) => row.id === "machine-card-memory")?.trailing).toBe(
    translate("machineCard.usedOf", { used: "8", total: "16" }),
  );
  expect(awake.all.find((row) => row.id === "machine-card-disk")?.trailing).toBe(
    translate("machineCard.usedOf", { used: "20", total: "64" }),
  );
  // Asleep: the word everywhere, a grey dot.
  const asleep = machineArea(placeOf({ mode: "cloud", at: "cloud" }), "paused", {
    name: "swift-otter",
    status: "paused",
    usage: { kind: "asleep" },
  });
  expect(asleep.machine?.trailing).toBe(translate("machineCard.asleep"));
  expect(asleep.machine?.dot).toBe("idle");
  expect(asleep.card?.trailing).toBe(translate("machineCard.asleep"));
  expect(asleep.card?.dot).toBe("idle");
  // Waking: the card's dot is the busy one, not a spinner.
  const waking = machineArea(placeOf({ mode: "cloud", at: "cloud" }), "booting", {
    name: "swift-otter",
    status: "starting",
    usage: { kind: "asleep" },
  });
  expect(waking.machine?.trailing).toBe(translate("machineCard.waking"));
  expect([waking.machine?.dot, waking.card?.dot]).toEqual(["busy", "busy"]);
  // Moving: the chip's word and one steady yellow dot on the row and its move line; no spinner.
  const moving = machineArea(placeOf({ mode: "local", at: "local", move: MOVES.moving }), undefined);
  expect(moving.machine?.trailing).toBe(translate("machineChip.state.copying"));
  expect([moving.machine?.dot, moving.move?.dot, moving.move?.working]).toEqual(["busy", "busy", undefined]);
  // Failed: red on the row and the move line.
  const failed = machineArea(placeOf({ mode: "local", at: "local", move: MOVES.failed }), undefined);
  expect([failed.machine?.dot, failed.move?.dot]).toEqual(["error", "error"]);
});

test("opening the machine row's menu reads the machine's status again", () => {
  let reads = 0;
  const actions = new NativeInfoActions();
  const machine = environmentSection(
    {
      summary: CLOUD_SUMMARY,
      cloud: cloud(),
      onMachineMenuOpen: () => {
        reads += 1;
      },
    },
    actions,
    translate,
  )?.rows.find((row) => row.id === "machine");
  expect(machine?.menuOpen).toBeDefined();
  actions.run(machine!.menuOpen!);
  return Promise.resolve().then(() => expect(reads).toBe(1));
});
