import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { afterNextPaint } from "../src/agent-session/acpmux/afterNextPaint";
import { setChipHost } from "../src/agent-session/acpmux/chips/host";
import { cloudStartBegun, cloudStartPushed } from "../src/agent-session/acpmux/cloudStartProgress";
import { typesetTeX, type KaTeX } from "../src/agent-session/acpmux/conversation/mathModel";
import { endFinishMoment, startFinishMoment } from "../src/agent-session/acpmux/finish/finishMoments";
import { browserLanesEnv, createLanes } from "../src/agent-session/acpmux/schedule/lanes";
import { refreshChanges, resetChangesStatuses } from "../src/agent-session/acpmux/session-info/changesStatus";
import { fold } from "../src/icon-picker/emojiData";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";

const scope = globalThis as Record<string, unknown>;
const origDocument = scope.document;
const origWindow = scope.window;
const origRaf = scope.requestAnimationFrame;
const origCancelRaf = scope.cancelAnimationFrame;

function installDom(): JSDOM {
  const dom = new JSDOM("<!doctype html><html><body></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  scope.window = dom.window;
  scope.document = dom.window.document;
  return dom;
}

afterEach(() => {
  endFinishMoment();
  resetChangesStatuses();
  setChipHost(undefined);
  if (origDocument === undefined) delete scope.document;
  else scope.document = origDocument;
  if (origWindow === undefined) delete scope.window;
  else scope.window = origWindow;
  if (origRaf === undefined) delete scope.requestAnimationFrame;
  else scope.requestAnimationFrame = origRaf;
  if (origCancelRaf === undefined) delete scope.cancelAnimationFrame;
  else scope.cancelAnimationFrame = origCancelRaf;
});

describe("schedule/lanes browserLanesEnv parked-tab awareness", () => {
  test("treats data-cmux-page-hidden as hidden, flushes durable idle work on park, and resumes on unpark", async () => {
    const dom = installDom();
    const win = dom.window as unknown as Window;
    const frames: (() => void)[] = [];
    win.requestAnimationFrame = ((cb: FrameRequestCallback) => {
      frames.push(() => cb(0));
      return frames.length;
    }) as typeof win.requestAnimationFrame;

    const env = browserLanesEnv(win);
    expect(env.hidden()).toBe(false);

    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
    expect(env.hidden()).toBe(true);

    const lanes = createLanes(env);
    let frameRuns = 0;
    let durableRuns = 0;

    lanes.frame("paint", () => {
      frameRuns += 1;
    });
    expect(frames.length).toBe(0);

    // Unpark: frame lane schedules immediately and runs on the next frame.
    dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    await Promise.resolve();
    expect(env.hidden()).toBe(false);
    expect(frames.length).toBe(1);
    frames.shift()!();
    expect(frameRuns).toBe(1);

    // Queue durable idle work, then park: durable work flushes synchronously on park.
    lanes.idle(
      "draft",
      () => {
        durableRuns += 1;
      },
      { durable: true },
    );
    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
    await Promise.resolve();
    expect(durableRuns).toBe(1);

    lanes.dispose();
  });
});

describe("parked-tab guards for finishMoments, changesStatus, and afterNextPaint", () => {
  test("startFinishMoment suppresses moments while data-cmux-page-hidden is set", () => {
    const dom = installDom();
    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
    expect(startFinishMoment({ kind: "turn", session: "s1", turnStartedAt: 1 })).toBe(false);

    dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    expect(startFinishMoment({ kind: "turn", session: "s1", turnStartedAt: 1 })).toBe(true);
    endFinishMoment();
  });

  test("refreshChanges skips host link.inspect IPC while parked", async () => {
    const dom = installDom();
    const calls: string[] = [];
    setChipHost(async (method) => {
      calls.push(method);
      return {};
    });

    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
    refreshChanges(["https://github.com/org/repo/pull/1"], 1_000);
    await Promise.resolve();
    expect(calls).toEqual([]);

    dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    refreshChanges(["https://github.com/org/repo/pull/1"], 1_000);
    await Promise.resolve();
    expect(calls).toEqual(["link.inspect"]);
  });

  test("afterNextPaint skips requestAnimationFrame when data-cmux-page-hidden is set", () => {
    const dom = installDom();
    let rafCalls = 0;
    scope.requestAnimationFrame = () => {
      rafCalls += 1;
      return rafCalls;
    };
    scope.cancelAnimationFrame = () => {};

    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
    const cancelParked = afterNextPaint(() => {});
    expect(rafCalls).toBe(0);
    cancelParked();

    dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    const cancelShown = afterNextPaint(() => {});
    expect(rafCalls).toBe(1);
    cancelShown();
  });
});

describe("LRU hit promotion and zero-JSON cloudStartMark", () => {
  test("typesetTeX promotes cache hits to MRU so hot formulas survive eviction", () => {
    const rendered: string[] = [];
    const fakeKatex = {
      renderToString(tex: string) {
        rendered.push(tex);
        return `<span>${tex}</span>`;
      },
    } as unknown as KaTeX;

    // Fill cache to capacity (500) with unique expressions.
    const prefix = `lru-${Math.random().toString(36).slice(2)}-`;
    for (let i = 0; i < 500; i += 1) {
      typesetTeX(fakeKatex, `${prefix}${i}`, false);
    }
    expect(rendered.length).toBe(500);

    // Touch entry 0 so it becomes MRU; entry 1 is now the oldest.
    expect(typesetTeX(fakeKatex, `${prefix}0`, false)).toBe(`<span>${prefix}0</span>`);
    expect(rendered.length).toBe(500);

    // Insert 1 new entry to evict the oldest (entry 1), keeping entry 0 hot.
    typesetTeX(fakeKatex, `${prefix}500`, false);
    expect(rendered.length).toBe(501);

    // Entry 0 must still be a cache hit (no extra renderToString call).
    expect(typesetTeX(fakeKatex, `${prefix}0`, false)).toBe(`<span>${prefix}0</span>`);
    expect(rendered.length).toBe(501);

    // Entry 1 was evicted, so reading it renders again.
    expect(typesetTeX(fakeKatex, `${prefix}1`, false)).toBe(`<span>${prefix}1</span>`);
    expect(rendered.length).toBe(502);
  });

  test("fold promotes cache hits and preserves kana/width normalization", () => {
    expect(fold("カタカナ")).toBe("かたかな");
    expect(fold("ＡＢＣ")).toBe("abc");
    expect(fold("カタカナ")).toBe("かたかな");
  });

  test("cloudStartPushed advances timestamp on mark change and preserves it on no-op push", () => {
    const start = cloudStartBegun(
      "key-1",
      "task",
      "/repo",
      undefined,
      undefined,
      undefined,
      undefined,
      undefined,
      undefined,
      100,
    );
    const first = cloudStartPushed(start, { key: "key-1", step: "machine" }, 200);
    expect(first?.advancedAt).toBe(200);
    const same = cloudStartPushed(first, { key: "key-1", step: "machine" }, 250);
    expect(same?.advancedAt).toBe(200);

    const moved = cloudStartPushed(same, { key: "key-1", step: "folder" }, 300);
    expect(moved?.advancedAt).toBe(300);

    const cloneProgressed = cloudStartPushed(
      moved,
      { key: "key-1", step: "folder", clone: { state: "running", phase: "receiving", progress: { filesDone: 4 } } },
      400,
    );
    expect(cloneProgressed?.advancedAt).toBe(400);

    const cloneUnchanged = cloudStartPushed(
      cloneProgressed,
      { key: "key-1", step: "folder", clone: { state: "running", phase: "receiving", progress: { filesDone: 4 } } },
      500,
    );
    expect(cloneUnchanged?.advancedAt).toBe(400);
  });
});
