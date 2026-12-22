import { afterEach, expect, test } from "bun:test";
import {
  classicPrimaryAction,
  classicRowActions,
  classicStateLabel,
  importedV2Pick,
  runClassicAction,
} from "./classicCloud";
import { cloudMachineRows as chatMenuMachineRows } from "./cloudMachineMenu";
import {
  classicMoveFromReply,
  cloudMachinesFromReply,
  currentClassicMove,
  moveClassicMachines,
  refreshCloudMachines,
  setClassicMoveForTest,
  setCloudMachinesForTest,
  type ClassicMove,
  type CloudMachine,
} from "./cloudMachines";
import { cloudV2MachinesCall, resetCloudV2MachinesForTest } from "./cloudV2Machines";
import type { Translate } from "./i18n";

afterEach(() => {
  setCloudMachinesForTest([]);
  setClassicMoveForTest();
  resetCloudV2MachinesForTest();
});

// The key itself stands for its words: these tests check which words show, not their translation.
const t = ((key: string) => key) as Translate;
const paused: CloudMachine = { id: "cvm_1", name: "classic-box", stage: "paused", classic: true };
const ready: CloudMachine = { ...paused, stage: "ready" };
const available: ClassicMove = { state: "available", count: 2 };
const reply = (machines: unknown[], classicMove?: unknown) => ({ signedIn: true, loaded: true, machines, classicMove });

test("a classic row keeps its classic flag and team; a team without the flag is dropped", () => {
  expect(
    cloudMachinesFromReply(
      reply([
        { id: "cvm_1", name: "classic-box", stage: "paused", classic: true, team: "Personal" },
        { id: "m_1", name: "paint", stage: "ready", classic: false, team: "Personal" },
      ]),
    ),
  ).toEqual([
    { id: "cvm_1", name: "classic-box", stage: "paused", classic: true, team: "Personal" },
    { id: "m_1", name: "paint", stage: "ready" },
  ]);
});

test("the classic move is read from the reply; none, an unknown state or a signed-out reply is unavailable", () => {
  expect(classicMoveFromReply(reply([], { state: "moved", count: 2, imported: ["m_9", "", 4] }))).toEqual({
    state: "moved",
    count: 2,
    imported: ["m_9"],
  });
  expect(classicMoveFromReply(reply([], { state: "moving" }))).toEqual({ state: "moving" });
  expect(classicMoveFromReply(reply([]))).toEqual({ state: "unavailable" });
  expect(classicMoveFromReply(reply([], { state: "later" }))).toEqual({ state: "unavailable" });
  expect(classicMoveFromReply({ signedIn: false, loaded: true, classicMove: { state: "available" } })).toEqual({
    state: "unavailable",
  });
});

test("a list read publishes the classic move; a refused read hides it again", async () => {
  await refreshCloudMachines(async () => reply([paused], available));
  expect(currentClassicMove()).toEqual(available);
  await refreshCloudMachines(async () => {
    throw new Error("refused");
  });
  expect(currentClassicMove()).toEqual({ state: "unavailable" });
});

test("a classic row reads Classic and its state, and Moving to cmux Cloud while the move runs", () => {
  expect(classicStateLabel(ready, available, t)).toBe("composer.envClassic");
  expect(classicStateLabel(paused, available, t)).toBe("composer.envClassic · composer.envPaused");
  expect(classicStateLabel({ ...paused, stage: "booting" }, available, t)).toBe(
    "composer.envClassic · composer.envStarting",
  );
  expect(classicStateLabel(paused, { state: "moving" }, t)).toBe("composer.envClassic · composer.classicMoving");
});

test("a classic row offers Move to cmux Cloud only while the account can move, then Resume or Open terminal", () => {
  const ran: string[] = [];
  const run = (kind: string, machine: CloudMachine) => void ran.push(`${kind} ${machine.id}`);
  const rows = classicRowActions(paused, available, t, run);
  expect(rows.map(({ id, text, note, reason }) => ({ id, text, note, reason }))).toEqual([
    { id: "move", text: "composer.classicMove", note: "composer.classicChatHint", reason: undefined },
    { id: "resume", text: "unavailable.resumeMachine", note: undefined, reason: undefined },
  ]);
  for (const row of rows) row.run();
  expect(ran).toEqual(["move cvm_1", "resume cvm_1"]);
  // No move to offer: no Move row at all.
  expect(classicRowActions(ready, { state: "unavailable" }, t, run).map((row) => row.text)).toEqual([
    "computer.openTerminal",
  ]);
  // While it moves: Moving to cmux Cloud…, greyed with why; nothing else runs.
  const moving = classicRowActions(ready, { state: "moving" }, t, run);
  expect(moving.map(({ text, reason }) => ({ text, reason }))).toEqual([
    { text: "composer.classicMoving", reason: "composer.classicChatHint" },
  ]);
  // A failed machine only moves.
  expect(classicRowActions({ ...ready, stage: "failed" }, available, t, run).map((row) => row.id)).toEqual(["move"]);
});

test("a pick of a classic row runs its first action, never a chat", () => {
  expect(classicPrimaryAction(paused, available)).toBe("move");
  expect(classicPrimaryAction(paused, { state: "unavailable" })).toBe("resume");
  expect(classicPrimaryAction(ready, { state: "unavailable" })).toBe("open");
  expect(classicPrimaryAction(ready, { state: "moving" })).toBeUndefined();
  expect(classicPrimaryAction({ ...ready, stage: "failed" }, { state: "unavailable" })).toBeUndefined();
});

test("Move to cmux Cloud asks the app, reads the list until the move ends, then lists the new machines", async () => {
  const calls: string[] = [];
  let reads = 0;
  const call = async (method: string, params?: Record<string, unknown>) => {
    calls.push(`${method} ${JSON.stringify(params ?? {})}`);
    if (method === "cloudMachine.migrate") return { state: "moving" };
    reads += 1;
    // The second read sees the move ended: the classic VMs are gone and the new machine is listed.
    return reads < 2
      ? reply([paused], { state: "moving" })
      : reply([{ id: "m_9", name: "classic-box", stage: "ready" }], { state: "moved", imported: ["m_9"] });
  };
  const waits: number[] = [];
  const result = await moveClassicMachines(paused, call, async (ms) => void waits.push(ms));
  expect(result).toEqual({ state: "moved", imported: ["m_9"] });
  expect(calls[0]).toBe('cloudMachine.migrate {"id":"cvm_1"}');
  // Bounded reads, then one fresh read for the new machines.
  expect(waits).toEqual([1_000]);
  expect(calls.at(-1)).toBe('cloudMachine.list {"fresh":true}');
  expect(currentClassicMove()).toEqual({ state: "moved", imported: ["m_9"] });
});

test("a cancelled move does nothing more; a refused one says so; one still running after the last read says moving", async () => {
  const cancelled: string[] = [];
  expect(
    await moveClassicMachines(paused, async (method) => {
      cancelled.push(method);
      return { cancelled: true };
    }),
  ).toEqual({ state: "cancelled" });
  expect(cancelled).toEqual(["cloudMachine.migrate"]);
  expect(
    await moveClassicMachines(paused, async (method) => {
      if (method === "cloudMachine.migrate") throw new Error("refused");
      return reply([paused], available);
    }),
  ).toEqual({ state: "failed" });
  let reads = 0;
  const still = await moveClassicMachines(
    paused,
    async (method) => {
      if (method === "cloudMachine.migrate") return { state: "moving" };
      reads += 1;
      return reply([paused], { state: "moving" });
    },
    async () => undefined,
  );
  expect(still).toEqual({ state: "moving" });
  // Never unbounded: one read per ACTION_READS_MS wait.
  expect(reads).toBe(22);
});

test("a move that made one cmux Cloud machine Cloud v2 lists picks it for the new chat; several leave the pick", async () => {
  const v2 = cloudV2MachinesCall(
    {
      on: () => true,
      told: async (heard) =>
        void heard({
          "cmux.cloud": {
            machines: {
              machines: [
                { id: "m_9", name: "classic-box", stage: "ready", folders: [] },
                { id: "m_8", name: "other", stage: "ready", folders: [] },
              ],
            },
          },
        }),
      ask: async () => ({}),
      confirmDelete: () => true,
    },
    async () => reply([]),
  );
  await v2("cloudMachine.list", {});
  expect(importedV2Pick(["m_9"])).toEqual({ id: "m_9", name: "classic-box" });
  expect(importedV2Pick(["m_9", "m_8"])).toBeUndefined();
  expect(importedV2Pick(["m_unknown"])).toBeUndefined();
  const picks: unknown[] = [];
  const result = await runClassicAction(
    "move",
    paused,
    (pick) => picks.push(pick),
    async (method) =>
      method === "cloudMachine.migrate" ? { state: "moved", imported: ["m_9"] } : reply([], { state: "moved" }),
  );
  expect(result).toEqual({ state: "moved", imported: ["m_9"] });
  expect(picks).toEqual([{ id: "m_9", name: "classic-box" }]);
});

test("Resume and Open terminal of a classic row go the way a machine's pick goes", async () => {
  const calls: string[] = [];
  const call = async (method: string, params?: Record<string, unknown>) => {
    calls.push(`${method} ${JSON.stringify(params ?? {})}`);
    return method === "cloudMachine.list" ? reply([paused], available) : {};
  };
  await runClassicAction("resume", paused, undefined, call);
  await runClassicAction("open", ready, undefined, call);
  expect(calls.filter((line) => !line.startsWith("cloudMachine.list"))).toEqual([
    'cloudMachine.resume {"id":"cvm_1"}',
    'cloudMachine.open {"id":"cvm_1"}',
  ]);
});

test("the chat menu offers a classic machine no Pause or Delete: Resume while paused, Open terminal while ready", () => {
  const rows = (machine: CloudMachine) =>
    chatMenuMachineRows(
      machine,
      false,
      t,
      async () => ({}),
      () => undefined,
      () => ({ session: "s1", running: false }),
      async () => true,
      "s1",
    ).map((row) => (row === "separator" ? row : row.key));
  expect(rows(paused)).toEqual(["resumeMachine"]);
  expect(rows(ready)).toEqual(["openClassicTerminal"]);
  expect(rows({ ...ready, stage: "booting" })).toEqual([]);
});
