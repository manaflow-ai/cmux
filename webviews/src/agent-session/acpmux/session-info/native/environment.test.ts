// Session Info's native machine area (environment.ts), as the web's: the plan's gate, the chat's move from the
// composer chip's own state, and a Cloud chat's machine card. Leo, 2026-12-01: "i feel like the session info could
// still use something like that"; "cuz this area could also have the move to cloud/local we just have to make sure
// we have the state".
import { afterEach, expect, test } from "bun:test";
import { setExperimentSwitches } from "../../../../experiments/switches";
import { translate } from "../../i18n";
import { MOVES } from "../../place/fixtures";
import type { SessionInfoCloudControl } from "../../hybrid/SessionInfoCloud";
import { environmentSection, type EnvironmentInput } from "./environment";
import { NativeInfoActions } from "./model";

afterEach(() => setExperimentSwitches({}));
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
  const all = rows({ cloud: cloud({ blocked: { why: "no-plan" } }), machineMoves: true });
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
  expect(moving?.working).toBe(true);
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

// With cmux Cloud off by release flag, no Cloud move and no place choices on the row. Moves between the person's own
// Macs are its menu (Leo, 2026-12-13: "toss the thing in session info"), as the page builds them.
test("Cloud off: the machine row offers only the page's Mac moves: no place choices, no Runs On, no gate line", () => {
  setExperimentSwitches({ cloudRelease: false });
  const all = rows({
    cloud: cloud({ blocked: { why: "no-plan" } }),
    machineMenu: [
      { id: "device:here", label: "Studio Mac", checked: true, disabled: true, run: () => undefined },
      { id: "device:studio-mac", label: "studio-mac · Connected", run: () => undefined },
    ],
  });
  const machine = all.find((row) => row.id === "machine");
  expect(machine?.menu?.map((item) => item.label)).toEqual(["Studio Mac", "studio-mac · Connected"]);
  expect(machine?.menu?.[0]).toMatchObject({ disabled: true, symbol: "checkmark" });
  expect(all.some((row) => row.id === "runsOn")).toBe(false);
  expect(all.some((row) => row.id === "place-gate")).toBe(false);
  const plain = rows({ cloud: cloud({ blocked: { why: "no-plan" } }) }).find((row) => row.id === "machine");
  expect(plain?.menu ?? []).toEqual([]);
});

test("the machine row names the machine and says This Mac or Cloud at its end", () => {
  const local = rows({}).find((row) => row.id === "machine");
  expect(local?.title).toBe("Studio Mac");
  expect(local?.trailing).toBe(translate("place.thisMac"));
  const onCloud = rows({ summary: CLOUD_SUMMARY, machineTitle: "machine-3" }).find((row) => row.id === "machine");
  expect(onCloud?.title).toBe("machine-3");
  expect(onCloud?.trailing).toBe(translate("composer.cloud"));
});

test("a move under way still shows its line with Cancel while the row offers no move", () => {
  const moving = rows({ cloud: cloud({ move: MOVES.moving }) }).find((row) => row.id === "place-move");
  expect(moving?.buttons?.map((button) => button.label)).toEqual([translate("place.move.cancel")]);
});
