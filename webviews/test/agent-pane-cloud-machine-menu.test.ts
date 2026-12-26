// l10n-allow-file: test fixture machine names, not shipped UI.
//
// Pause and Resume for a chat's Cloud machine in the chat menu (cloudMachineMenu.ts,
// cmuxterm-hq#4755): the chat's peer names one of the account's machines (any case); a running
// machine offers Pause, stopping a running turn first and saying so; a paused one offers Resume;
// one starting, failed or not the account's offers nothing. A pick runs one native call (the app
// checks the click) and reads the account's list again, whatever the app answered. Stop and
// Pause pauses only once the turn has ended; the list is read until the machine's stage moves.
import { expect, test } from "bun:test";
import {
  CHANGE_WAIT_MS,
  chatCloudMachine,
  cloudMachineRows,
  createStopWaiter,
  EVICT_WARN_MS,
} from "../src/agent-session/acpmux/cloudMachineMenu";
import {
  ACTION_READS_MS,
  cloudMachinesFromReply,
  readUntilMoved,
  setCloudMachinesForTest,
  type CloudMachine,
} from "../src/agent-session/acpmux/cloudMachines";
import type { ChatMenuItem } from "../src/agent-session/acpmux/header/chatHeaderToolsModel";
import { translate as t } from "../src/agent-session/acpmux/i18n";

const machines: CloudMachine[] = [
  { id: "vm_run", name: "Dev-VM-2", stage: "ready" },
  { id: "vm_paused", name: "build box", stage: "paused" },
  { id: "vm_boot", name: "fresh", stage: "booting" },
];

test("a Cloud chat's machine is the account's machine of its peer name, any case", () => {
  expect(chatCloudMachine({ hostKind: "cloud", peer: "dev-vm-2" }, machines)?.id).toBe("vm_run");
  expect(chatCloudMachine({ hostKind: "cloud", host: "BUILD BOX" }, machines)?.id).toBe("vm_paused");
  expect(chatCloudMachine({ hostKind: "ssh", peer: "dev-vm-2" }, machines)).toBeUndefined();
  expect(chatCloudMachine({ hostKind: "local", host: "This Mac" }, machines)).toBeUndefined();
  expect(chatCloudMachine({ hostKind: "cloud", peer: "elsewhere" }, machines)).toBeUndefined();
  expect(chatCloudMachine(undefined, machines)).toBeUndefined();
  // Two machines of that name: neither, so a pick never lands on the other one.
  const twins = [...machines, { id: "vm_twin", name: "dev-vm-2", stage: "ready" }];
  expect(chatCloudMachine({ hostKind: "cloud", peer: "dev-vm-2" }, twins)).toBeUndefined();
  // A peer name the account does not have still lets the host's name match.
  expect(chatCloudMachine({ hostKind: "cloud", peer: "stale", host: "build box" }, machines)?.id).toBe("vm_paused");
  // Peer and host naming two different machines: neither.
  expect(chatCloudMachine({ hostKind: "cloud", peer: "dev-vm-2", host: "build box" }, machines)).toBeUndefined();
  // Both naming the same machine: that one.
  expect(chatCloudMachine({ hostKind: "cloud", peer: "dev-vm-2", host: "DEV-VM-2" }, machines)?.id).toBe("vm_run");
});

function rows(
  machine: CloudMachine | undefined,
  working: boolean,
  stops = true,
  state: { session: string | undefined; running: boolean } = { session: "s1", running: working },
  now = Date.now(),
) {
  const calls: [string, unknown][] = [];
  let reads = 0;
  const call = async (method: string, params?: Record<string, unknown>) => {
    calls.push([method, params]);
    if (method === "cloudMachine.pause" && params?.id === "vm_refused") throw new Error("gesture");
    return {};
  };
  const items = cloudMachineRows(
    machine,
    working,
    t,
    call,
    () => (reads += 1),
    () => ({ ...state }),
    async (session) => {
      calls.push(["(turn ended?)", session]);
      // A stop that took: the chat's turn no longer runs.
      if (stops) state.running = false;
      return stops;
    },
    "s1",
    now,
  );
  // The first row a click runs (a paused machine's info rows run nothing), or the one of `key`.
  const pick = async (key?: string) => {
    const item = items.find(
      (row) => row !== "separator" && (key ? row.key === key : row.onSelect !== undefined),
    ) as Exclude<ChatMenuItem, "separator">;
    item.onSelect!();
    await new Promise((resolve) => setImmediate(resolve));
  };
  return { items, calls, pick, reads: () => reads, state };
}

const label = (item: ChatMenuItem | undefined) => (item && item !== "separator" ? item.label : undefined);

test("a running machine offers Pause, which pauses it and reads the list again", async () => {
  const r = rows(machines[0], false);
  expect(r.items.map(label)).toEqual([t("chatMenu.pauseMachine"), t("chatMenu.deleteMachine")]);
  await r.pick();
  expect(r.calls).toEqual([["cloudMachine.pause", { id: "vm_run" }]]);
  expect(r.reads()).toBe(1);
});

test("while the chat's turn runs, Pause says it stops the turn and stops it first", async () => {
  const r = rows(machines[0], true);
  expect(r.items.map(label)).toEqual([t("chatMenu.stopAndPauseMachine"), t("chatMenu.deleteMachine")]);
  await r.pick();
  expect(r.calls).toEqual([
    ["chat.cancel", undefined],
    ["(turn ended?)", "s1"],
    ["cloudMachine.pause", { id: "vm_run" }],
  ]);
});

test("the pick reads the chat's turn when it runs, not when the menu was drawn", async () => {
  // Drawn while idle; a turn began before the click: it is stopped first all the same.
  const r = rows(machines[0], false, true, { session: "s1", running: true });
  await r.pick();
  expect(r.calls.map(([method]) => method)).toEqual(["chat.cancel", "(turn ended?)", "cloudMachine.pause"]);
});

test("a turn that starts again in the chat after the stop is not frozen", async () => {
  const state = { session: "s1" as string | undefined, running: true };
  const calls: string[] = [];
  const items = cloudMachineRows(
    machines[0],
    true,
    t,
    async (method) => void calls.push(method),
    () => undefined,
    () => ({ ...state }),
    async () => {
      // The turn stopped; a queued prompt started the next one before the pause.
      state.running = true;
      return true;
    },
    "s1",
  );
  (items[0] as Exclude<ChatMenuItem, "separator">).onSelect!();
  await new Promise((resolve) => setImmediate(resolve));
  expect(calls).toEqual(["chat.cancel"]);
});

test("a Pause picked once the pane shows another chat stops nothing and pauses nothing", async () => {
  // Drawn for s1; the pane moved to s2 before the click.
  const r = rows(machines[0], true, true, { session: "s2", running: true });
  await r.pick();
  expect(r.calls).toEqual([]);
  expect(r.reads()).toBe(1);
});

test("a pick with no chat shown pauses nothing, and still resumes", async () => {
  const r = rows(machines[0], false, true, { session: undefined, running: false });
  await r.pick();
  expect(r.calls).toEqual([]);
  const resume = rows(machines[1], false, true, { session: undefined, running: false });
  await resume.pick();
  expect(resume.calls).toEqual([["cloudMachine.resume", { id: "vm_paused" }]]);
});

test("a pick for a chat the pane has left pauses nothing", async () => {
  const state = { session: "s1" as string | undefined, running: true };
  const calls: string[] = [];
  let reads = 0;
  const items = cloudMachineRows(
    machines[0],
    true,
    t,
    async (method) => void calls.push(method),
    () => (reads += 1),
    () => ({ ...state }),
    async () => {
      // While the stop is awaited, the pane moves to another chat.
      state.session = "s2";
      return true;
    },
    "s1",
  );
  (items[0] as Exclude<ChatMenuItem, "separator">).onSelect!();
  await new Promise((resolve) => setImmediate(resolve));
  expect(calls).toEqual(["chat.cancel"]);
  expect(reads).toBe(1);
});

test("a turn that has not stopped is not frozen: no pause, and the list is read again", async () => {
  const r = rows(machines[0], true, false);
  await r.pick();
  expect(r.calls).toEqual([
    ["chat.cancel", undefined],
    ["(turn ended?)", "s1"],
  ]);
  expect(r.reads()).toBe(1);
});

test("a wait for the turn ends when the turn does, or after its timeout", async () => {
  const waiter = createStopWaiter();
  expect(await waiter.wait(() => false)).toBe(true);
  let running = true;
  const waiting = waiter.wait(() => running, 60_000);
  // A change that leaves the turn running (a forced stop clears only the indicator) ends nothing.
  waiter.changed();
  running = false;
  waiter.changed();
  expect(await waiting).toBe(true);
  expect(await waiter.wait(() => true, 5)).toBe(false);
  // A wait that ended is not resolved again by a later change.
  waiter.changed();
});

test("a paused machine offers Resume; one starting or not the account's offers nothing", async () => {
  const r = rows(machines[1], true);
  expect(r.items.map(label)).toEqual([
    t("chatMenu.machinePausedInfo"),
    t("chatMenu.resumeMachine"),
    t("chatMenu.deleteMachine"),
  ]);
  await r.pick();
  // Resume never stops a turn.
  expect(r.calls).toEqual([["cloudMachine.resume", { id: "vm_paused" }]]);
  expect(rows(machines[2], false).items).toEqual([]);
  expect(rows({ id: "vm_f", name: "f", stage: "failed" }, false).items).toEqual([]);
  expect(rows(undefined, false).items).toEqual([]);
});

test("a pick the app refuses still reads the list again", async () => {
  const r = rows({ id: "vm_refused", name: "x", stage: "ready" }, false);
  await r.pick();
  expect(r.reads()).toBe(1);
});

test("after a pick the list is read until the machine's stage moves, then no more", async () => {
  setCloudMachinesForTest([]);
  const stages = ["ready", "ready", "paused", "paused"];
  const waits: number[] = [];
  let reads = 0;
  const call = async () => ({
    signedIn: true,
    loaded: true,
    machines: [{ id: "vm_run", name: "Dev-VM-2", stage: stages[reads++] }],
  });
  await readUntilMoved(machines[0]!, call, async (ms) => void waits.push(ms));
  expect(reads).toBe(3);
  expect(waits).toEqual(ACTION_READS_MS.slice(1, 3));
});

test("the reads after a pick stop after the last wait when the stage never moves", async () => {
  setCloudMachinesForTest([]);
  let reads = 0;
  const call = async () => {
    reads += 1;
    return { signedIn: true, loaded: true, machines: [{ id: "vm_run", name: "Dev-VM-2", stage: "ready" }] };
  };
  await readUntilMoved(machines[0]!, call, async () => undefined);
  expect(reads).toBe(ACTION_READS_MS.length);
});

// Leo, 2026-11-08: "how would I be able to shut it down?" Delete Machine… in both stages; the app
// asks before it deletes (Kill Machine's sheet), so the row runs one call and never stops a turn.
test("Delete Machine… asks the app to delete, running or paused, and reads the list again", async () => {
  for (const machine of [machines[0]!, machines[1]!]) {
    const r = rows(machine, true);
    const row = r.items.find((item) => item !== "separator" && item.key === "deleteMachine");
    expect(row !== "separator" && row?.destructive).toBe(true);
    await r.pick("deleteMachine");
    expect(r.calls).toEqual([["cloudMachine.delete", { id: machine.id }]]);
    expect(r.reads()).toBe(1);
  }
});

test("while a change is under way the menu says so and offers none; after a refusal it offers them again", async () => {
  const machine = { id: "vm_slow", name: "slow", stage: "ready" };
  let refuse = () => {};
  const asked: string[] = [];
  const failed: string[] = [];
  const draw = () =>
    cloudMachineRows(
      machine,
      false,
      t,
      (method) => {
        asked.push(method);
        return new Promise((_, reject) => (refuse = () => reject(new Error("refused"))));
      },
      () => {},
      () => ({ session: "s", running: false }),
      () => Promise.resolve(true),
      "s",
      undefined,
      () => true,
      (method) => failed.push(method),
    ).filter((item): item is Exclude<ChatMenuItem, "separator"> => item !== "separator");
  const before = draw();
  before.find((item) => item.key === "pauseMachine")!.onSelect!();
  await Promise.resolve();
  expect(draw().map((item) => [item.label, item.disabled])).toEqual([[t("chatMenu.machinePausing"), true]]);
  // A menu drawn before the pick asks nothing on top of it.
  before.find((item) => item.key === "deleteMachine")!.onSelect!();
  expect(asked).toEqual(["cloudMachine.pause"]);
  refuse();
  await new Promise((resolve) => setTimeout(resolve, 0));
  expect(failed).toEqual(["cloudMachine.pause"]);
  expect(draw().map((item) => item.key)).toEqual(["pauseMachine", "deleteMachine"]);
});

/// The rows of one running machine whose calls the test answers itself.
function slow(id: string, call: Parameters<typeof cloudMachineRows>[3], limit?: number) {
  const said: string[] = [];
  let reads = 0;
  const draw = () =>
    cloudMachineRows(
      { id, name: id, stage: "ready" },
      false,
      t,
      call,
      () => (reads += 1),
      () => ({ session: "s", running: false }),
      () => Promise.resolve(true),
      "s",
      undefined,
      () => true,
      (method) => said.push(method),
      limit,
    ).filter((item): item is Exclude<ChatMenuItem, "separator"> => item !== "separator");
  const pick = (key: string) => draw().find((item) => item.key === key)!.onSelect!();
  return { draw, pick, said, reads: () => reads, keys: () => draw().map((item) => item.key) };
}
const settle = (ms = 0) => new Promise((resolve) => setTimeout(resolve, ms));

test("a change nobody ever answers ends at its limit: the rows are back, it is said, and the list is read", async () => {
  let answer = () => {};
  const menu = slow("vm_silent", () => new Promise((resolve) => (answer = () => resolve({}))), 20);
  menu.pick("pauseMachine");
  expect(menu.keys()).toEqual(["machineChanging"]);
  await settle(40);
  expect(menu.keys()).toEqual(["pauseMachine", "deleteMachine"]);
  expect(menu.said).toEqual(["cloudMachine.pause"]);
  expect(menu.reads()).toBe(1);
  // Its answer after all: nothing more is said, and the list is read again.
  answer();
  await settle();
  expect(menu.said).toHaveLength(1);
  expect(menu.reads()).toBe(2);
  expect(CHANGE_WAIT_MS).toBeGreaterThanOrEqual(120_000);
});

test("a stop nobody answers never pauses the machine after its limit", async () => {
  const asked: string[] = [];
  let stopped = () => {};
  const rowsOf = cloudMachineRows(
    { id: "vm_late_stop", name: "x", stage: "ready" },
    true,
    t,
    (method) => {
      asked.push(method);
      return method === "chat.cancel" ? new Promise((resolve) => (stopped = () => resolve({}))) : Promise.resolve({});
    },
    () => {},
    () => ({ session: "s", running: !asked.length }),
    () => Promise.resolve(true),
    "s",
    undefined,
    () => true,
    () => {},
    10,
  );
  const pause = rowsOf[0]!;
  if (pause !== "separator") pause.onSelect!();
  await settle(25);
  stopped();
  await settle();
  expect(asked).toEqual(["chat.cancel"]);
});

test("Delete says Deleting… only after the person's yes; Cancel leaves the rows as they were", async () => {
  let answer: (yes: boolean) => void = () => {};
  let deleted = () => {};
  const menu = slow("vm_asked", async (_method, _params, confirmed) => {
    if (!(await new Promise<boolean>((resolve) => (answer = resolve)))) return {};
    confirmed!();
    return new Promise((resolve) => (deleted = () => resolve({})));
  });
  menu.pick("deleteMachine");
  await settle();
  // The question is open: nothing was agreed to yet.
  expect(menu.keys()).toEqual(["pauseMachine", "deleteMachine"]);
  answer(false);
  await settle();
  expect(menu.keys()).toEqual(["pauseMachine", "deleteMachine"]);
  expect(menu.said).toEqual([]);
  menu.pick("deleteMachine");
  await settle();
  answer(true);
  await settle();
  expect(menu.draw().map((item) => item.label)).toEqual([t("chatMenu.machineDeleting")]);
  deleted();
  await settle();
  expect(menu.keys()).toEqual(["pauseMachine", "deleteMachine"]);
});

test("a second Delete while the question is open asks nothing and deletes nothing", async () => {
  const answers: ((yes: boolean) => void)[] = [];
  let deletes = 0;
  const menu = slow("vm_twice", async (_method, _params, confirmed) => {
    if (!(await new Promise<boolean>((resolve) => answers.push(resolve)))) return {};
    confirmed!();
    deletes += 1;
    return {};
  });
  menu.pick("deleteMachine");
  menu.pick("deleteMachine");
  await settle();
  expect(answers).toHaveLength(1);
  // Cancel: Delete can be asked again.
  answers[0]!(false);
  await settle();
  menu.pick("deleteMachine");
  menu.pick("deleteMachine");
  await settle();
  expect(answers).toHaveLength(2);
  answers[1]!(true);
  await settle();
  expect(deletes).toBe(1);
});

test("a running machine with a time to live says when it is deleted too", () => {
  const drawn = rows({ id: "vm_ttl", name: "ttl", stage: "ready", evictAt: Date.UTC(2026, 10, 20) }, false).items;
  expect(drawn.map((item) => item !== "separator" && item.key)).toEqual([
    "machineEvicts",
    "pauseMachine",
    "deleteMachine",
  ]);
});

test("a paused machine says a message resumes it, and the date it is deleted when known", () => {
  const now = Date.UTC(2026, 10, 8);
  const info = (evictAt?: number) =>
    rows(
      { id: "vm_p", name: "p", stage: "paused", ...(evictAt === undefined ? {} : { evictAt }) },
      false,
      true,
      undefined,
      now,
    ).items.filter((item): item is Exclude<ChatMenuItem, "separator"> => item !== "separator" && !item.onSelect);
  // No date from the server (warn mode, an older server): only what pausing means.
  const plain = info();
  expect(plain.map((item) => [item.label, item.disabled])).toEqual([[t("chatMenu.machinePausedInfo"), true]]);
  // Words to read are wrapped, never cut off.
  expect(plain[0]!.note).toBe(true);
  // A date weeks away: a quiet row.
  const later = info(now + 20 * 24 * 60 * 60 * 1000);
  expect(later).toHaveLength(2);
  expect(later[1]!.label).toContain("2026");
  expect(later[1]!.disabled && !later[1]!.destructive).toBe(true);
  // Within the last week: a warning.
  const soon = info(now + EVICT_WARN_MS - 1);
  expect(soon[1]!.destructive).toBe(true);
  expect(soon[1]!.icon).toBe("status.warning");
});

test("the list reads a machine's delete date only as a positive number", () => {
  const reply = (evictAt: unknown) =>
    cloudMachinesFromReply({
      signedIn: true,
      loaded: true,
      machines: [{ id: "vm", name: "n", stage: "paused", evictAt }],
    });
  expect(reply(1_800_000_000_000)[0]?.evictAt).toBe(1_800_000_000_000);
  for (const odd of [null, undefined, "soon", -1, Number.NaN])
    expect(reply(odd)[0]).toEqual({ id: "vm", name: "n", stage: "paused" });
});

// Review of #38469: a menu kept open across a chat switch must not delete (or pause, or resume)
// the machine of the chat it was drawn for once the pane shows another chat.
test("a row picked after the pane switched chats runs nothing, Delete included", async () => {
  for (const machine of [machines[0]!, machines[1]!]) {
    let shown = true;
    const calls: string[] = [];
    let reads = 0;
    const items = cloudMachineRows(
      machine,
      false,
      t,
      async (method) => void calls.push(method),
      () => (reads += 1),
      () => ({ session: "s1", running: false }),
      async () => true,
      "s1",
      undefined,
      () => shown,
    );
    // The chat switched while the menu stayed open.
    shown = false;
    for (const item of items)
      if (item !== "separator" && item.onSelect) {
        item.onSelect();
        await new Promise((resolve) => setImmediate(resolve));
      }
    expect(calls).toEqual([]);
    expect(reads).toBe(0);
    // Back on the chat it was drawn for: Delete runs.
    shown = true;
    const remove = items.find((item) => item !== "separator" && item.key === "deleteMachine");
    if (remove !== "separator") remove?.onSelect?.();
    await new Promise((resolve) => setImmediate(resolve));
    expect(calls).toEqual(["cloudMachine.delete"]);
  }
});
