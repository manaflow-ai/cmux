import { afterAll, beforeAll, expect, test } from "bun:test";
import type { MachineInfo } from "@cloud-ts/protocol";
import { MACHINE_DELETED } from "../server/control/src/control.ts";
import { ProviderError } from "../server/control/src/drivers/freestyle-api.ts";
import { LocalDriver } from "../server/control/src/drivers/local.ts";
import type { MachineBoot } from "../server/control/src/drivers/types.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// A machine whose VM the provider no longer has (it answers 404 for it) never dials in again. The plane wrote
// its boot again every two minutes and logged the 404, and that was all: the chat on it stayed "working", a
// prompt queued behind the turn waited with it, and nothing told the person. Now such a machine is gone as a
// deleted one is, and its chats say so. Any other failure of the provider changes nothing.

/** The local driver as a provider of VMs: one it lost answers every wake with the status it was given. */
class LosingDriver extends LocalDriver {
  // Not "local": the plane writes a boot again only for a provider's machines.
  override readonly name = "vms" as "local";
  override readonly capabilities = { pause: true, snapshot: true, resize: true, exec: false, pausesIdle: true };
  readonly failing = new Map<string, number>();
  resumes = 0;
  override async resume(providerId: string, boot: MachineBoot) {
    this.resumes++;
    const status = this.failing.get(providerId);
    if (status === 404) throw new ProviderError("startVm", 404, "NOT_FOUND", `not found: vm ${providerId}`);
    if (status) throw new ProviderError("startVm", status, "INTERNAL", "try again");
    return super.resume(providerId, boot);
  }
  /** The VM's process dies (its link closes), and every wake from now fails with `status`. */
  async lose(providerId: string, status: number) {
    this.failing.set(providerId, status);
    await super.destroy(providerId);
  }
}

type App = Awaited<ReturnType<typeof start>>;
let app: App;
let driver: LosingDriver;
const dir = tempDir("vm-gone");

beforeAll(async () => {
  app = await start({
    port: 0,
    dataDir: dir,
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    linkWaitMs: 5_000,
    development: false,
    driver: (dataDir: string) => (driver = new LosingDriver(`${dataDir}/machines`)),
    // No timer of the plane's own: each test runs the sweep itself.
    env: { ...process.env, CLOUD_TS_WARM: "", CLOUD_TS_API_TOKEN: undefined, CLOUD_TS_LINK_PING_MS: "0", CLOUD_TS_LINK_QUIET_MS: "200", CLOUD_TS_LINK_PROBE_MS: "400" },
  });
});
afterAll(() => {
  app.stop();
  removeDir(dir);
});

async function until<T>(f: () => T | undefined | false | null, ms = 20_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(10);
  }
}

const events = (threadId: string) => app.store.events(threadId).map((e) => e.ev);
const errors = (threadId: string) => events(threadId).filter((e) => e.t === "error");

/** A chat whose turn runs until someone answers its card, with one more prompt queued behind it. */
async function workingChat() {
  const c = app.control;
  const t = c.createThread({ agent: "echo", prompt: "Ask permission: wait here" });
  await until(() => events(t.id).some((e) => e.t === "permission"));
  await c.prompt(t.id, "the one behind");
  await until(() => events(t.id).some((e) => e.t === "queue" && e.items.length === 1));
  const th = c.getThread(t.id)!;
  expect(th.status).toBe("working");
  return { id: t.id, machineId: th.machineId!, providerId: c.providerId(th.machineId!)! };
}

/** The periodic sweep, as it runs once the machine has had no link for over a minute. */
async function sweep(machineId: string) {
  const c = app.control as unknown as { unlinkedSince: Map<string, number>; nudgedAt: Map<string, number>; machines: Map<string, { createdAt: number }>; nudgeUnlinked(): Promise<void> };
  const m = c.machines.get(machineId);
  if (m) m.createdAt = Math.min(m.createdAt, Date.now() - 10 * 60_000);
  c.unlinkedSince.set(machineId, Date.now() - 61_000);
  c.nudgedAt.delete(machineId);
  await c.nudgeUnlinked();
}

const refusal = (p: Promise<unknown>) =>
  p.then(
    () => undefined,
    (e: { code?: string; status?: number; details?: unknown }) => ({ code: e.code, status: e.status, details: e.details }),
  );

test("a chat's machine whose VM the provider no longer has is gone: the running turn ends with the deleted-machine error, and the next prompt is answered at once", async () => {
  const c = app.control;
  const chat = await workingChat();
  await driver.lose(chat.providerId, 404);
  await until(() => !c.isLinked(chat.machineId));
  expect(c.getThread(chat.id)!.status).toBe("working"); // what it stayed for ever

  await sweep(chat.machineId);

  expect(c.getMachine(chat.machineId)).toBeUndefined();
  expect(c.listMachines().some((m) => m.id === chat.machineId)).toBe(false);
  expect(c.getThread(chat.id)!.status).toBe("error");
  const said = errors(chat.id);
  expect(said).toHaveLength(1);
  expect(said[0]).toMatchObject({ t: "error", code: MACHINE_DELETED, message: expect.stringContaining("machine was deleted") });
  expect((said[0] as { details?: { retryable?: boolean } }).details?.retryable ?? false).toBe(false);
  expect(events(chat.id).at(-1)).toEqual(said[0]!);

  // The person's next prompt: the same answer, at once, and the chat does not say it a second time.
  const started = Date.now();
  expect(await refusal(c.prompt(chat.id, "are you there?"))).toEqual({ code: MACHINE_DELETED, status: 410, details: undefined });
  expect(Date.now() - started).toBeLessThan(1_000);
  expect(errors(chat.id)).toHaveLength(1);
});

test("a failure that is not a definite 404 changes nothing: the machine stays and the turn goes on", async () => {
  const c = app.control;
  const chat = await workingChat();
  await driver.lose(chat.providerId, 503);
  await until(() => !c.isLinked(chat.machineId));
  const before = { state: c.getMachine(chat.machineId)!.state, events: events(chat.id).length, resumes: driver.resumes };

  await sweep(chat.machineId);

  expect(driver.resumes).toBe(before.resumes + 1); // the boot was tried
  expect(c.getMachine(chat.machineId)?.state).toBe(before.state);
  expect(c.getThread(chat.id)!.status).toBe("working");
  expect(errors(chat.id)).toHaveLength(0);
  expect(events(chat.id)).toHaveLength(before.events);
  await c.deleteMachine(chat.machineId);
});

test("a pooled machine behaves as before: deleted on a 404, kept on another failure", async () => {
  const c = app.control;
  const spare = async (): Promise<MachineInfo> => {
    const made = await c.createMachine({ size: "sm", pooled: true, name: "pool-sm" });
    return until(() => (c.isLinked(made.id) ? c.getMachine(made.id) : undefined));
  };
  const kept = await spare();
  await driver.lose(c.providerId(kept.id)!, 500);
  await until(() => !c.isLinked(kept.id));
  await sweep(kept.id);
  expect(c.getMachine(kept.id)?.pooled).toBe(true);

  const gone = await spare();
  await driver.lose(c.providerId(gone.id)!, 404);
  await until(() => !c.isLinked(gone.id));
  await sweep(gone.id);
  expect(c.getMachine(gone.id)).toBeUndefined();
  expect(c.getMachine(kept.id)?.pooled).toBe(true);
  await c.deleteMachine(kept.id);
});

test("a request that wakes a silent machine and is told its VM does not exist ends the chat the same way; another failure does not", async () => {
  const c = app.control;
  // The provider paused it unasked (the link stays up and answers nothing), and the wake fails.
  const silent = async (status: number) => {
    const chat = await workingChat();
    await driver.pause(chat.providerId);
    driver.failing.set(chat.providerId, status);
    await Bun.sleep(300);
    return chat;
  };
  const kept = await silent(502);
  expect((await refusal(c.prompt(kept.id, "one")))?.code).not.toBe(MACHINE_DELETED);
  expect(c.getMachine(kept.machineId)).toBeDefined();
  expect(c.getThread(kept.id)!.status).toBe("working");
  expect(errors(kept.id)).toHaveLength(0);
  await c.deleteMachine(kept.machineId);

  const gone = await silent(404);
  expect(await refusal(c.prompt(gone.id, "one"))).toEqual({ code: MACHINE_DELETED, status: 410, details: undefined });
  expect(c.getMachine(gone.machineId)).toBeUndefined();
  expect(c.getThread(gone.id)!.status).toBe("error");
  expect(errors(gone.id).map((e) => (e as { code?: string }).code)).toEqual([MACHINE_DELETED]);
});

test("a machine this plane paused, whose VM is gone when a prompt resumes it, ends the chat with the same error", async () => {
  const c = app.control;
  const t = c.createThread({ agent: "echo", prompt: "Reply with exactly: ok" });
  await until(() => c.getThread(t.id)!.marks.turn_end !== undefined);
  const machineId = c.getThread(t.id)!.machineId!;
  await c.pauseMachine(machineId);
  driver.failing.set(c.providerId(machineId)!, 404);

  expect(await refusal(c.prompt(t.id, "again"))).toEqual({ code: MACHINE_DELETED, status: 410, details: undefined });
  expect(c.getMachine(machineId)).toBeUndefined();
  expect(c.getThread(t.id)!.status).toBe("error");
  expect(errors(t.id).map((e) => (e as { code?: string }).code)).toEqual([MACHINE_DELETED]);
});
