import { afterEach, expect, test } from "bun:test";
import {
  PLACE_CHAT_METHOD,
  autoAddingMachineLine,
  autoParent,
  autoTargets,
  decideAuto,
  keepCloudLanding,
  landingMove,
  landingOf,
  landingTextKey,
  parseAutoDecision,
  takeCloudLanding,
  whenSendRefused,
} from "./autoWhereModel";
import { cloudMachinesFromReply } from "./cloudMachines";

// The daemon's replies as server/place.rs answers them (place_chat_tests.rs).
const OVER_BUDGET_TO_CLOUD = {
  placement: { at: "there", place: "cloud" },
  reason: { code: "over_budget", level: "warning", over: ["cpu"] },
  why: "this machine is over budget (Warning: cpu)",
  targets: 1,
};
const NO_ROOM_HERE = {
  placement: { at: "here" },
  reason: { code: "no_room", level: "warning", over: ["cpu"], places: [] },
  why: "this machine is over budget (Warning: cpu) and no other machine is available",
  targets: 0,
};

test("Cloud is a target only while offered and not known signed out", () => {
  expect(autoTargets({ cloudOffered: true })).toEqual([{ place: "cloud", headroom: "room" }]);
  expect(autoTargets({ cloudOffered: true, signedIn: true })).toEqual([{ place: "cloud", headroom: "room" }]);
  expect(autoTargets({ cloudOffered: true, signedIn: false })).toEqual([]);
  expect(autoTargets({ cloudOffered: false, signedIn: true })).toEqual([]);
});

test("a reply reads into a decision; anything else is none", () => {
  expect(parseAutoDecision(OVER_BUDGET_TO_CLOUD)?.placement).toEqual({ at: "there", place: "cloud" });
  expect(parseAutoDecision(NO_ROOM_HERE)?.placement).toEqual({ at: "here" });
  expect(parseAutoDecision(undefined)).toBeUndefined();
  expect(parseAutoDecision({ placement: { at: "there" }, reason: { code: "x" } })).toBeUndefined();
  expect(parseAutoDecision({ placement: { at: "here" }, reason: {} })).toBeUndefined();
  expect(parseAutoDecision("here")).toBeUndefined();
});

test("a scale-up admission becomes Auto's machine line only while scalingUp is true", () => {
  expect(autoAddingMachineLine({ warning: "a machine is being added", scalingUp: true })).toBe("auto.addingMachine");
  expect(autoAddingMachineLine({ warning: "lane is over cap", scalingUp: false })).toBeUndefined();
  expect(autoAddingMachineLine({ warning: "lane is over cap" })).toBeUndefined();
});

test("only Cloud is a place the page starts a chat on; any other place runs here", () => {
  expect(landingOf(parseAutoDecision(OVER_BUDGET_TO_CLOUD))).toEqual({
    went: "cloud",
    code: "over_budget",
    why: OVER_BUDGET_TO_CLOUD.why,
  });
  const elsewhere = parseAutoDecision({ ...OVER_BUDGET_TO_CLOUD, placement: { at: "there", place: "studio" } });
  expect(landingOf(elsewhere).went).toBe("here");
  expect(landingOf(undefined)).toEqual({ went: "here", code: "no_daemon" });
});

test("Auto asks the daemon with the targets as data, and never fails", async () => {
  const asked: unknown[] = [];
  const landing = await decideAuto(
    async (method, params) => {
      asked.push(method, params);
      return OVER_BUDGET_TO_CLOUD;
    },
    autoTargets({ cloudOffered: true }),
  );
  expect(asked).toEqual([PLACE_CHAT_METHOD, { where: "auto", targets: [{ place: "cloud", headroom: "room" }] }]);
  expect(landing.went).toBe("cloud");
  // No daemon serving it, a refusal, or a reply it can't read: here, and the line says why.
  expect(await decideAuto(undefined, [])).toEqual({ went: "here", code: "no_daemon" });
  expect(
    await decideAuto(async () => {
      throw new Error("refused");
    }, []),
  ).toEqual({ went: "here", code: "no_daemon" });
  expect(await decideAuto(async () => ({ nonsense: true }), [])).toEqual({ went: "here", code: "no_daemon" });
});

test("from a chat on a Cloud machine, Auto sends the parent and this start's key (RFD 0168 2b)", async () => {
  const asked: unknown[] = [];
  const machines = [{ id: "vm_a", fork: true as const }, { id: "vm_b" }];
  const parent = autoParent("vm_a", machines);
  expect(parent).toEqual({ machine: "vm_a", fork: true });
  await decideAuto(
    async (_method, params) => {
      asked.push(params);
      return OVER_BUDGET_TO_CLOUD;
    },
    autoTargets({ cloudOffered: true }),
    { parent: parent!, key: "k1" },
  );
  expect(asked).toEqual([
    {
      where: "auto",
      targets: [{ place: "cloud", headroom: "room" }],
      parent: { machine: "vm_a", fork: true },
      key: "k1",
    },
  ]);
  // A machine whose record says no fork, or one the list does not hold yet: sent unforkable, the daemon keeps the warm path.
  expect(autoParent("vm_b", machines)).toEqual({ machine: "vm_b", fork: false });
  expect(autoParent("vm_c", machines)).toEqual({ machine: "vm_c", fork: false });
  // Not on a Cloud machine: no parent.
  expect(autoParent(undefined, machines)).toBeUndefined();
  // The list row's `fork` (cloudMachine.list), read only when exactly true.
  const rows = cloudMachinesFromReply({
    signedIn: true,
    loaded: true,
    machines: [
      { id: "vm_a", name: "a", stage: "ready", fork: true },
      { id: "vm_b", name: "b", stage: "ready", fork: "yes" },
    ],
  });
  expect(autoParent("vm_a", rows)?.fork).toBe(true);
  expect(autoParent("vm_b", rows)?.fork).toBe(false);
});

test("each landing has one plain sentence and the chat's own move back", () => {
  expect(landingTextKey({ went: "cloud", code: "over_budget" })).toBe("auto.wentCloud");
  expect(landingTextKey({ went: "here", code: "within_budget" })).toBe("auto.keptHere");
  expect(landingTextKey({ went: "here", code: "no_room" })).toBe("auto.keptHereNoCloud");
  expect(landingTextKey({ went: "here", code: "no_daemon" })).toBe("auto.keptHereUnread");
  expect(landingTextKey({ went: "here", code: "budget_unknown" })).toBe("auto.keptHereUnread");
  expect(landingMove({ went: "cloud", code: "over_budget" })).toBe("bringBack");
  expect(landingMove({ went: "here", code: "within_budget" })).toBe("move");
});

const scope = globalThis as Record<string, unknown>;
const savedStorage = scope.localStorage;
afterEach(() => {
  if (savedStorage === undefined) delete scope.localStorage;
  else scope.localStorage = savedStorage;
});
function memoryStorage(): Storage {
  const items = new Map<string, string>();
  return {
    get length() {
      return items.size;
    },
    clear: () => items.clear(),
    getItem: (key) => items.get(key) ?? null,
    key: (index) => [...items.keys()][index] ?? null,
    removeItem: (key) => void items.delete(key),
    setItem: (key, value) => void items.set(key, value),
  };
}

test("each Cloud start can claim only its own Auto landing, once, in either arrival order", () => {
  scope.localStorage = memoryStorage();
  const first = { went: "cloud" as const, code: "over_budget", why: "CPU busy" };
  const second = { ...first, why: "Low memory" };
  keepCloudLanding(first, "auto-1", 1000);
  keepCloudLanding(second, "auto-2", 1100);
  expect(takeCloudLanding(undefined, 2000)).toBeUndefined();
  expect(takeCloudLanding("explicit-cloud", 2000)).toBeUndefined();
  expect(takeCloudLanding("auto-2", 2000)).toEqual(second);
  expect(takeCloudLanding("auto-1", 2000)).toEqual(first);
  expect(takeCloudLanding("auto-1", 2000)).toBeUndefined();
});

test("a stale or legacy prompt-only Cloud landing cannot label a chat", () => {
  scope.localStorage = memoryStorage();
  const landing = { went: "cloud" as const, code: "over_budget" };
  localStorage.setItem("cmux.autoWhere.cloudLanding", JSON.stringify({ ...landing, prompt: "fix the build", at: 0 }));
  expect(takeCloudLanding("fix the build", 1000)).toBeUndefined();
  keepCloudLanding(landing, "expired", 0);
  expect(takeCloudLanding("expired", 31 * 60_000)).toBeUndefined();
  expect(takeCloudLanding("expired", 1000)).toBeUndefined();
});

test("a decided send that does not go clears the decision; one that goes keeps it", async () => {
  let cleared = 0;
  const clear = () => void (cleared += 1);
  whenSendRefused(false, clear);
  expect(cleared).toBe(1);
  whenSendRefused(true, clear);
  whenSendRefused(undefined, clear);
  await whenSendRefused(Promise.resolve(true), clear);
  expect(cleared).toBe(1);
  const refused = Promise.reject(new Error("refused"));
  whenSendRefused(refused, clear);
  await refused.catch(() => undefined);
  await Promise.resolve();
  expect(cleared).toBe(2);
});
