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
import { setAutoCloudLab } from "../../autoCloudLab";
import { setChatDisplay } from "../../chatDisplay";

// AutoCloud is behind its feature flag (`labs.autoCloud`, default off); these tests draw it on.
setChatDisplay({ "labs.autoCloud": true });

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

// Leo, 2026-12-01: "the remote control row i was thinking about it being the autocloud slider for how many resources
// it'd be until auto moving to cloud and back and whatnot".
const RESERVE = { keep: 75, stops: [0, 25, 50, 75], index: 3, limit: 25, used: 38, over: true } as const;

test("AutoCloud's row stands in Remote Control's slot: the kept share, the agents' use and its stops on AutoCloud", () => {
  const picked: number[] = [];
  const all = rows({
    cloud: cloud({
      view: { lit: true, pin: "auto", at: "local", used: 0, total: 0 },
      reserve: RESERVE,
      setReserve: (p) => picked.push(p),
    }),
    remoteControl: { on: false, set: () => undefined },
  });
  const ids = all.map((row) => row.id);
  expect(ids.indexOf("autoCloud")).toBeLessThan(ids.indexOf("remoteControl"));
  const row = all.find((r) => r.id === "autoCloud");
  expect(row?.title).toBe(translate("sessionInfo.autoCloud.name"));
  expect(row?.tone).toBe("waiting");
  expect(row?.meter).toBe(0.38);
  expect(row?.menu?.map((item) => item.disabled === true)).toEqual([false, false, false, true]);
  expect(row?.subtitle).toContain(translate("sessionInfo.autoCloud.over"));
});

test("off AutoCloud the row says how to turn it on and offers no stops; no reading, no row", () => {
  const off = rows({ cloud: cloud({ reserve: RESERVE, setReserve: () => undefined }) }).find(
    (r) => r.id === "autoCloud",
  );
  expect(off?.subtitle).toBe(translate("sessionInfo.autoCloud.off"));
  expect(off?.menu).toBeUndefined();
  expect(off?.meter).toBeUndefined();
  expect(rows({ cloud: cloud() }).some((r) => r.id === "autoCloud")).toBe(false);
});

test("labs.autoCloud off: no AutoCloud row and Remote Control stands as on base; on: AutoCloud comes first, Remote Control stays", () => {
  const input = {
    cloud: cloud({
      view: { lit: true, pin: "auto" as const, at: "local" as const, used: 0, total: 0 },
      reserve: RESERVE,
      setReserve: () => undefined,
    }),
    remoteControl: { on: false, set: () => undefined },
  };
  setAutoCloudLab(false);
  try {
    const ids = rows(input).map((row) => row.id);
    expect(ids).not.toContain("autoCloud");
    expect(ids).toContain("remoteControl");
  } finally {
    setAutoCloudLab(true);
  }
  const ids = rows(input).map((row) => row.id);
  expect(ids.indexOf("autoCloud")).toBeGreaterThanOrEqual(0);
  expect(ids.indexOf("autoCloud")).toBeLessThan(ids.indexOf("remoteControl"));
});
