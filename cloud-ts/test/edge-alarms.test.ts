import { expect, test } from "bun:test";
import { EdgeRuntime } from "../server/edge/src/alarms.ts";
import type { DurableObjectStorage } from "../server/edge/src/cf.ts";

// The object has one alarm. An alarm whose time has passed can fire while the call that set it is still awaited; the
// runtime must then not believe that it still has one, or no sweep runs again and an idle machine is never paused.

/** Storage with one alarm. `during` runs while a call is under way, as the platform or another event can. */
function storage() {
  const s = {
    at: null as number | null,
    during: {} as { set?: () => Promise<void> | void; delete?: () => Promise<void> | void; get?: () => Promise<void> | void },
    failSet: false,
    getAlarm: async () => {
      const at = s.at;
      await s.during.get?.();
      return at;
    },
    setAlarm: async (at: number) => {
      if (s.failSet) throw new Error("storage is away");
      s.at = at;
      await s.during.set?.();
    },
    deleteAlarm: async () => {
      s.at = null;
      await s.during.delete?.();
    },
  };
  return s;
}
type Store = ReturnType<typeof storage>;
const runtime = (s: Store) => new EdgeRuntime(s as unknown as DurableObjectStorage);
const settle = async () => {
  for (let i = 0; i < 50; i++) await Promise.resolve();
};
/** What the platform does when the time has come: the alarm is gone, then the handler runs. */
const fire = (s: Store, rt: EdgeRuntime) => {
  s.at = null;
  void rt.onAlarm();
};

test("an alarm that fires while it is being set is followed by the next one", async () => {
  const s = storage();
  const rt = runtime(s);
  let ran = 0;
  let once = true;
  s.during.set = async () => {
    if (!once) return;
    once = false;
    fire(s, rt);
    await settle();
  };
  rt.timers.every(2_000, () => void ran++);
  await settle();
  await settle();
  expect(ran).toBe(1);
  expect(s.at).not.toBeNull(); // the task still wants to run: an alarm is stored
  fire(s, rt);
  await settle();
  expect(s.at).not.toBeNull();
});

test("a task that becomes needed while the alarm is being deleted gets one", async () => {
  const s = storage();
  const rt = runtime(s);
  let needed = true;
  rt.timers.every(2_000, () => {}, { when: () => needed });
  await settle();
  expect(s.at).not.toBeNull();
  needed = false;
  s.during.delete = () => {
    needed = true;
    rt.poke();
  };
  rt.timers.every(2_000, () => {}, { when: () => false }); // any reason to look again: nothing is needed, so it deletes
  await settle();
  expect(s.at).not.toBeNull();
});

test("an alarm that fires while it is being read is not taken for one that is still to come", async () => {
  const s = storage();
  s.at = Date.now() - 1;
  const rt = runtime(s);
  s.during.get = async () => {
    s.during.get = undefined;
    fire(s, rt);
    await settle();
  };
  rt.timers.every(2_000, () => {});
  await settle();
  await settle();
  expect(s.at).not.toBeNull();
});

test("a task due sooner than the stored alarm does not wait for it", async () => {
  const s = storage();
  const rt = runtime(s);
  let done!: () => void;
  rt.waitUntil(new Promise<void>((res) => (done = res))); // the keep-alive: an alarm 20 s away
  await settle();
  expect(s.at! - Date.now()).toBeGreaterThan(15_000);
  let needed = false;
  rt.timers.every(2_000, () => {}, { when: () => needed });
  await settle();
  done();
  needed = true;
  rt.poke();
  await settle();
  expect(s.at! - Date.now()).toBeLessThanOrEqual(2_000);
});

test("a write that fails is tried again at the next event", async () => {
  const s = storage();
  const rt = runtime(s);
  s.failSet = true;
  rt.timers.every(2_000, () => {});
  await settle();
  expect(s.at).toBeNull();
  s.failSet = false;
  rt.poke();
  await settle();
  expect(s.at).not.toBeNull();
});

test("held work gets a new timer with each heartbeat, and none once it ends", async () => {
  const started: number[] = [];
  const pending = new Set<number>();
  const real = { set: globalThis.setInterval, clear: globalThis.clearInterval };
  globalThis.setInterval = ((_fn: () => void) => {
    started.push(started.length + 1);
    pending.add(started.length);
    return started.length;
  }) as unknown as typeof setInterval;
  globalThis.clearInterval = ((id: number) => void pending.delete(id)) as unknown as typeof clearInterval;
  try {
    const s = storage();
    const rt = runtime(s);
    let end!: () => void;
    rt.waitUntil(new Promise<void>((done) => (end = done)));
    await settle();
    expect([...pending]).toEqual([1]);
    expect(s.at).not.toBeNull();
    fire(s, rt);
    await settle();
    expect([...pending]).toEqual([2]); // the first one is gone, so its age does not count
    end();
    await settle();
    expect([...pending]).toEqual([]);
  } finally {
    globalThis.setInterval = real.set;
    globalThis.clearInterval = real.clear;
  }
});
