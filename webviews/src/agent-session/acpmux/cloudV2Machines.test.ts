import { beforeEach, expect, test } from "bun:test";
import { cloudMachinesFromReply } from "./cloudMachines";
import { cloudSizeRows } from "./cloudOptions/cloudOptionsModel";
import { cloudPlanFromReply } from "./cloudPlans";
import { CLOUD_V2_HARNESS, cloudV2Start } from "./cloudV2";
import {
  cloudV2MachineById,
  cloudV2MachineFolders,
  cloudV2PickFolder,
  cloudV2MachineOption,
  cloudV2MachinePick,
  cloudV2Plan,
  cloudV2MachineRows,
  cloudV2MachinesCall,
  isCloudV2Machine,
  resetCloudV2MachinesForTest,
  setCloudV2MachinePick,
  type CloudV2MachinesPort,
} from "./cloudV2Machines";
import { CLOUD_V2_OPTION, splitCloudV2Options } from "./cloudV2Moves";
import { menuCloudFolders } from "./sourcePickerModel";

beforeEach(() => resetCloudV2MachinesForTest());

const size = { cpu: 4, memoryMb: 8192, diskMb: 32768 };
const meta = (machines: unknown[]) => ({ "cmux.cloud": { backend: "v2", machines: { machines } } });
const paint = { id: "m_1", name: "paint", stage: "ready", size, folders: ["/home/ubuntu/paint", "relative"] };
const sleeper = { id: "m_2", name: "big", stage: "paused", size, folders: [] };

/// A page whose bridge tells `told` to a chat in no folder, and answers each ask from `answers`.
function page(told: unknown, over: Partial<CloudV2MachinesPort> = {}, appSignedIn: boolean | null = true) {
  const asked: string[] = [];
  const hosted: string[] = [];
  let reads = 0;
  const port: CloudV2MachinesPort = {
    on: () => true,
    told: async (heard) => {
      reads += 1;
      // The repository picker's update comes first and carries no machines.
      heard({ "cmux.cloud": { githubPicker: {} } });
      if (told !== undefined) heard(told);
    },
    ask: async (value) => {
      asked.push(value);
      return { _meta: meta([{ ...paint, stage: value.startsWith("pause") ? "paused" : "ready" }]) };
    },
    confirmDelete: () => true,
    ...over,
  };
  const host = async (method: string, params?: Record<string, unknown>) => {
    hosted.push(`${method} ${JSON.stringify(params ?? {})}`);
    if (method === "cloudMachine.list")
      return {
        ...(appSignedIn === null ? {} : { signedIn: appSignedIn }),
        team: "t1",
        machines: [{ id: "v1", name: "old", stage: "ready" }],
      };
    return { host: true };
  };
  let clock = 1_000;
  const call = cloudV2MachinesCall(port, host, () => clock);
  return { call, asked, hosted, reads: () => reads, tick: (ms: number) => void (clock += ms) };
}

test("the bridge's rows are read from `_meta`, and from nothing else", () => {
  expect(cloudV2MachineRows(meta([paint, { id: "", name: "x", stage: "ready" }, null]))).toEqual([
    // A folder that is no path on the machine is dropped.
    { id: "m_1", name: "paint", stage: "ready", size, folders: ["/home/ubuntu/paint"] },
  ]);
  expect(cloudV2MachineRows({ "cmux.cloud": { backend: "v2" } })).toBeUndefined();
  expect(cloudV2MachineRows(undefined)).toBeUndefined();
});

test("off, every call is the app's", async () => {
  const p = page(meta([paint]), { on: () => false }, false);
  expect(await p.call("cloudMachine.list", {})).toMatchObject({ signedIn: false });
  expect(await p.call("cloudMachine.pause", { id: "m_1" })).toEqual({ host: true });
  expect(p.reads()).toBe(0);
});

test("a bridge that answered never makes a signed-out person read as signed in", async () => {
  // The app says signed out: signed out, whatever the bridge listed.
  const out = page(meta([paint]), {}, false);
  expect(await out.call("cloudMachine.list", {})).toMatchObject({ signedIn: false });
  // The bridge could not read the list (no account, a refused team): its list is empty, and the app's signed in
  // stands, so the picker never reads Sign in for Cloud to a signed-in person (cmux#75337).
  const refusedTold = { "cmux.cloud": { backend: "v2", machines: { machines: [], error: "not signed in" } } };
  const refused = page(refusedTold);
  expect(await refused.call("cloudMachine.list", {})).toMatchObject({ signedIn: true, machines: [] });
  // An older app that names no state: a list the bridge could not read does not say signed in.
  const olderRefused = page(refusedTold, {}, null);
  expect(await olderRefused.call("cloudMachine.list", {})).toMatchObject({ signedIn: undefined, machines: [] });
  // An app reply that names no state (an older app) and a list that was read: signed in.
  const older = page(meta([paint]), {}, null);
  expect(await older.call("cloudMachine.list", {})).toMatchObject({ signedIn: true });
});

test("the machine list is the bridge's machines in the app's reply shape, read once for a menu's reads", async () => {
  const p = page(meta([paint, sleeper]));
  const reply = await p.call("cloudMachine.list", {});
  // The list the page's store reads (cloudMachines.ts): the v2 machines, with their size; the app's team is kept.
  expect(cloudMachinesFromReply(reply)).toEqual([
    { id: "m_1", name: "paint", stage: "ready", size },
    { id: "m_2", name: "big", stage: "paused", size },
  ]);
  expect(reply).toMatchObject({ team: "t1", signedIn: true, loaded: true });
  expect(isCloudV2Machine("m_1")).toBe(true);
  expect(isCloudV2Machine("v1")).toBe(false);
  expect(cloudV2MachineById("m_2")?.stage).toBe("paused");
  await p.call("cloudMachine.list", {});
  expect(p.reads()).toBe(1);
  // A fresh read, or one after a while, asks the bridge again.
  await p.call("cloudMachine.list", { fresh: true });
  p.tick(60_000);
  await p.call("cloudMachine.list", {});
  expect(p.reads()).toBe(3);
});

test("a slow list cannot put a machine back to sleep after a successful wake", async () => {
  const release = Promise.withResolvers<void>();
  let reads = 0;
  const p = page(undefined, {
    told: async (heard) => {
      if (++reads === 2) await release.promise;
      heard(meta([sleeper]));
    },
    ask: async () => ({ _meta: meta([{ ...sleeper, stage: "ready" }]) }),
  });
  await p.call("cloudMachine.list");
  p.tick(5_000);
  await p.call("cloudMachine.list");
  expect(reads).toBe(1);
  p.tick(20_000);
  const old = p.call("cloudMachine.list");
  await p.call("cloudMachine.resume", { id: sleeper.id });
  release.resolve();
  expect(cloudMachinesFromReply(await old)[0]?.stage).toBe("ready");
  expect(cloudV2MachineById(sleeper.id)?.stage).toBe("ready");
  expect(cloudMachinesFromReply(await p.call("cloudMachine.list"))[0]?.stage).toBe("ready");
});

for (const listed of ["requesting", "ready"]) {
  test(`an ordinary refresh after a refused wake with a cached ${listed} machine`, async () => {
    const wake = Promise.withResolvers<unknown>();
    const machine = { ...sleeper };
    const p = page(meta([machine]), { ask: () => wake.promise });
    await p.call("cloudMachine.list");
    const resume = p.call("cloudMachine.resume", { id: sleeper.id });
    machine.stage = listed;
    p.tick(20_000);
    await p.call("cloudMachine.list");
    expect(p.reads()).toBe(2);
    wake.reject(new Error("wake refused"));
    await expect(resume).rejects.toThrow("wake refused");
    // The next ordinary refresh is within the cache lifetime. Only a still-pending
    // machine needs a new read. A later ready row already superseded the refused wake.
    machine.stage = "failed";
    p.tick(5_000);
    const rows = cloudMachinesFromReply(await p.call("cloudMachine.list"));
    expect(rows[0]?.stage).toBe(listed === "ready" ? "ready" : "failed");
    expect(p.reads()).toBe(listed === "ready" ? 2 : 3);
  });
}

for (const [stage, expected, readsAfterRefresh] of [
  ["requesting", "failed", 4],
  ["resuming", "failed", 4],
  ["paused", "failed", 4],
  ["ready", "ready", 3],
  ["failed", "failed", 3],
  ["removed", undefined, 3],
] as const) {
  test(`a list reporting ${stage} across a wake refusal leaves the machine ${expected ?? "absent"}`, async () => {
    const wake = Promise.withResolvers<unknown>();
    const release = Promise.withResolvers<void>();
    const other = { ...paint, name: sleeper.name, stage: "booting" };
    let reads = 0;
    const p = page(undefined, {
      told: async (heard) => {
        reads++;
        if (reads === 3) await release.promise;
        const listed = ["paused", "requesting", stage, "failed"][reads - 1];
        heard(meta(listed === "removed" ? [other] : [other, { ...sleeper, stage: listed }]));
      },
      ask: () => wake.promise,
    });
    await p.call("cloudMachine.list");
    const resume = p.call("cloudMachine.resume", { id: sleeper.id });
    await p.call("cloudMachine.list", { fresh: true });
    const overlapping = p.call("cloudMachine.list", { fresh: true });
    wake.reject(new Error("wake refused"));
    await expect(resume).rejects.toThrow("wake refused");
    release.resolve();
    const rows = cloudMachinesFromReply(await overlapping);
    p.tick(5_000);
    const next = cloudMachinesFromReply(await p.call("cloudMachine.list"));
    expect(next.find((row) => row.id === sleeper.id)?.stage).toBe(expected);
    expect(rows.find((row) => row.id === sleeper.id)?.stage).toBe(expected);
    expect(rows.find((row) => row.id === other.id)?.stage).toBe("booting");
    expect(reads).toBe(readsAfterRefresh);
  });
}

test("a replacement wake can make progress while a read from the refused wake is still pending", async () => {
  const first = Promise.withResolvers<unknown>();
  const second = Promise.withResolvers<unknown>();
  const release = Promise.withResolvers<void>();
  let asked = 0;
  let reads = 0;
  const p = page(undefined, {
    told: async (heard) => {
      if (++reads === 2) await release.promise;
      heard(meta([{ ...sleeper, stage: reads === 1 ? "paused" : "requesting" }]));
    },
    ask: () => (++asked === 1 ? first : second).promise,
  });
  await p.call("cloudMachine.list");
  const resume = p.call("cloudMachine.resume", { id: sleeper.id });
  const overlapping = p.call("cloudMachine.list", { fresh: true });
  first.reject(new Error("wake refused"));
  await expect(resume).rejects.toThrow("wake refused");
  const retry = p.call("cloudMachine.resume", { id: sleeper.id });
  release.resolve();
  expect(cloudMachinesFromReply(await overlapping)[0]?.stage).toBe("requesting");
  second.resolve({ _meta: meta([{ ...sleeper, stage: "ready" }]) });
  await retry;
  expect(cloudMachinesFromReply(await p.call("cloudMachine.list"))[0]?.stage).toBe("ready");
});

for (const [stages, reply, expected] of [
  [["requesting", "resuming"], "ready", "ready"],
  [["ready"], "booting", "ready"],
  [["ready", "paused"], "ready", "paused"],
  [["failed"], "ready", "failed"],
  [["removed"], "ready", undefined],
] as const) {
  test(`a ${reply} wake reply after ${stages.join(" then ")} leaves the machine ${expected ?? "absent"}`, async () => {
    const first = Promise.withResolvers<unknown>();
    let stage = "paused";
    const p = page(undefined, {
      told: async (heard) => {
        heard(meta(stage === "removed" ? [] : [{ ...sleeper, stage }]));
      },
      ask: () => first.promise,
    });
    await p.call("cloudMachine.list");
    const resume = p.call("cloudMachine.resume", { id: sleeper.id });
    for (const next of stages) {
      stage = next;
      await p.call("cloudMachine.list", { fresh: true });
    }
    first.resolve({ _meta: meta([{ ...sleeper, stage: reply }]) });
    await resume;
    expect(cloudV2MachineById(sleeper.id)?.stage).toBe(expected);
    expect(cloudMachinesFromReply(await p.call("cloudMachine.list")).at(0)?.stage).toBe(expected);
  });
}

test("a bridge that says nothing leaves the app's own list", async () => {
  const p = page(undefined, {}, false);
  expect(await p.call("cloudMachine.list", {})).toMatchObject({ signedIn: false, machines: [{ id: "v1" }] });
  // It is not asked again at once: each ask starts a chat of the bridge and waits for its word.
  await p.call("cloudMachine.list", { fresh: true });
  expect(p.reads()).toBe(1);
  p.tick(61_000);
  await p.call("cloudMachine.list", {});
  expect(p.reads()).toBe(2);
});

test("Resume, Pause and Delete of a v2 machine ask the bridge; Delete asks the person first; another machine's are the app's", async () => {
  let confirm = false;
  const p = page(meta([paint]), { confirmDelete: () => confirm });
  await p.call("cloudMachine.list", {});
  await p.call("cloudMachine.resume", { id: "m_1" });
  await p.call("cloudMachine.pause", { id: "m_1" });
  expect(p.asked).toEqual(["resume:m_1", "pause:m_1"]);
  // The action's answer is the list now: no second read to show the new stage.
  expect(cloudMachinesFromReply(await p.call("cloudMachine.list", {}))[0]?.stage).toBe("paused");
  expect(p.reads()).toBe(1);
  await p.call("cloudMachine.delete", { id: "m_1" });
  expect(p.asked).toHaveLength(2);
  confirm = true;
  await p.call("cloudMachine.delete", { id: "m_1" });
  expect(p.asked.at(-1)).toBe("delete:m_1");
  // Nothing of the app's to open or hint for a v2 machine; another machine goes to the app.
  expect(await p.call("cloudMachine.open", { id: "m_1" })).toEqual({});
  expect(await p.call("cloudMachine.wakeHint", { id: "m_1", v: 1 })).toEqual({});
  expect(await p.call("cloudMachine.pause", { id: "v1" })).toEqual({ host: true });
  expect(p.hosted.filter((line) => line.startsWith("cloudMachine.pause"))).toEqual(['cloudMachine.pause {"id":"v1"}']);
});

test("Add project's Folder on a Cloud machine lists each v2 machine's folders under its row", () => {
  const rows = cloudV2MachineRows(
    meta([
      // A folderless chat's own folder and a folder brought from this Mac are no projects of the machine.
      { ...paint, folders: ["/home/ubuntu/chats/chat_1", "/home/ubuntu/paint", "/home/ubuntu/chats/folders/s_1/hq"] },
      { ...sleeper, folders: ["/srv/app"] },
      { ...sleeper, id: "m_3", stage: "failed", folders: ["/x"] },
    ]),
  )!;
  expect(
    cloudV2MachineFolders(
      (id) => `cloud-machine:${id}`,
      (path) => path.split("/").pop()!,
      rows,
    ),
  ).toEqual([
    { id: "/home/ubuntu/paint", label: "paint", peer: "cloud-machine:m_1", machine: "paint" },
    { id: "/srv/app", label: "app", peer: "cloud-machine:m_2", machine: "big" },
  ]);
  // The machine's state is the machine list's own words for it (none for one that is up), never the raw stage;
  // the chat a machine ran last rides along, to tell it from the others.
  expect(
    cloudV2MachineFolders(
      (id) => `cloud-machine:${id}`,
      (path) => path.split("/").pop()!,
      cloudV2MachineRows(meta([{ ...sleeper, folders: ["/srv/app"], last: "  Fix the login page  " }]))!,
      (peer) => (peer === "cloud-machine:m_2" ? "Paused" : undefined),
    ),
  ).toEqual([
    {
      id: "/srv/app",
      label: "app",
      peer: "cloud-machine:m_2",
      machine: "big",
      stage: "Paused",
      note: "Fix the login page",
    },
  ]);
});

test("a picked machine rides the next Cloud v2 start as the bridge's option, with no folder of this Mac when one on the machine was picked", async () => {
  expect(cloudV2MachineOption({ id: "m_1", name: "paint" })).toBe("m_1");
  expect(cloudV2MachineOption({ id: "m_1", name: "paint", folder: "/home/ubuntu/paint" })).toBe(
    "m_1:/home/ubuntu/paint",
  );
  const opened: { harness: string; folder: string | null; options: Record<string, string> }[] = [];
  const start = cloudV2Start({
    on: () => true,
    family: () => "claude",
    open: async (harness, folder, picks) => {
      opened.push({ harness, folder, options: picks.options });
      return { sessionId: "s1" };
    },
  });
  setCloudV2MachinePick({ id: "m_1", name: "paint", folder: "/home/ubuntu/paint" });
  expect(await start({ task: "go", cwd: "/Users/me/paint", harness: "claude" } as never)).toEqual({ ok: true });
  expect(opened[0]).toMatchObject({ harness: CLOUD_V2_HARNESS, folder: null });
  expect(opened[0]!.options[CLOUD_V2_OPTION.machine]).toBe("m_1:/home/ubuntu/paint");
  // The bridge's own option: set on the opened chat, not held as an agent's.
  expect(splitCloudV2Options(opened[0]!.options).direct).toContainEqual([
    CLOUD_V2_OPTION.machine,
    "m_1:/home/ubuntu/paint",
  ]);
  // The pick was that start's.
  expect(cloudV2MachinePick()).toBeUndefined();
  // A machine with no folder picked keeps this Mac's folder for the bridge to bring.
  setCloudV2MachinePick({ id: "m_1", name: "paint" });
  await start({ task: "go", cwd: "/Users/me/paint", harness: "claude" } as never);
  expect(opened[1]).toMatchObject({ folder: "/Users/me/paint" });
  expect(opened[1]!.options[CLOUD_V2_OPTION.machine]).toBe("m_1");
  // The machine's own home picked (Add project's Folder on a Cloud machine): the chat starts where the machine
  // starts chats, and this Mac's folder is not brought there (it was copied to the machine before).
  setCloudV2MachinePick({ id: "m_1", name: "paint", home: true });
  await start({ task: "go", cwd: "/Users/me/paint", harness: "claude" } as never);
  expect(opened[2]).toMatchObject({ folder: null });
  expect(opened[2]!.options[CLOUD_V2_OPTION.machine]).toBe("m_1");
  // No pick: no option.
  await start({ task: "go", harness: "claude" } as never);
  expect(CLOUD_V2_OPTION.machine in opened[3]!.options).toBe(false);
});

const sizes = (allowed: string[]) =>
  ["sm", "md", "lg", "xl", "2xl"].map((id) => ({ id, vcpu: 2, memGiB: 4, diskGiB: 32, allowed: allowed.includes(id) }));
const metaWithSizes = (allowed: string[]) => ({
  "cmux.cloud": { backend: "v2", machines: { machines: [paint], sizes: sizes(allowed) } },
});

test("the sizes Cloud v2 offers are the size menu's plan: allowed sizes pick, the rest are locked", async () => {
  expect(cloudV2Plan(metaWithSizes(["sm", "md", "lg"]))).toEqual({ state: "active", max_size: "lg" });
  expect(cloudV2Plan(metaWithSizes([]))).toEqual({ state: "none" });
  // A bridge that says no sizes: the app's own plan stays.
  expect(cloudV2Plan(meta([paint]))).toBeUndefined();
  const p = page(metaWithSizes(["sm", "md", "lg"]));
  const reply = await p.call("cloudMachine.list", {});
  const plan = cloudPlanFromReply(reply);
  expect(plan).toEqual({ state: "active", id: null, maxSize: "lg" });
  expect(cloudSizeRows(plan).map((row) => [row.size, row.locked])).toEqual([
    ["sm", false],
    ["md", false],
    ["lg", false],
    ["xl", true],
    ["2xl", true],
  ]);
  // Without the bridge's sizes the app's answer is passed as it was (here it names no plan).
  resetCloudV2MachinesForTest();
  expect(cloudPlanFromReply(await page(meta([paint])).call("cloudMachine.list", {})).state).toBe("unknown");
});

test("a machine with no folder worth a row is still listed, with its home", () => {
  const rows = cloudV2MachineRows(
    meta([
      { id: "m_1", name: "chatty", stage: "ready", size, folders: ["/home/dev/chats/chat_1"] },
      { id: "m_2", name: "brought", stage: "paused", size, folders: ["/root/chats/folders/f1/site"] },
      { id: "m_3", name: "new", stage: "ready", size, folders: [] },
      { id: "m_4", name: "broken", stage: "failed", size, folders: [] },
    ]),
  )!;
  const listed = cloudV2MachineFolders(
    (id) => `cloud-machine:${id}`,
    (path) => path.split("/").pop()!,
    rows,
  );
  expect(listed).toEqual([
    { id: "/home/dev", label: "~", home: true, peer: "cloud-machine:m_1", machine: "chatty" },
    { id: "/root", label: "~", home: true, peer: "cloud-machine:m_2", machine: "brought" },
    { id: "~", label: "~", home: true, peer: "cloud-machine:m_3", machine: "new" },
  ]);
  // Those rows are Add project's alone: the folder menu itself lists only folders a chat worked in, so machines
  // with nothing but a home are no sections of it (each read "~ /home/cmux", all the same).
  expect(menuCloudFolders(listed)).toEqual([]);
  const worked = { id: "/home/dev/work/site", label: "site", peer: "cloud-machine:m_5", machine: "site" };
  expect(menuCloudFolders([...listed, worked])).toEqual([worked]);
  // A home nobody named is no folder for the bridge: the pick names the machine alone.
  expect(cloudV2PickFolder("~")).toBeUndefined();
  expect(cloudV2PickFolder("/home/dev")).toBe("/home/dev");
  expect(cloudV2PickFolder(undefined)).toBeUndefined();
});

test("a read that could not ask (the page's connection is not up yet) asks again, and never holds the next reads back", async () => {
  // v15: a fresh New Tab's first read came before its connection; the list then stayed the current Cloud's for a
  // minute (every size pickable, "None yet" under Folder on a Cloud machine).
  let tries = 0;
  const waits: number[] = [];
  const told: CloudV2MachinesPort["told"] = async (heard) => {
    tries += 1;
    if (tries < 3) throw new Error("no client");
    heard(meta([paint]));
  };
  const host = async () => ({ signedIn: true, loaded: true, machines: [{ id: "v1", name: "old", stage: "ready" }] });
  const port: CloudV2MachinesPort = { on: () => true, told, ask: async () => ({}), confirmDelete: () => true };
  const call = cloudV2MachinesCall(
    port,
    host,
    () => 1_000,
    async (ms) => void waits.push(ms),
  );
  expect(cloudMachinesFromReply(await call("cloudMachine.list", {}))).toEqual([
    { id: "m_1", name: "paint", stage: "ready", size },
  ]);
  expect(waits).toEqual([300, 600]);

  // Never reachable: the app's own list is the answer, and the very next read asks again (no minute's hold).
  let never = 0;
  const down = cloudV2MachinesCall(
    {
      ...port,
      told: async () => {
        never += 1;
        throw new Error("no client");
      },
    },
    host,
    () => 1_000,
    async () => {},
  );
  expect(cloudMachinesFromReply(await down("cloudMachine.list", {}))).toEqual([
    { id: "v1", name: "old", stage: "ready" },
  ]);
  const after = never;
  await down("cloudMachine.list", {});
  expect(never).toBeGreaterThan(after);
});
