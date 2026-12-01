// A send made while acpmux starts, restarts or reconnects is held and sent once it answers, never
// failed at once (ask-5174ba0b6d, Leo 2026-11-06: "your sends are getting busted intermittently as
// things load"). It waits as long as acpmux is away, a machine reboot included, and goes once it
// answers (Leo, 2026-11-12: "try what? no, it should just automatically do stuff").
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { failedSendText, retryHelps, sendCause } from "../../chat/transcript/sendFailure";
import {
  SEND_RETRY_FIRST_MS,
  heldStartStop,
  sendWaitsForHost,
  sendsHeldForHost,
  untilHostAnswers,
} from "../../chat/transcript/sendWhenReady";
import { settleReact } from "../../../test/support/domTeardown";

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const saved = {
  window: "window" in scope,
  document: "document" in scope,
  values: { window: scope.window, document: scope.document },
};
beforeAll(() => {
  scope.window = dom.window;
  scope.document = dom.window.document;
});
afterAll(async () => {
  await settleReact();
  for (const key of ["window", "document"] as const)
    if (saved[key]) scope[key] = saved.values[key];
    else delete scope[key];
});

const notConnected = () =>
  Object.assign(new Error("The agent connection is not open."), { code: "native.not_connected" });

/// A clock the waits move: `sleep(ms)` advances it at once.
function fakeClock() {
  let at = 0;
  const waits: number[] = [];
  return {
    waits,
    now: () => at,
    sleep: async (ms: number) => {
      waits.push(ms);
      at += ms;
    },
  };
}

test("only a frame that never left the pane goes again", () => {
  expect(sendWaitsForHost({ code: "native.not_connected" })).toBe(true);
  // A frame that reached the app spent its gesture ticket: asking again would only be refused.
  expect(sendWaitsForHost({ code: "native.timed_out" })).toBe(false);
  expect(sendWaitsForHost({ code: "host_unavailable", details: { reconnecting: true } })).toBe(false);
  expect(sendWaitsForHost({ code: "known", data: { retryable: true } })).toBe(false);
  // A send's own refusals are plain errors with no code: never sent again.
  expect(sendWaitsForHost(new Error("agent_session.changed_during_send"))).toBe(false);
  expect(sendWaitsForHost({ code: "agent_session.untrusted" })).toBe(false);
  expect(sendWaitsForHost({ code: "transport.gesture_required" })).toBe(false);
  expect(sendWaitsForHost({ code: "native.not_connected", reason: "message.too_large" })).toBe(false);
  // acpmux took it, or it already shows as a failed row: never from here.
  expect(sendWaitsForHost({ code: "native.not_connected", taken: true })).toBe(false);
  expect(sendWaitsForHost({ code: "native.not_connected", failedRow: "local-1" })).toBe(false);
  expect(sendWaitsForHost(null)).toBe(false);
});

test("a send that fails while the host comes back goes once it answers", async () => {
  const clock = fakeClock();
  let tries = 0;
  let waiting = 0;
  const result = await untilHostAnswers(
    async () => {
      tries += 1;
      if (tries < 4) throw notConnected();
      return "sent";
    },
    { ...clock, waiting: () => (waiting += 1) },
  );
  expect(result).toBe("sent");
  expect(tries).toBe(4);
  expect(waiting).toBe(3);
  expect(clock.waits).toEqual([SEND_RETRY_FIRST_MS, SEND_RETRY_FIRST_MS * 2, SEND_RETRY_FIRST_MS * 4]);
});

test("a send waits out a machine reboot with no deadline, and goes once, when acpmux answers", async () => {
  const clock = fakeClock();
  let tries = 0;
  let sent = 0;
  // Five minutes away: longer than any deadline the pane used to give up at (25 s).
  const back = 5 * 60_000;
  const result = await untilHostAnswers(async () => {
    tries += 1;
    if (clock.now() < back) throw notConnected();
    sent += 1;
    return "sent";
  }, clock);
  expect(result).toBe("sent");
  expect(sent).toBe(1);
  // Backoff doubles to 2 s and stays there: a try every 2 s, never a tight loop.
  expect(Math.max(...clock.waits)).toBe(2_000);
  expect(tries).toBeLessThan(back / 2_000 + 10);
});

test("a given deadline still ends the wait with the last failure", async () => {
  const clock = fakeClock();
  const error = await untilHostAnswers(
    async () => {
      throw notConnected();
    },
    { ...clock, deadlineMs: 25_000 },
  ).catch((caught: unknown) => caught);
  expect((error as { code?: string }).code).toBe("native.not_connected");
  expect(clock.now()).toBeLessThanOrEqual(25_000);
});

test("a failure the host does not clear, or a send no longer wanted, stops at once", async () => {
  const clock = fakeClock();
  let tries = 0;
  await expect(
    untilHostAnswers(async () => {
      tries += 1;
      throw Object.assign(new Error("refused"), { code: "agent_session.refused" });
    }, clock),
  ).rejects.toThrow("refused");
  expect(tries).toBe(1);

  tries = 0;
  let wanted = true;
  await expect(
    untilHostAnswers(
      async () => {
        tries += 1;
        wanted = false;
        throw notConnected();
      },
      { ...clock, stop: () => !wanted },
    ),
  ).rejects.toThrow("not open");
  expect(tries).toBe(1);
});

test("a send that gave up says so calmly, keeps Retry, and never says restart", () => {
  for (const code of ["native.not_connected", "native.timed_out"]) {
    const cause = sendCause({ code });
    expect(cause).toBe("host-away");
    expect(retryHelps(cause)).toBe(true);
    const text = failedSendText({ code, message: "The agent connection is not open." }, false);
    expect(text).not.toMatch(/restart/i);
    expect(text).not.toContain("connection is not open");
  }
});

test("the composer's held count rises and falls with each held send", () => {
  const seen: boolean[] = [];
  const unsubscribe = sendsHeldForHost.subscribe(() => seen.push(sendsHeldForHost.get()));
  const first = sendsHeldForHost.hold();
  const second = sendsHeldForHost.hold();
  expect(sendsHeldForHost.get()).toBe(true);
  first();
  first();
  expect(sendsHeldForHost.get()).toBe(true);
  second();
  expect(sendsHeldForHost.get()).toBe(false);
  expect(seen).toEqual([true, false]);
  unsubscribe();
});

test("a held start stops once another chat is selected, so the prompt never goes there", async () => {
  const client = { isClosed: false, trustGeneration: 3, selectedSession: undefined as string | undefined };
  const clock = fakeClock();
  let starts = 0;
  const error = await untilHostAnswers(
    async () => {
      starts += 1;
      // The person picks another chat while the start waits for acpmux.
      client.trustGeneration = 4;
      client.selectedSession = "other-chat";
      throw notConnected();
    },
    { ...clock, stop: heldStartStop(client) },
  ).catch((caught: unknown) => caught);
  expect(starts).toBe(1);
  expect((error as { code?: string }).code).toBe("native.not_connected");

  const closed = { isClosed: false, trustGeneration: 1, selectedSession: "chat" };
  const stop = heldStartStop(closed);
  expect(stop()).toBe(false);
  closed.isClosed = true;
  expect(stop()).toBe(true);
});

test("a wait whose timer fires past the deadline starts no further try", async () => {
  let at = 0;
  let tries = 0;
  const error = await untilHostAnswers(
    async () => {
      tries += 1;
      throw notConnected();
    },
    {
      now: () => at,
      deadlineMs: 25_000,
      // The Mac slept through the first wait.
      sleep: async () => {
        at += 60_000;
      },
    },
  ).catch((caught: unknown) => caught);
  expect(tries).toBe(1);
  expect((error as { code?: string }).code).toBe("native.not_connected");
});

// Leo, 2026-11-24: "it should just fix itself automtically". Which failed sends go again by
// themselves (the way there failed) and which say why in one line (the same refusal would come back).
test("a send whose way there failed goes again by itself; a refusal that would repeat does not", async () => {
  const { sendRetriesItself } = await import("../../chat/transcript/sendFailure");
  for (const fields of [
    { code: "timeout" },
    { code: "native.not_connected" },
    { code: "native.timed_out" },
    { code: "transport.closed" },
    { error: "WebSocket is not open: readyState 3 (CLOSED)" },
    { code: "-32000", reason: "provider.overloaded" },
    { code: "rate_limit_exceeded" },
    // acpmux's own answer bound ran out while it prepared the prompt (rpc.rs `deadline_exceeded`).
    { code: "-32000", reason: "deadline_exceeded", error: "agent_messages::person_prompt did not finish within 4.9s" },
  ])
    expect(sendRetriesItself(fields), JSON.stringify(fields)).toBe(true);
  for (const fields of [
    { reason: "trust.pending" },
    { reason: "trust.untrusted" },
    { reason: "message.too_large" },
    { code: "transport.intent_invalid" },
    { code: "transport.gesture_required" },
    { code: "-32000", reason: "agent.refused", error: "the agent refused this prompt" },
    undefined,
  ])
    expect(sendRetriesItself(fields), JSON.stringify(fields)).toBe(false);
});
