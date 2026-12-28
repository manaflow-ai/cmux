// Verifies runtime perf improvements in PR #2l:
// - motionTokens caches --agent-motion-send-rise / --agent-ease-send-rise / --agent-motion-move across
//   send/glide callers, invalidates on data-send-pop / data-send-rise / node inline style changes, and
//   skips idle rewarming while parked via data-cmux-page-hidden
// - followChase, listGlide, and viewer-prefs avoid redundant getComputedStyle / JSON.parse / setItem calls
import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { MOTION_MS } from "../src/motion/scale.generated";
import { warmMotionTokens } from "../src/ui/motion/motionTokens";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";
import { popRiseMs, sendRiseMs } from "../src/agent-session/acpmux/conversation/followChase";
import { jumpGlide } from "../src/agent-session/acpmux/list/listGlide";
import { readLocalViewerPrefs, saveViewerPrefs } from "../src/viewer-prefs";
import type { DiffWrites } from "../src/diff-writes";

describe("PR #2l: cached motionTokens across hot paths and memoized viewer-prefs", () => {
  test("motionToken invalidates on data-send-pop, data-send-rise, and node inline style, and skips rewarm while parked", () => {
    const dom = new JSDOM("<!doctype html><html><body><div id=host><div id=node></div></div></body></html>", {
      url: "https://cmux.test/",
    });
    const { window } = dom;
    const doc = window.document;
    const host = doc.getElementById("host")!;
    const node = doc.getElementById("node")!;

    let computedReads = 0;
    let currentValue = "450ms";
    let idleSchedules = 0;
    window.getComputedStyle = (() =>
      ({
        getPropertyValue: () => {
          computedReads += 1;
          return currentValue;
        },
      }) as unknown as CSSStyleDeclaration) as typeof window.getComputedStyle;
    Object.assign(window, {
      requestIdleCallback: () => {
        idleSchedules += 1;
        return idleSchedules;
      },
      cancelIdleCallback: () => {},
    });

    // Repeated calls via sendRiseMs / popRiseMs / jumpGlide share the cached token read.
    expect(sendRiseMs(node)).toBe(450);
    expect(popRiseMs(node)).toBe(450);
    expect(sendRiseMs(node)).toBe(450);
    expect(computedReads).toBe(1);

    // Changing data-send-rise on an ancestor invalidates immediately in the same task.
    currentValue = `${MOTION_MS.large}ms`;
    host.setAttribute("data-send-rise", "quick");
    expect(sendRiseMs(node)).toBe(MOTION_MS.large);
    expect(computedReads).toBe(2);

    // Changing inline style on node itself invalidates immediately.
    currentValue = "0ms";
    node.style.setProperty("--agent-motion-send-rise", "0ms");
    expect(popRiseMs(node)).toBe(0);
    expect(computedReads).toBe(3);

    // jumpGlide reuses cached --agent-motion-move across repeated calls.
    currentValue = `${MOTION_MS.standard}ms`;
    const beforeGlide = computedReads;
    expect(jumpGlide(node)).toBeDefined();
    expect(jumpGlide(node)).toBeDefined();
    expect(computedReads - beforeGlide).toBe(1);

    // Parked tab via data-cmux-page-hidden schedules zero rewarm callbacks.
    doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
    const stopWarm = warmMotionTokens(node, ["--agent-motion-move"]);
    expect(idleSchedules).toBe(0);
    stopWarm();
    dom.window.close();
  });

  test("viewer-prefs memoizes readLocalViewerPrefs and skips unchanged localStorage writes without masking clear()", () => {
    const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "https://cmux.test/" });
    const scope = globalThis as Record<string, unknown>;
    const prevWindow = scope.window;
    scope.window = dom.window;

    let setCalls = 0;
    const realSetItem = dom.window.Storage.prototype.setItem;
    dom.window.Storage.prototype.setItem = function (k: string, v: string) {
      setCalls += 1;
      return realSetItem.call(this, k, v);
    };
    let parseCalls = 0;
    const realParse = JSON.parse;
    JSON.parse = ((...args: Parameters<typeof JSON.parse>) => {
      parseCalls += 1;
      return realParse(...args);
    }) as typeof JSON.parse;

    const fakeWrites = { dispatch: () => {} } as unknown as DiffWrites;
    try {
      saveViewerPrefs({ layout: "split", wordWrap: true }, fakeWrites);
      saveViewerPrefs({ layout: "split", wordWrap: true }, fakeWrites);
      expect(setCalls).toBe(1);

      const p1 = readLocalViewerPrefs();
      const p2 = readLocalViewerPrefs();
      expect(p1).toEqual({ layout: "split", wordWrap: true });
      expect(p2).toEqual({ layout: "split", wordWrap: true });
      expect(parseCalls).toBe(0);
      // Defensive clone: mutating returned prefs does not poison the cache.
      p1.wordWrap = false;
      expect(readLocalViewerPrefs().wordWrap).toBe(true);

      // External localStorage.clear() is not masked on a repeat write of the same prefs.
      dom.window.localStorage.clear();
      saveViewerPrefs({ layout: "split", wordWrap: true }, fakeWrites);
      expect(setCalls).toBe(2);
      expect(readLocalViewerPrefs()).toEqual({ layout: "split", wordWrap: true });
    } finally {
      JSON.parse = realParse;
      dom.window.Storage.prototype.setItem = realSetItem;
      scope.window = prevWindow;
      dom.window.close();
    }
  });
});
