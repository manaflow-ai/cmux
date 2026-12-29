// l10n-allow-file: unit test fixtures for hidden-tab guards in attachments, cloud/store, and diff-stream.
import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { installFileDropLifecycle } from "../src/agent-session/acpmux/attachments";
import { nextFrameOrSoon } from "../src/pages/cloud/store";
import { yieldToNextFrame } from "../src/diff-stream";
import { teardownDom } from "./support/domTeardown";

const cleanups: (() => void | Promise<void>)[] = [];
afterEach(async () => {
  while (cleanups.length) {
    await cleanups.pop()?.();
  }
});

function setupDom(initialHidden = false) {
  const dom = new JSDOM('<!doctype html><div id="root"></div>', {
    url: "https://cmux.test/",
    pretendToBeVisual: true,
  });
  const win = dom.window;
  const doc = win.document;

  let hidden = initialHidden;
  Object.defineProperty(doc, "hidden", {
    configurable: true,
    get: () => hidden,
  });
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });
  doc.hasFocus = () => !hidden;

  const rafMap = new Map<number, FrameRequestCallback>();
  let nextRafId = 1;
  let rafScheduled = 0;
  const raf = (cb: FrameRequestCallback) => {
    const id = nextRafId++;
    rafScheduled += 1;
    rafMap.set(id, cb);
    return id;
  };
  const caf = (id: number) => {
    rafMap.delete(id);
  };
  Object.assign(win, {
    requestAnimationFrame: raf,
    cancelAnimationFrame: caf,
  });

  const scope = globalThis as Record<string, unknown>;
  const keys = [
    "window",
    "document",
    "navigator",
    "HTMLElement",
    "Element",
    "Node",
    "requestAnimationFrame",
    "cancelAnimationFrame",
  ] as const;
  const saved = keys.map((k) => [k, k in scope, scope[k]] as const);

  Object.assign(scope, {
    window: win,
    document: doc,
    navigator: win.navigator,
    HTMLElement: win.HTMLElement,
    Element: win.Element,
    Node: win.Node,
    requestAnimationFrame: raf,
    cancelAnimationFrame: caf,
  });

  cleanups.push(async () => {
    await teardownDom(saved, { window: win });
  });

  const setHidden = (next: boolean) => {
    hidden = next;
    doc.dispatchEvent(new win.Event("visibilitychange"));
  };

  return {
    dom,
    win,
    doc,
    setHidden,
    getRafScheduled: () => rafScheduled,
    getPendingRafCount: () => rafMap.size,
  };
}

function makeFileDragEvent(win: Window & typeof globalThis, type: string): DragEvent {
  const event = new win.Event(type, { bubbles: true, cancelable: true }) as DragEvent;
  Object.defineProperty(event, "dataTransfer", {
    value: { types: ["Files"], files: [] },
  });
  return event;
}

describe("Wave 50: hidden-tab guards in attachments, cloud/store, and diff-stream", () => {
  test("installFileDropLifecycle ignores hidden file drags and immediately resets active drag & interval on hide", () => {
    const env = setupDom(true);
    let intervalCount = 0;
    let clearedCount = 0;
    const origSetInterval = env.win.setInterval.bind(env.win);
    const origClearInterval = env.win.clearInterval.bind(env.win);
    env.win.setInterval = ((fn: TimerHandler, ms?: number) => {
      intervalCount += 1;
      return origSetInterval(fn, ms);
    }) as typeof env.win.setInterval;
    env.win.clearInterval = ((id?: number) => {
      clearedCount += 1;
      origClearInterval(id);
    }) as typeof env.win.clearInterval;

    const states: boolean[] = [];
    const uninstall = installFileDropLifecycle(
      () => {},
      (active) => states.push(active),
      env.doc,
      env.win as unknown as Window,
    );
    cleanups.push(uninstall);

    // Dragenter while hidden must not activate the overlay or start a stale-drag interval.
    env.doc.dispatchEvent(makeFileDragEvent(env.win as unknown as Window & typeof globalThis, "dragenter"));
    expect(states).toEqual([]);
    expect(intervalCount).toBe(0);

    // Dragenter while visible starts the interval; hiding resets immediately via visibilitychange.
    env.setHidden(false);
    env.doc.dispatchEvent(makeFileDragEvent(env.win as unknown as Window & typeof globalThis, "dragenter"));
    expect(states).toEqual([true]);
    expect(intervalCount).toBe(1);
    expect(clearedCount).toBe(0);

    env.setHidden(true);
    expect(states).toEqual([true, false]);
    expect(clearedCount).toBe(1);
  });

  test("nextFrameOrSoon skips suspended rAF when hidden and settles immediately on visibility hide", async () => {
    const env = setupDom(true);

    // When already hidden, nextFrameOrSoon schedules zero rAFs and settles via immediate timer.
    let hiddenFired!: () => void;
    const hiddenDone = new Promise<void>((resolve) => {
      hiddenFired = resolve;
    });
    const cancelHidden = nextFrameOrSoon(() => hiddenFired());
    cleanups.push(cancelHidden);
    expect(env.getRafScheduled()).toBe(0);
    await hiddenDone;

    // When visible, hiding before the frame runs cancels the suspended rAF and settles immediately.
    env.setHidden(false);
    let hideSettled = false;
    const cancelVisible = nextFrameOrSoon(() => {
      hideSettled = true;
    });
    cleanups.push(cancelVisible);
    expect(env.getPendingRafCount()).toBe(1);

    env.setHidden(true);
    expect(env.getPendingRafCount()).toBe(0);
    expect(hideSettled).toBe(true);
  });

  test("yieldToNextFrame skips suspended rAF when hidden and cancels rAF immediately on visibility hide", async () => {
    const env = setupDom(true);

    // When hidden, yieldToNextFrame resolves via task yield with zero rAFs queued.
    await yieldToNextFrame();
    expect(env.getRafScheduled()).toBe(0);

    // When visible, hiding mid-yield cancels the pending rAF and resolves immediately without waiting 50ms.
    env.setHidden(false);
    let settled = false;
    const pending = yieldToNextFrame().then(() => {
      settled = true;
    });
    expect(env.getPendingRafCount()).toBe(1);

    env.setHidden(true);
    await pending;
    expect(env.getPendingRafCount()).toBe(0);
    expect(settled).toBe(true);
  });
});
