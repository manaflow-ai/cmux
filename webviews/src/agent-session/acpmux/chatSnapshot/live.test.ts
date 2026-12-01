// The chat's quiet snapshot write (live.ts watchChatSnapshot) wakes the page once when it has gone quiet, never
// to find it changed and arm again (CMUX-571, idle wakeups: bench/chat-switch.bench.ts idle_wakeups).
import { afterEach, expect, spyOn, test } from "bun:test";
import { JSDOM } from "jsdom";
import { RIDE_SLACK_MS, slackTimersFor } from "../../../pages/shared/slackTimers";
import { chatSnapshotReport, noteChatTheme, watchChatSnapshot } from "./live";
import { TRANSCRIPT_ROWS_RELEASED_ATTRIBUTE } from "./shared";

let clock = 0;
const now = spyOn(performance, "now").mockImplementation(() => clock);
afterEach(() => now.mockClear());

/// A page whose timers run only when the test says, each counted when it runs.
function page() {
  const win = new JSDOM('<!doctype html><body><div id="root"><p>Reply 1</p></div></body>', {
    url: "http://localhost/",
  }).window as unknown as Window & typeof globalThis;
  const timers = new Map<number, { run: () => void; at: number }>();
  let next = 0;
  let fired = 0;
  win.setTimeout = ((run: () => void, ms = 0) => {
    next += 1;
    timers.set(next, { run, at: clock + ms });
    return next;
  }) as typeof win.setTimeout;
  win.clearTimeout = ((id: number) => void timers.delete(id)) as typeof win.clearTimeout;
  /// Moves the clock to `to`, running each timer due by then, in order.
  const advance = (to: number) => {
    for (;;) {
      const due = [...timers.entries()].filter(([, t]) => t.at <= to).sort((a, b) => a[1].at - b[1].at)[0];
      if (!due) break;
      timers.delete(due[0]);
      clock = due[1].at;
      fired += 1;
      due[1].run();
    }
    clock = to;
  };
  return { win, advance, fired: () => fired, armed: () => timers.size };
}

test("a change while the write waits moves its timer: one wakeup, then the write", async () => {
  noteChatTheme("light");
  clock = 0;
  const { win, advance, fired, armed } = page();
  const writes: Record<string, unknown>[] = [];
  const stop = watchChatSnapshot(
    "chat",
    async (params) => {
      writes.push(params);
      return { kept: true };
    },
    win.document,
  );
  // The chat changes 1 s in (a switch's late rows), before the 1.5 s quiet ran out.
  advance(1000);
  win.document.getElementById("root")!.append(win.document.createElement("p"));
  // The observer's callback runs at the next microtask checkpoint.
  await new Promise<void>((resolve) => queueMicrotask(resolve));
  await new Promise<void>((resolve) => queueMicrotask(resolve));
  advance(10_000);
  expect(writes).toHaveLength(1);
  expect(fired()).toBe(1);
  // At rest after the write: no timer is armed.
  expect(armed()).toBe(0);
  stop();
});

// A switch's rows land on a page that already rests in a burst of batches (rows, minimap, older-rows marks,
// ~90 ms). The burst writes once, at the idle moment after its last batch, and arms no timer. Before, its first
// three batches each spent one of the three idle writes per gap and the last fell to the timer, which woke the
// rest alone 3.75 s in (bench/chat-switch.bench.ts idle_wakeups, FIXTURE=god, read_ahead arm).
test("a burst of changes on a resting page writes once, at the idle moment after it, with no timer", async () => {
  noteChatTheme("light");
  clock = 0;
  const { win, advance, fired, armed } = page();
  const idles: (() => void)[] = [];
  (win as unknown as { requestIdleCallback: (run: () => void) => number }).requestIdleCallback = (run) =>
    idles.push(run);
  const writes: Record<string, unknown>[] = [];
  const stop = watchChatSnapshot(
    "chat",
    async (params) => {
      writes.push(params);
      return { kept: true };
    },
    win.document,
  );
  // The beat that rests the page writes the first copy (its quiet write rides the rest).
  slackTimersFor(win).rest();
  expect(writes).toHaveLength(1);
  const flush = async () => {
    await new Promise<void>((resolve) => queueMicrotask(resolve));
    await new Promise<void>((resolve) => queueMicrotask(resolve));
  };
  // Four batches 20 ms apart, an idle moment between each (the page idles between the host's messages).
  for (let batch = 0; batch < 4; batch += 1) {
    advance(clock + 20);
    win.document.getElementById("root")!.append(win.document.createElement("p"));
    await flush();
    advance(clock + 5);
    for (const run of idles.splice(0)) run();
  }
  expect(writes).toHaveLength(1);
  // The idle moments after the last batch ask again until it kept still 150 ms, then write.
  for (let moment = 0; moment < 4; moment += 1) {
    advance(clock + 50);
    for (const run of idles.splice(0)) run();
  }
  expect(writes).toHaveLength(2);
  expect(idles).toHaveLength(0);
  expect(armed()).toBe(0);
  advance(clock + 10_000);
  expect(fired()).toBe(0);
  expect(writes).toHaveLength(2);
  stop();
  slackTimersFor(win).wake();
});

// The chat's copy is written again after a resize that changed no markup: a copy is drawn only at
// the size it was written at (shared.ts `fitsDocument`), so a pane resized after the last write left
// a copy the next launch refused, and the chat opened from nothing (relaunch-shift bench, "size
// 868x712, drawn at 528x512"; Leo, 2026-11-14: "too much render shift when the thing restarts").
test("a resize with no markup change writes the copy again once it rests, inside the write gap", () => {
  noteChatTheme("light");
  clock = 0;
  const { win, advance } = page();
  const writes: Record<string, unknown>[] = [];
  const stop = watchChatSnapshot(
    "chat",
    async (params) => {
      writes.push(params);
      return { kept: true };
    },
    win.document,
  );
  // The first write, once the page has been quiet (up to a heartbeat late: it rides the page's
  // shared timer, slackTimers.ts).
  advance(1_500 + RIDE_SLACK_MS);
  expect(writes).toHaveLength(1);
  // Nothing changed: no write past the gap.
  advance(4_000);
  expect(writes).toHaveLength(1);
  // A drag's resizes: one write, once they rest, though the write gap (10 s) has not passed.
  win.dispatchEvent(new win.Event("resize"));
  advance(4_100);
  win.dispatchEvent(new win.Event("resize"));
  advance(4_300);
  expect(writes).toHaveLength(1);
  advance(4_700);
  expect(writes).toHaveLength(2);
  stop();
  win.dispatchEvent(new win.Event("resize"));
  advance(6_000);
  expect(writes).toHaveLength(2);
});

/// Hides the page (or shows it again), as a switch away (and back) does.
function setVisibility(win: Window & typeof globalThis, state: "hidden" | "visible") {
  Object.defineProperty(win.document, "visibilityState", { configurable: true, get: () => state });
  win.document.dispatchEvent(new win.Event("visibilitychange"));
}

const settle = async () => {
  for (let i = 0; i < 3; i++) await new Promise<void>((resolve) => queueMicrotask(resolve));
};

// Leo, 2026-11-30: "when i click around on different workspaces there's just a massive queue of lag". Each hide
// captured the whole transcript (layout of every element and a deep clone), so a click storm over long chats, and
// CEF's hidden/visible flaps, paid it per pass with nothing new to keep.
test("a hide whose copy is already kept captures nothing; a change, a resize or a theme writes again", async () => {
  noteChatTheme("light");
  clock = 0;
  const { win, advance } = page();
  const writes: Record<string, unknown>[] = [];
  const stop = watchChatSnapshot(
    "chat",
    async (params) => {
      writes.push(params);
      return { kept: true };
    },
    win.document,
  );
  setVisibility(win, "hidden");
  expect(writes).toHaveLength(1);
  await settle();
  // Away and back ten times with nothing changed: no capture.
  for (let i = 0; i < 10; i++) {
    setVisibility(win, "visible");
    setVisibility(win, "hidden");
  }
  expect(writes).toHaveLength(1);
  expect(chatSnapshotReport()).toMatchObject({ writes: { skipped: 10 } });
  // A change not yet delivered to the observer still counts.
  setVisibility(win, "visible");
  win.document.getElementById("root")!.append(win.document.createElement("p"));
  setVisibility(win, "hidden");
  expect(writes).toHaveLength(2);
  await settle();
  // Another theme: the kept copy was drawn under the old one.
  noteChatTheme("dark");
  setVisibility(win, "visible");
  setVisibility(win, "hidden");
  expect(writes).toHaveLength(3);
  await settle();
  // Another size.
  Object.defineProperty(win, "innerWidth", { configurable: true, value: 300 });
  setVisibility(win, "visible");
  setVisibility(win, "hidden");
  expect(writes).toHaveLength(4);
  advance(1_000);
  stop();
});

test("a refused copy is written again at the next hide", async () => {
  noteChatTheme("light");
  clock = 0;
  const { win } = page();
  const writes: Record<string, unknown>[] = [];
  const stop = watchChatSnapshot(
    "chat",
    async (params) => {
      writes.push(params);
      return { kept: false };
    },
    win.document,
  );
  setVisibility(win, "hidden");
  await settle();
  setVisibility(win, "visible");
  setVisibility(win, "hidden");
  expect(writes).toHaveLength(2);
  stop();
});

test("a transcript a hidden page let go of writes no copy; the rows drawn again do", () => {
  noteChatTheme("light");
  clock = 0;
  const { win, advance } = page();
  const writes: Record<string, unknown>[] = [];
  const scroller = win.document.createElement("div");
  win.document.getElementById("root")!.append(scroller);
  // Released (VirtualTranscript.tsx HIDDEN RELEASE): the copy written as the page hid stays the one kept.
  scroller.setAttribute(TRANSCRIPT_ROWS_RELEASED_ATTRIBUTE, "");
  const stop = watchChatSnapshot(
    "chat",
    async (params) => {
      writes.push(params);
      return { kept: true };
    },
    win.document,
  );
  advance(1_500 + RIDE_SLACK_MS);
  win.dispatchEvent(new win.Event("resize"));
  advance(3_000);
  expect(writes).toHaveLength(0);
  // Shown again with its rows: the next quiet write comes.
  scroller.removeAttribute(TRANSCRIPT_ROWS_RELEASED_ATTRIBUTE);
  win.dispatchEvent(new win.Event("resize"));
  advance(4_000);
  expect(writes).toHaveLength(1);
  stop();
});
