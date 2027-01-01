import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import {
  CLOUD_START_DEADLINE_MS,
  PEER_START_DEADLINE_MS,
  type StartTimers,
  onStartDeadline,
  startDeadlineMs,
  madeForOneRequest,
  trustAnswerable,
} from "./peerStartDeadline";

// The bug: a new chat for another machine with no folder picked showed its spinner without end. The
// machine made a folder for the chat, asked whether it was trusted, and the page waited for an answer
// that could not let the chat start (each retry made another folder).

/// Timers a test fires by hand.
function hand(): StartTimers & { fire: () => void; armed: () => number; waits: number[] } {
  const runs = new Map<number, () => void>();
  const waits: number[] = [];
  let next = 0;
  return {
    waits,
    set: (run, ms) => {
      waits.push(ms);
      runs.set(++next, run);
      return next;
    },
    clear: (timer) => void runs.delete(timer as number),
    fire: () => {
      const all = [...runs.values()];
      runs.clear();
      for (const run of all) run();
    },
    armed: () => runs.size,
  };
}

/// The folder a machine makes for one chat that names neither a folder nor itself.
const made = "/home/dev/chats/session-0123456789abcdef0123456789abcdef";

test("a Trust answer settles a start here or in a folder the person named", () => {
  expect(trustAnswerable(undefined, undefined, made)).toBe(true);
  expect(trustAnswerable(undefined, "/work/app", "/work/app")).toBe(true);
  expect(trustAnswerable("build-box", "/work/app", "/work/app")).toBe(true);
});

test("no Trust answer settles a start on another machine about a folder made for that one request", () => {
  expect(trustAnswerable("build-box", undefined, made)).toBe(false);
  expect(trustAnswerable("build-box", "", `${made}/`)).toBe(false);
});

test("a Trust answer settles a start on another machine with no folder about a folder the machine keeps", () => {
  expect(trustAnswerable("build-box", undefined, "/work/app")).toBe(true);
  expect(trustAnswerable("build-box", undefined, undefined)).toBe(true);
});

test("only acpmux's own name for an unnamed chat is a folder made for one request", () => {
  expect(madeForOneRequest(made)).toBe(true);
  expect(madeForOneRequest("/tmp/peer/session-0123456789abcdef0123456789abcdef")).toBe(true);
  expect(madeForOneRequest("/home/dev/chats/session-notes")).toBe(false);
  expect(madeForOneRequest("/home/dev/chats/device-0123456789abcdef0123456789abcdef")).toBe(false);
  expect(madeForOneRequest(`${made}/src`)).toBe(false);
  expect(madeForOneRequest(undefined)).toBe(false);
});

test("only a start on another machine has a deadline, a Cloud machine a longer one", () => {
  expect(startDeadlineMs(undefined, false)).toBeUndefined();
  expect(startDeadlineMs("build-box", false)).toBe(PEER_START_DEADLINE_MS);
  expect(startDeadlineMs("cloud-1", true)).toBe(CLOUD_START_DEADLINE_MS);
  expect(CLOUD_START_DEADLINE_MS).toBeGreaterThan(PEER_START_DEADLINE_MS);
});

test("a machine that never answers ends the start at the deadline, once", () => {
  const timers = hand();
  let late = 0;
  onStartDeadline(new Promise(() => undefined), 120_000, () => late++, timers);
  expect(timers.waits).toEqual([120_000]);
  expect(late).toBe(0);
  timers.fire();
  timers.fire();
  expect(late).toBe(1);
});

test("an answer in time disarms the deadline: a chat, or a refusal", async () => {
  for (const request of [Promise.resolve("chat-1"), Promise.reject(new Error("refused"))]) {
    const timers = hand();
    let late = 0;
    onStartDeadline(request, 120_000, () => late++, timers);
    await request.catch(() => undefined);
    await Promise.resolve();
    expect(timers.armed()).toBe(0);
    timers.fire();
    expect(late).toBe(0);
  }
});

test("a start with no deadline arms nothing", () => {
  const timers = hand();
  onStartDeadline(new Promise(() => undefined), undefined, () => undefined, timers);
  expect(timers.waits).toEqual([]);
});

// The wait itself (direct.ts `create`) needs the whole client; these read that it uses both.
const direct = readFileSync(new URL("./direct.ts", import.meta.url), "utf8");

test("New Tab's start stays pending only for a Trust question an answer can settle", () => {
  expect(direct).toContain(
    "if (isTrustRefusal(error) && trustAnswerable(peer, cwd, trustRefusal(error)?.cwd)) return;",
  );
  // Before: every trust refusal kept the start pending.
  expect(direct).not.toMatch(/if \(!isTrustRefusal\(error\)\) finish\(undefined, error\);/);
});

test("New Tab's start on another machine is timed, and a late answer is fenced", () => {
  expect(direct).toContain("onStartDeadline(request, startDeadlineMs(peer, Boolean(cloudRegistryId)), () => {");
  expect(direct).toMatch(
    /Boolean\(cloudRegistryId\)\), \(\) => \{\s*if \(settled\) return;\s*this\.cancelTrustRefusals\(\);/,
  );
});
