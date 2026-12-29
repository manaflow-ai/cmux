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

test("the machine row offers its move menu when enabled and keeps static text when no move menu is supplied", () => {
  const withMenu = rows({
    cloud: cloud({ blocked: { why: "no-plan" } }),
    machineMenu: [
      { id: "move", label: "Move to Cloud", symbol: "icloud.and.arrow.up", run: () => undefined },
      {
        id: "target:cloud-box",
        label: "Move to cloud-box",
        subtitle: "Connected",
        symbol: "server.rack",
        run: () => undefined,
      },
    ],
  });
  const machine = withMenu.find((row) => row.id === "machine");
  expect(machine?.menu?.map((item) => [item.label, item.subtitle, item.symbol])).toEqual([
    ["Move to Cloud", undefined, "icloud.and.arrow.up"],
    ["Move to cloud-box", "Connected", "server.rack"],
  ]);
  expect(machine?.menuLabel).toBe(translate("place.label"));

  const withoutMoves = rows({
    cloud: cloud({ blocked: { why: "no-plan" } }),
    machineMenu: [{ id: "move", label: "Move to Cloud", run: () => undefined }],
    machineMoves: false,
  });
  const staticMachine = withoutMoves.find((row) => row.id === "machine");
  expect(staticMachine?.menu).toBeUndefined();
  expect(staticMachine?.menuLabel).toBeUndefined();
  expect(withoutMoves.some((row) => row.id === "place-gate")).toBe(false);
});

test("the machine row names the machine and says This Mac or Cloud at its end", () => {
  const local = rows({}).find((row) => row.id === "machine");
  expect(local?.title).toBe("Studio Mac");
  expect(local?.trailing).toBe(translate("place.thisMac"));
  const onCloud = rows({ summary: CLOUD_SUMMARY, machineTitle: "machine-3" }).find((row) => row.id === "machine");
  expect(onCloud?.title).toBe("machine-3");
  expect(onCloud?.trailing).toBe(translate("composer.cloud"));
});

test("Claude Code's resumable session id is shown only for Claude and copies its exact value", async () => {
  const copied: string[] = [];
  const actions = new NativeInfoActions();
  const id = "claude-transcript-123";
  const section = environmentSection(
    {
      summary: { sessionId: "s", hostKind: "local", cwd: "/Users/demo", family: "claude", agentSessionId: id },
      onCopyText: (text) => copied.push(text),
    },
    actions,
    translate,
  )!;
  const row = section.rows.find((candidate) => candidate.id === "claude-session-id");
  expect(row).toMatchObject({
    detail: id,
    help: id,
    title: translate("sessionInfo.environment.claudeSessionId"),
  });
  expect(row?.action).toBeDefined();
  actions.run(row!.action!);
  await Promise.resolve();
  await Promise.resolve();
  expect(copied).toEqual([id]);

  const codex = environmentSection(
    {
      summary: { sessionId: "s", hostKind: "local", cwd: "/Users/demo", family: "codex", agentSessionId: id },
      onCopyText: (text) => copied.push(text),
    },
    new NativeInfoActions(),
    translate,
  )!;
  expect(codex.rows.some((candidate) => candidate.id === "claude-session-id")).toBe(false);
});

test("a move under way still shows its line with Cancel while the row offers no move", () => {
  const moving = rows({ cloud: cloud({ move: MOVES.moving }) }).find((row) => row.id === "place-move");
  expect(moving?.buttons?.map((button) => button.label)).toEqual([translate("place.move.cancel")]);
});
