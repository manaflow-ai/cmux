import { expect, test } from "bun:test";
import {
  CLOUD_V2_PREWARM_EVERY_MS,
  CLOUD_V2_PREWARM_RETRY_MS,
  CloudV2Prewarm,
  cloudV2PrewarmValue,
} from "./cloudV2Prewarm";

function rig(on = true) {
  const asks: string[] = [];
  let now = 1_000;
  let fail = false;
  const prewarm = new CloudV2Prewarm(
    {
      on: () => on,
      ask: (value) => {
        asks.push(value);
        return fail ? Promise.reject(new Error("no")) : Promise.resolve({});
      },
    },
    () => now,
  );
  return {
    asks,
    prewarm,
    advance: (ms: number) => (now += ms),
    failing: (next: boolean) => (fail = next),
    setOn: (next: boolean) => (on = next),
  };
}
const settle = () => new Promise((resolve) => setTimeout(resolve, 0));

test("the option's value names the size and the agent, either empty", () => {
  expect(cloudV2PrewarmValue({ size: "md", agent: "claude" })).toBe("md:claude");
  expect(cloudV2PrewarmValue({})).toBe(":");
  expect(cloudV2PrewarmValue({ agent: "codex" })).toBe(":codex");
});

test("typing asks once; more typing does not ask again until the standby is due a renewal", async () => {
  const r = rig();
  r.prewarm.typed("h", { size: "sm", agent: "claude" });
  r.prewarm.typed("he", { size: "sm", agent: "claude" });
  await settle();
  r.prewarm.typed("hel", { size: "sm", agent: "claude" });
  expect(r.asks).toEqual(["sm:claude"]);
  r.advance(CLOUD_V2_PREWARM_EVERY_MS - 1);
  r.prewarm.typed("hell", { size: "sm", agent: "claude" });
  expect(r.asks).toHaveLength(1);
  r.advance(1);
  r.prewarm.typed("hello", { size: "sm", agent: "claude" });
  expect(r.asks).toHaveLength(2);
});

test("an empty draft, or Cloud v2 off, asks nothing", () => {
  const r = rig();
  r.prewarm.typed("   ", { size: "sm" });
  r.setOn(false);
  r.prewarm.typed("hello", { size: "sm" });
  expect(r.asks).toEqual([]);
});

test("another size or agent is another standby", async () => {
  const r = rig();
  r.prewarm.typed("a", { size: "sm", agent: "claude" });
  await settle();
  r.prewarm.typed("ab", { size: "md", agent: "claude" });
  await settle();
  r.prewarm.typed("abc", { size: "md", agent: "codex" });
  expect(r.asks).toEqual(["sm:claude", "md:claude", "md:codex"]);
});

test("an ask that failed is tried again on a later keystroke, not on every one", async () => {
  const r = rig();
  r.failing(true);
  r.prewarm.typed("a", {});
  await settle();
  r.prewarm.typed("ab", {});
  expect(r.asks).toHaveLength(1);
  r.advance(CLOUD_V2_PREWARM_RETRY_MS);
  r.failing(false);
  r.prewarm.typed("abc", {});
  expect(r.asks).toHaveLength(2);
});

test("after a send the next draft asks for its own standby", async () => {
  const r = rig();
  r.prewarm.typed("a", { size: "sm" });
  await settle();
  r.prewarm.sent();
  r.prewarm.typed("b", { size: "sm" });
  expect(r.asks).toHaveLength(2);
});

test("a port that throws is a failed ask, never an error to the typing", () => {
  const prewarm = new CloudV2Prewarm({
    on: () => true,
    ask: () => {
      throw new Error("no client");
    },
  });
  expect(() => prewarm.typed("a", {})).not.toThrow();
});

test("a key in a Cloud draft asks, a key in any other composer does not", async () => {
  const r = rig();
  r.prewarm.drafted("hello", false);
  expect(r.asks).toHaveLength(0);
  r.prewarm.drafted("hello", { size: "sm", agent: "claude" });
  expect(r.asks).toEqual(["sm:claude"]);
  await settle();
  // The same draft heard by both of the composer's callbacks is still one ask.
  r.prewarm.typed("hello", { size: "sm", agent: "claude" });
  expect(r.asks).toHaveLength(1);
});

test("opening a Cloud draft warms immediately before typing, and focusing or typing deduplicates", async () => {
  const r = rig();
  r.prewarm.opened(false);
  r.prewarm.focused(false);
  expect(r.asks).toEqual([]);

  r.prewarm.opened({ size: "sm", agent: "claude" });
  // In flight: focus and typing do not duplicate.
  r.prewarm.focused({ size: "sm", agent: "claude" });
  r.prewarm.typed("1+1", { size: "sm", agent: "claude" });
  expect(r.asks).toEqual(["sm:claude"]);

  await settle();
  // Settled and fresh: still deduplicated across opened, focused, and typed.
  r.prewarm.opened({ size: "sm", agent: "claude" });
  r.prewarm.focused({ size: "sm", agent: "claude" });
  r.prewarm.typed("1+1", { size: "sm", agent: "claude" });
  expect(r.asks).toEqual(["sm:claude"]);

  // Changing size or agent warms the new target immediately.
  r.prewarm.opened({ size: "md", agent: "codex" });
  expect(r.asks).toEqual(["sm:claude", "md:codex"]);

  // After sending, the next opened draft warms its own standby.
  await settle();
  r.prewarm.sent();
  r.prewarm.opened({ size: "md", agent: "codex" });
  expect(r.asks).toEqual(["sm:claude", "md:codex", "md:codex"]);
});

test("a failed opened warm throttles repeated opens, but focusing or typing retries immediately with a fresh gesture", async () => {
  const r = rig();
  r.failing(true);
  r.prewarm.opened({ size: "sm", agent: "claude" });
  await settle();
  // Another passive open within the retry window is throttled.
  r.prewarm.opened({ size: "sm", agent: "claude" });
  expect(r.asks).toHaveLength(1);

  // Clicking the composer escalates past the failed open and retries right away.
  r.prewarm.focused({ size: "sm", agent: "claude" });
  await settle();
  expect(r.asks).toHaveLength(2);
  // Repeated focus failure is throttled.
  r.prewarm.focused({ size: "sm", agent: "claude" });
  expect(r.asks).toHaveLength(2);

  // Typing escalates past the failed focus and succeeds once a gesture is available.
  r.failing(false);
  r.prewarm.typed("1", { size: "sm", agent: "claude" });
  await settle();
  expect(r.asks).toHaveLength(3);
  // Once succeeded, further typing does not ask again.
  r.prewarm.typed("1+1", { size: "sm", agent: "claude" });
  expect(r.asks).toHaveLength(3);
});
