import { afterEach, describe, expect, test } from "bun:test";
import { act, createElement } from "react";
import { createRoot } from "react-dom/client";
import { JSDOM } from "jsdom";
import {
  rememberedCheckpoints,
  trimTurnCheckpointsForHidden,
  useTurnCheckpoints,
} from "../src/agent-session/acpmux/changes/useTurnCheckpoints";
import { DataUrlCache } from "../src/agent-session/acpmux/chips/imageCache";
import { textLinks, trimTextLinksCacheForHidden } from "../src/agent-session/acpmux/chips/paths";
import {
  bareFileNames,
  replyFolders,
  trimReplyFoldersCacheForHidden,
} from "../src/agent-session/acpmux/chips/replyFolders";
import {
  clicked,
  HIDDEN_IMAGE_CACHE_MAX_CHARS,
  HIDDEN_IMAGE_CACHE_MAX_ENTRIES,
  loaded,
  started,
  trimReplyImageCacheForHidden,
} from "../src/agent-session/acpmux/chips/replyImageModel";
import {
  clearWholeParsesForTest,
  HIDDEN_WHOLE_PARSES_CAP,
  IncrementalMarkdown,
  trimWholeParsesForHidden,
} from "../src/agent-session/acpmux/conversation/incrementalMarkdown";
import { readDomSelection } from "../src/agent-session/acpmux/markdownFieldModel";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";
import { nextFrame } from "../src/agent-session/acpmux/direct";
import { isPageHidden, onPageVisibilityChange } from "../src/ui/visibleInterval";

afterEach(() => {
  loaded.trimTo(0, 0);
  clicked.clear();
  started.clear();
  clearWholeParsesForTest();
  trimTextLinksCacheForHidden();
  trimReplyFoldersCacheForHidden();
  trimTurnCheckpointsForHidden();
});

describe("hidden-page memory trims", () => {
  test("DataUrlCache.trimTo and trimReplyImageCacheForHidden evict oldest auto-loaded images while preserving clicked images", () => {
    const evicted: string[] = [];
    const cache = new DataUrlCache(128, 48_000_000, (src) => evicted.push(src));
    for (let i = 0; i < 12; i += 1) {
      cache.set(`img-${i}.png`, "x".repeat(500_000));
    }
    expect(cache.size).toBe(12);
    expect(cache.totalChars).toBe(6_000_000);

    const dropped = cache.trimTo(8, 2_000_000);
    expect(dropped).toBe(8);
    expect(cache.size).toBe(4);
    expect(cache.totalChars).toBe(2_000_000);
    expect(evicted).toEqual([
      "img-0.png",
      "img-1.png",
      "img-2.png",
      "img-3.png",
      "img-4.png",
      "img-5.png",
      "img-6.png",
      "img-7.png",
    ]);
    expect(cache.get("img-11.png")).toBeDefined();

    // Shared replyImageModel: trims `loaded` (and fires `started.delete` via onEvict), never touches `clicked`.
    for (let i = 0; i < 14; i += 1) {
      const key = `/tmp/auto-${i}.png`;
      started.add(key);
      loaded.set(key, "a".repeat(300_000));
    }
    clicked.set("https://example.com/manual.png", "data:image/png;base64,MANUAL");

    const trimmed = trimReplyImageCacheForHidden();
    expect(trimmed).toBeGreaterThan(0);
    expect(loaded.size).toBeLessThanOrEqual(HIDDEN_IMAGE_CACHE_MAX_ENTRIES);
    expect(loaded.totalChars).toBeLessThanOrEqual(HIDDEN_IMAGE_CACHE_MAX_CHARS);
    expect(started.has("/tmp/auto-0.png")).toBe(false);
    expect(clicked.get("https://example.com/manual.png")).toBe("data:image/png;base64,MANUAL");
  });

  test("trimWholeParsesForHidden drops older finished markdown ASTs past the hidden cap", () => {
    clearWholeParsesForTest();
    for (let i = 0; i < 60; i += 1) {
      const body = `# Heading ${i}\n\n${"Paragraph content with code `x` and **bold** text. ".repeat(80)}`;
      const parser = new IncrementalMarkdown();
      parser.update(body, { streaming: false, messageAt: 1000 + i });
    }
    const evicted = trimWholeParsesForHidden();
    expect(evicted).toBeGreaterThan(20);
    expect(trimWholeParsesForHidden()).toBe(0);
    const parser = new IncrementalMarkdown();
    const blocks = parser.update("## After trim\n\nStill works.", { streaming: false, messageAt: 9999 });
    expect(blocks.length).toBeGreaterThanOrEqual(2);
    expect(HIDDEN_WHOLE_PARSES_CAP).toBe(32);
  });

  test("trimTextLinksCacheForHidden and trimReplyFoldersCacheForHidden clear scan memoization cleanly", () => {
    const sample = "See /Users/dev/project/src/index.ts and https://example.com/docs plus README.md";
    const linksBefore = textLinks(sample);
    expect(linksBefore.length).toBeGreaterThanOrEqual(2);
    expect(trimTextLinksCacheForHidden()).toBeGreaterThanOrEqual(1);
    expect(trimTextLinksCacheForHidden()).toBe(0);
    expect(textLinks(sample)).toEqual(linksBefore);

    const foldersBefore = replyFolders(sample);
    const bareBefore = bareFileNames(sample);
    expect(trimReplyFoldersCacheForHidden()).toBeGreaterThanOrEqual(2);
    expect(trimReplyFoldersCacheForHidden()).toBe(0);
    expect(replyFolders(sample)).toEqual(foldersBefore);
    expect(bareFileNames(sample)).toEqual(bareBefore);
  });

  test("trimTurnCheckpointsForHidden preserves the active session and drops off-chat checkpoints", async () => {
    const dom = new JSDOM("<!doctype html><html><body><div id=root></div></body></html>");
    const g = globalThis as unknown as Record<string, unknown>;
    const prev = {
      window: g.window,
      document: g.document,
      Node: g.Node,
      Element: g.Element,
      HTMLElement: g.HTMLElement,
      act: g.IS_REACT_ACT_ENVIRONMENT,
    };
    g.window = dom.window;
    g.document = dom.window.document;
    g.Node = dom.window.Node;
    g.Element = dom.window.Element;
    g.HTMLElement = dom.window.HTMLElement;
    g.IS_REACT_ACT_ENVIRONMENT = true;

    const root = createRoot(dom.window.document.getElementById("root")!);
    try {
      // `null` maps to `{ state: "missing" }`, which `useTurnCheckpoints` remembers per session.
      const read = async () => null;
      let req!: (rowId: string) => void;
      function Probe({ sessionId }: { sessionId: string }) {
        const cp = useTurnCheckpoints(read, sessionId);
        req = cp.request;
        return null;
      }
      await act(async () => {
        root.render(createElement(Probe, { sessionId: "chat-keep" }));
      });
      await act(async () => {
        req("turn-1");
        await Promise.resolve();
      });
      await act(async () => {
        root.render(createElement(Probe, { sessionId: "chat-other-1" }));
      });
      await act(async () => {
        req("turn-2");
        await Promise.resolve();
      });
      await act(async () => {
        root.render(createElement(Probe, { sessionId: "chat-other-2" }));
      });
      await act(async () => {
        req("turn-3");
        await Promise.resolve();
      });

      expect(rememberedCheckpoints("chat-keep").size).toBe(1);
      expect(rememberedCheckpoints("chat-other-1").size).toBe(1);
      expect(rememberedCheckpoints("chat-other-2").size).toBe(1);

      const evicted = trimTurnCheckpointsForHidden("chat-keep");
      expect(evicted).toBe(2);
      expect(rememberedCheckpoints("chat-keep").size).toBe(1);
      expect(rememberedCheckpoints("chat-other-1").size).toBe(0);
      expect(rememberedCheckpoints("chat-other-2").size).toBe(0);
    } finally {
      act(() => root.unmount());
      g.window = prev.window;
      g.document = prev.document;
      g.Node = prev.Node;
      g.Element = prev.Element;
      g.HTMLElement = prev.HTMLElement;
      g.IS_REACT_ACT_ENVIRONMENT = prev.act;
      dom.window.close();
    }
  });

  test("data-cmux-page-hidden flips isPageHidden and notifies onPageVisibilityChange even when visibilityState stays visible", async () => {
    const dom = new JSDOM("<!doctype html><html><body></body></html>");
    const doc = dom.window.document;
    const events: boolean[] = [];
    const stop = onPageVisibilityChange((hidden) => events.push(hidden), doc);
    try {
      expect(isPageHidden(doc)).toBe(false);
      doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      await Promise.resolve();
      expect(isPageHidden(doc)).toBe(true);
      expect(events).toEqual([true]);

      doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      await Promise.resolve();
      expect(isPageHidden(doc)).toBe(false);
      expect(events).toEqual([true, false]);
    } finally {
      stop();
      dom.window.close();
    }
  });

  test("nextFrame deferred by data-cmux-page-hidden runs when the attribute is removed while visibilityState stays visible", async () => {
    const dom = new JSDOM("<!doctype html><html><body></body></html>", { pretendToBeVisual: true });
    const g = globalThis as unknown as Record<string, unknown>;
    const prevDoc = g.document;
    const prevRaf = g.requestAnimationFrame;
    const prevCaf = g.cancelAnimationFrame;
    g.document = dom.window.document;
    const frames: Array<() => void> = [];
    g.requestAnimationFrame = (cb: () => void) => frames.push(cb);
    g.cancelAnimationFrame = () => {};

    let ran = 0;
    let cancel: (() => void) | undefined;
    try {
      dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      cancel = nextFrame(() => {
        ran += 1;
      });
      // Hidden via attribute: no rAF queued yet.
      expect(frames.length).toBe(0);
      expect(ran).toBe(0);

      // Removing data-cmux-page-hidden (while visibilityState remains "visible") wakes waitForShow and queues rAF.
      dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      await Promise.resolve();
      expect(frames.length).toBe(1);
      frames.shift()!();
      expect(ran).toBe(1);
    } finally {
      cancel?.();
      g.document = prevDoc;
      g.requestAnimationFrame = prevRaf;
      g.cancelAnimationFrame = prevCaf;
      dom.window.close();
    }
  });
});

describe("composer keydown hot path", () => {
  test("readDomSelection skips redundant flush when selection is unchanged, flushes when moved, and forceFlushes when pending", () => {
    let forceFlushes = 0;
    let flushes = 0;
    const range = { anchorNode: {}, anchorOffset: 3, focusNode: {}, focusOffset: 3 };

    // 1. Steady-state typing: no pending flush and selection matches currentSelection -> 0 DOMObserver flushes.
    readDomSelection({
      domSelectionRange: () => range,
      domObserver: {
        flushingSoon: -1,
        currentSelection: { eq: (sel: unknown) => sel === range },
        forceFlush: () => {
          forceFlushes += 1;
        },
        flush: () => {
          flushes += 1;
        },
      },
    });
    expect(forceFlushes).toBe(0);
    expect(flushes).toBe(0);

    // 2. Browser moved caret (e.g., ArrowRight before selectionchange) -> calls flush() once.
    readDomSelection({
      domSelectionRange: () => range,
      domObserver: {
        flushingSoon: -1,
        currentSelection: { eq: () => false },
        forceFlush: () => {
          forceFlushes += 1;
        },
        flush: () => {
          flushes += 1;
        },
      },
    });
    expect(forceFlushes).toBe(0);
    expect(flushes).toBe(1);

    // 3. Pending scheduled flush (`flushingSoon > -1`) -> calls forceFlush() once without redundant flush().
    readDomSelection({
      domSelectionRange: () => range,
      domObserver: {
        flushingSoon: 42,
        currentSelection: { eq: () => true },
        forceFlush: () => {
          forceFlushes += 1;
        },
        flush: () => {
          flushes += 1;
        },
      },
    });
    expect(forceFlushes).toBe(1);
    expect(flushes).toBe(1);

    // 4. Queued DOM mutations present even while selection matches -> calls flush().
    readDomSelection({
      domSelectionRange: () => range,
      domObserver: {
        flushingSoon: -1,
        queue: [{}],
        currentSelection: { eq: () => true },
        flush: () => {
          flushes += 1;
        },
      },
    });
    expect(flushes).toBe(2);

    // 5. Fallback when internal currentSelection / domSelectionRange are absent -> still flushes safely.
    readDomSelection({
      domObserver: {
        flush: () => {
          flushes += 1;
        },
      },
    });
    expect(flushes).toBe(3);
  });
});
