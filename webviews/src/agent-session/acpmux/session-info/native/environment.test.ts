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

// https://github.com/manaflow-ai/cmux/issues/76198: the row says where the chat runs and moves nothing, for now.
test("the machine row is no dropdown: no place choices, no chip menu, no Runs On, no gate line", () => {
  const all = rows({
    cloud: cloud({ blocked: { why: "no-plan" } }),
    machineMenu: [{ id: "move", label: "Move to Cloud", run: () => undefined }],
  });
  const machine = all.find((row) => row.id === "machine");
  expect(machine?.menu).toBeUndefined();
  expect(machine?.menuLabel).toBeUndefined();
  expect(all.some((row) => row.id === "runsOn")).toBe(false);
  expect(all.some((row) => row.id === "place-gate")).toBe(false);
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

// https://github.com/manaflow-ai/cmux/issues/77326: the native machine card never repeats the machine name,
// omits empty cards with no specs/status, and omits redundant trailing kind words across Cloud, SSH and Local.
test("native Cloud machine card never repeats the machine name (with specs, without specs, or empty)", () => {
  const withSpecs = rows({
    summary: CLOUD_SUMMARY,
    machineTitle: "machine-31",
    machineCard: {
      model: {
        name: "machine-31",
        specs: { cpu: 2, memoryGB: 4, diskGB: 20 },
        status: "awake",
        usage: { kind: "asleep" },
      },
    },
  });
  expect(withSpecs.find((row) => row.id === "machine")).toMatchObject({
    title: "machine-31",
    trailing: translate("composer.cloud"),
  });
  expect(withSpecs.find((row) => row.id === "machine-card")).toMatchObject({
    title: [
      translate("machineCard.specCpu", { n: "2" }),
      translate("machineCard.specMemory", { n: "4" }),
      translate("machineCard.specDisk", { n: "20" }),
    ].join(" · "),
    trailing: translate("machineCard.awake"),
    tone: "done",
  });
  expect(withSpecs.find((row) => row.id === "machine-card")?.title).not.toContain("machine-31");

  // No specs, paused: status is the card row's title (no duplicate machine name, no duplicate trailing status).
  const noSpecsPaused = rows({
    summary: CLOUD_SUMMARY,
    machineTitle: "machine-31",
    machineCard: {
      model: { name: "machine-31", status: "paused", usage: { kind: "asleep" } },
      wake: () => undefined,
    },
  });
  const pausedCard = noSpecsPaused.find((row) => row.id === "machine-card");
  expect(pausedCard?.title).toBe(translate("machineCard.asleep"));
  expect(pausedCard?.trailing).toBeUndefined();
  expect(noSpecsPaused.find((row) => row.id === "machine-card-wake")?.title).toBe(translate("machineCard.wake"));

  // No specs, starting: status is the title with native spinner.
  const noSpecsWaking = rows({
    summary: CLOUD_SUMMARY,
    machineTitle: "machine-31",
    machineCard: { model: { name: "machine-31", status: "starting", usage: { kind: "asleep" } } },
  });
  expect(noSpecsWaking.find((row) => row.id === "machine-card")).toMatchObject({
    title: translate("machineCard.waking"),
    working: true,
  });
  expect(noSpecsWaking.find((row) => row.id === "machine-card")?.trailing).toBeUndefined();

  // Neither specs nor status: omit the machine-card row entirely.
  const emptyCard = rows({
    summary: CLOUD_SUMMARY,
    machineTitle: "machine-31",
    machineCard: { model: { name: "machine-31", usage: { kind: "asleep" } } },
  });
  expect(emptyCard.some((row) => row.id === "machine-card")).toBe(false);
});

test("native machine row omits redundant trailing kind words across Cloud, SSH and Local and keeps cards Cloud-only", () => {
  const cloudDup = rows({ summary: CLOUD_SUMMARY, machineTitle: translate("composer.cloud") }).find(
    (row) => row.id === "machine",
  );
  expect(cloudDup?.title).toBe(translate("composer.cloud"));
  expect(cloudDup?.trailing).toBeUndefined();

  const sshRows = rows({
    summary: { sessionId: "s", peer: "build-box", cwd: "/srv/atlas" },
    peerKinds: { "build-box": "ssh" },
    machineCard: {
      model: { name: "build-box", specs: { cpu: 4 }, status: "awake", usage: { kind: "asleep" } },
    },
  });
  expect(sshRows.find((row) => row.id === "machine")).toMatchObject({
    title: "build-box",
    trailing: translate("composer.envSSH"),
  });
  expect(sshRows.some((row) => row.id === "machine-card")).toBe(false);

  const sshDup = rows({
    summary: { sessionId: "s", peer: translate("composer.envSSH"), cwd: "/srv/atlas" },
    peerKinds: { [translate("composer.envSSH")]: "ssh" },
  }).find((row) => row.id === "machine");
  expect(sshDup?.trailing).toBeUndefined();

  const localRows = rows({
    machineName: "Studio Mac",
    machineCard: {
      model: { name: "Studio Mac", specs: { cpu: 8 }, status: "awake", usage: { kind: "asleep" } },
    },
  });
  expect(localRows.find((row) => row.id === "machine")).toMatchObject({
    title: "Studio Mac",
    trailing: translate("place.thisMac"),
  });
  expect(localRows.some((row) => row.id === "machine-card")).toBe(false);

  const localDup = rows({ machineName: translate("place.thisMac") }).find((row) => row.id === "machine");
  expect(localDup?.trailing).toBeUndefined();
});
