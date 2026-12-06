import { afterEach, expect, test } from "bun:test";
import {
  CLOUD_TEAM_CHANGE_EVENT,
  cloudSignedInForDebug,
  currentCloudPlan,
  currentCloudTeam,
  followCloudTeamChange,
  refreshCloudMachines,
  reloadCloudAccountForTest,
  setCloudMachinesForTest,
} from "./cloudMachines";

const key = "cmux.acpmux.cloud.signedIn";
const signedIn = {
  signedIn: true,
  loaded: true,
  machines: [],
  team: { name: "Personal", personal: true },
  plan: { state: "active", id: "next_pro", max_size: "lg" },
};

function deferred() {
  let resolve!: (value: unknown) => void;
  const promise = new Promise<unknown>((done) => {
    resolve = done;
  });
  return { promise, resolve };
}

afterEach(() => setCloudMachinesForTest([]));

test("a new page never treats persisted account state as a current sign-in verdict", async () => {
  const original = Object.getOwnPropertyDescriptor(globalThis, "localStorage");
  const kept = new Map<string, string>();
  Object.defineProperty(globalThis, "localStorage", {
    configurable: true,
    value: {
      getItem: (key: string) => kept.get(key) ?? null,
      setItem: (key: string, value: string) => kept.set(key, value),
      removeItem: (key: string) => kept.delete(key),
    },
  });
  try {
    for (const previous of ["false", "true"]) {
      kept.set(key, previous);
      reloadCloudAccountForTest();
      expect(cloudSignedInForDebug()).toBeUndefined();
      const answer = deferred();
      const reading = refreshCloudMachines(() => answer.promise);
      expect(cloudSignedInForDebug()).toBeUndefined();
      answer.resolve(signedIn);
      await reading;
      expect(cloudSignedInForDebug()).toBe(true);
    }
  } finally {
    if (original) Object.defineProperty(globalThis, "localStorage", original);
    else Reflect.deleteProperty(globalThis, "localStorage");
  }
});

test("an account change invalidates sign-in immediately while the replacement list is delayed", async () => {
  await refreshCloudMachines(async () => ({ signedIn: false, loaded: false, machines: [] }));
  const stale = deferred();
  const oldRead = refreshCloudMachines(() => stale.promise);
  const next = deferred();
  const target = new EventTarget();
  const stop = followCloudTeamChange(() => next.promise, target);
  try {
    target.dispatchEvent(new Event(CLOUD_TEAM_CHANGE_EVENT));
    expect(cloudSignedInForDebug()).toBeUndefined();
    stale.resolve({ signedIn: false, loaded: false, machines: [] });
    await oldRead;
    expect(cloudSignedInForDebug()).toBeUndefined();
    next.resolve(signedIn);
    await refreshCloudMachines(() => next.promise);
    expect(cloudSignedInForDebug()).toBe(true);
  } finally {
    stale.resolve({});
    next.resolve({});
    stop();
  }
});

test("account invalidation drops the previous team's plan and team before a new read finishes", async () => {
  await refreshCloudMachines(async () => signedIn);
  const next = deferred();
  const target = new EventTarget();
  const stop = followCloudTeamChange(() => next.promise, target);
  try {
    target.dispatchEvent(new Event(CLOUD_TEAM_CHANGE_EVENT));
    expect(cloudSignedInForDebug()).toBeUndefined();
    expect(currentCloudTeam()).toBeUndefined();
    expect(currentCloudPlan().state).toBe("unknown");
    next.resolve({ signedIn: false, loaded: false, machines: [] });
    await refreshCloudMachines(() => next.promise);
    expect(cloudSignedInForDebug()).toBe(false);
  } finally {
    next.resolve({});
    stop();
  }
});

test("a failed machine list cannot invent a signed-out verdict when the app account read failed", async () => {
  const { cloudV2MachinesCall } = await import("./cloudV2Machines");
  const call = cloudV2MachinesCall(
    {
      on: () => true,
      told: async (heard) => {
        heard({ "cmux.cloud": { machines: { machines: [], error: "team unavailable" } } });
      },
      ask: async () => ({}),
      confirmDelete: () => false,
    },
    async () => {
      throw { code: "native.not_connected" };
    },
  );
  await refreshCloudMachines(call);
  expect(cloudSignedInForDebug()).toBeUndefined();
});
