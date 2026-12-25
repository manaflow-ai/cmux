// l10n-allow-file: test fixtures.
// Regression tests for Antigravity/Gemini chat-switch height estimates and TanStackTranscript
// initial positioning (keepThoughts open runs/groups, rich Markdown block estimates, roughAbove
// newline fallback, batch measurement on first visit, zero forced layout on warm return, and
// measured spacer sync before initial scrollTop placement).
import { afterEach, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { JSDOM, VirtualConsole } from "jsdom";
import { codeCardHeight, layoutConversation, openRunBody, type AcpmuxActivity, type AcpmuxRow } from "./model";
import { TRANSCRIPT_LINE_ROW as LINE } from "./transcriptGrid";
import { notifyDisclosure } from "./conversation/disclosureStore";
import {
  KeepThoughtsContext,
  resetTranscriptDisclosure,
  sessionKeepThoughts,
  setSessionKeepThoughts,
} from "./conversation/transcriptDisclosureModel";
import { rowOpenState } from "./conversation/rowOpenState";
import { resetChatDetails } from "./conversation/chatDetailChoice";
import { teardownDom } from "../../../test/support/domTeardown";
import { installJsdomScroller } from "../../../test/support/jsdomScroller";

const thought = (text: string): AcpmuxActivity => ({ kind: "thought", text });
const readCall = (id: string, path: string): AcpmuxActivity => ({
  kind: "tool",
  text: `Read ${path}`,
  tool: { id, title: `Read ${path}`, kind: "read", status: "completed", locations: [{ path }] },
});
const cmdCall = (id: string, command: string): AcpmuxActivity => ({
  kind: "tool",
  text: command,
  tool: { id, title: command, kind: "execute", status: "completed", command, output: "ok\n", exitCode: 0 },
});
const reply = (id: string, text: string): AcpmuxRow => ({ id, version: 1, at: 0, kind: "assistant", text });

afterEach(() => {
  resetChatDetails();
  resetTranscriptDisclosure();
});

describe("Antigravity/Gemini keepThoughts height estimates", () => {
  test("folded ToolRun holding a thought estimates open in Normal mode when keepThoughts is true", () => {
    const sid = "agy-keep-thoughts-run";
    const items: AcpmuxActivity[] = [
      thought("Checking the virtualizer and layout shift path"),
      ...Array.from({ length: 12 }, (_, i) => cmdCall(`c${i}`, `rg pattern${i} src/`)),
    ];
    const row: AcpmuxRow = { id: "run-1", version: 1, at: 0, kind: "activity", settled: true, foldRun: true, items };

    setSessionKeepThoughts(sid, false);
    const closed = layoutConversation([row], 760, undefined, undefined, undefined, undefined, sid).heights[0]!;
    expect(closed).toBe(LINE);

    setSessionKeepThoughts(sid, true);
    expect(sessionKeepThoughts(sid)).toBe(true);
    const open = layoutConversation([row], 760, undefined, undefined, undefined, undefined, sid).heights[0]!;
    expect(open).toBe(LINE + openRunBody(items.length * LINE));
    expect(open - closed).toBe(openRunBody(items.length * LINE));
  });

  test("ToolGroupRow holding a thought estimates open in Normal mode when keepThoughts is true", () => {
    const sid = "agy-keep-thoughts-group";
    const items: AcpmuxActivity[] = [
      thought("Inspecting files before editing"),
      readCall("r1", "src/a.ts"),
      readCall("r2", "src/b.ts"),
      readCall("r3", "src/c.ts"),
    ];
    // Single-category reads group with `foldRun: true`: `stretch.fold` is false (one group) and
    // `groupsClosed` is true, so it starts closed in Normal unless keepThoughts opens it.
    const row: AcpmuxRow = { id: "grp-1", version: 1, at: 0, kind: "activity", settled: true, foldRun: true, items };

    setSessionKeepThoughts(sid, false);
    const known = new WeakMap();
    const prev = layoutConversation([row], 760, undefined, undefined, known, undefined, sid);
    const stateOff = rowOpenState(sid, row);

    setSessionKeepThoughts(sid, true);
    const stateOn = rowOpenState(sid, row);
    expect(stateOn).not.toBe(stateOff);

    // Passing `known` and `previous` must invalidate cached closed height when keepThoughts flips.
    const next = layoutConversation([row], 760, undefined, undefined, known, { rows: [row], layout: prev }, sid);
    expect(next.heights[0]!).toBeGreaterThan(prev.heights[0]!);
  });
});

describe("rich Markdown & roughAbove height estimates", () => {
  test("list item with fenced code block reserves code card height instead of flattening to prose", () => {
    const code = "const x = 1;\nconst y = 2;\nconst z = 3;\nreturn x + y + z;";
    const listWithCode = reply(
      "l1",
      `- First step:\n\n  \`\`\`ts\n  ${code.replaceAll("\n", "\n  ")}\n  \`\`\`\n\n- Second step`,
    );
    const plainList = reply("l2", "- First step:\n- Second step");
    const width = 720;
    const [hCode, hPlain] = layoutConversation([listWithCode, plainList], width).heights;
    expect(hCode! - hPlain!).toBeGreaterThanOrEqual(codeCardHeight(code, "ts", width - 28));
  });

  test("headings use CSS heading line-height/scale without phantom .cv-md vertical margins", () => {
    const h1Reply = reply("h1", "# A long heading title that wraps cleanly at heading scale\n\nBody paragraph.");
    const midHeading = reply("h2", "Intro paragraph.\n\n## Overview\n\nBody paragraph.");
    const noHeading = reply("h3", "Intro paragraph.\n\nOverview\n\nBody paragraph.");
    const quotedHeading = reply("h4", "> Intro\n>\n> ## Overview");
    const quotedPlain = reply("h5", "> Intro\n>\n> Overview");
    const [h1, hMid, hPlain, hQuoted, hQuotedPlain] = layoutConversation(
      [h1Reply, midHeading, noHeading, quotedHeading, quotedPlain],
      720,
    ).heights;
    // Direct child of `.cv-md` has `margin-block: 0` (conversation.css): only heading line-height differs (+1.25px for h2).
    expect(hMid!).toBeGreaterThan(hPlain!);
    expect(hMid! - hPlain!).toBeLessThan(6);
    expect(h1!).toBeGreaterThan(50);
    // Inside a blockquote (not direct child of `.cv-md`), `.cv-h2` retains vertical margins (15px + 3.5px).
    expect(hQuoted! - hQuotedPlain!).toBeGreaterThan(15);
  });

  test("multi-paragraph blockquote sums paragraphs flush and reserves height for nested code blocks", () => {
    const quote = reply("q1", "> First quoted paragraph.\n>\n> Second quoted paragraph.\n>\n> Third quoted paragraph.");
    const single = reply("q2", "> First quoted paragraph.");
    const quoteWithCode = reply("q3", "> Note:\n>\n> ```ts\n> const a = 1;\n> const b = 2;\n> ```");
    const [hQuote, hSingle, hQuoteCode] = layoutConversation([quote, single, quoteWithCode], 720).heights;
    // `.cv-quote > .cv-p` sets `margin-block: 0`, so 3 single-line paragraphs equal 3x single height.
    expect(hQuote!).toBeCloseTo(hSingle! * 3, 1);
    expect(hQuoteCode!).toBeGreaterThan(hSingle! + codeCardHeight("const a = 1;\nconst b = 2;", "ts", 720 - 21));
  });

  test("table with long wrapping cells estimates taller than 40px per row", () => {
    const longCell =
      "Detailed explanation of the chat-switch layout shift root cause and verification evidence ".repeat(3);
    const wrapped = reply(
      "t1",
      `| Column A | Column B | Column C |\n| --- | --- | --- |\n| ${longCell} | ${longCell} | ${longCell} |`,
    );
    const compact = reply("t2", "| Column A | Column B | Column C |\n| --- | --- | --- |\n| a | b | c |");
    const [hWrapped, hCompact] = layoutConversation([wrapped, compact], 720).heights;
    expect(hCompact).toBe(80);
    expect(hWrapped!).toBeGreaterThan(140);
  });

  test("roughAbove fallback counts newlines instead of collapsing multi-line lists", () => {
    const multiLine = Array.from({ length: 20 }, (_, i) => `- item ${i}`).join("\n");
    const rows = Array.from({ length: 60 }, (_, i) => reply(`r${i}`, multiLine));
    const rough = layoutConversation(
      rows,
      720,
      undefined,
      undefined,
      undefined,
      undefined,
      "s-rough",
      undefined,
      undefined,
      400,
    );
    expect(rough.rough).toBe(true);
    // Row 0 is above roughAbove: 20 short lines must estimate ~20 lines (~455px), not ~2 lines (~46px).
    expect(rough.heights[0]!).toBeGreaterThan(380);

    // Multi-paragraph prose separated by blank lines (\n\n) must use blockGap(), not a full text line,
    // so roughAbove refinement produces 0px drift on two-paragraph replies.
    const twoPara = Array.from({ length: 60 }, (_, i) =>
      reply(`p${i}`, `Answer ${i}.\n\nWith a second paragraph so the turn has height.`),
    );
    const roughPara = layoutConversation(
      twoPara,
      720,
      undefined,
      undefined,
      undefined,
      undefined,
      "s-rough-para",
      undefined,
      undefined,
      400,
    );
    const exactPara = layoutConversation(twoPara, 720, undefined, undefined, undefined, undefined, "s-exact-para");
    expect(roughPara.rough).toBe(true);
    expect(Math.abs(roughPara.heights[0]! - exactPara.heights[0]!)).toBeLessThanOrEqual(1);
  });
});

describe("TanStackTranscript chat-switch batch measurement & spacer sync", () => {
  test("syncs spacer height before initial scrollTop write and skips forced layout on warm return", async () => {
    const dom = new JSDOM("<!doctype html><body></body>", {
      url: "http://localhost/",
      pretendToBeVisual: true,
      virtualConsole: new VirtualConsole(),
    });
    const scope = globalThis as Record<string, unknown>;
    let rafSeq = 0;
    const rafQueue = new Map<number, FrameRequestCallback>();
    const flushFrames = async () => {
      for (let pass = 0; pass < 6; pass += 1) {
        const batch = [...rafQueue.entries()];
        rafQueue.clear();
        if (batch.length === 0) break;
        await act(async () => {
          for (const [, cb] of batch) cb(performance.now());
          await Promise.resolve();
        });
      }
    };
    const replacements: Record<string, unknown> = {
      window: dom.window,
      document: dom.window.document,
      navigator: dom.window.navigator,
      localStorage: dom.window.localStorage,
      HTMLElement: dom.window.HTMLElement,
      Element: dom.window.Element,
      customElements: dom.window.customElements,
      Node: dom.window.Node,
      MutationObserver: dom.window.MutationObserver,
      IntersectionObserver: class {
        observe() {}
        unobserve() {}
        disconnect() {}
      },
      ResizeObserver: class {
        observe() {}
        unobserve() {}
        disconnect() {}
      },
      getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
      requestAnimationFrame: (cb: FrameRequestCallback) => {
        const id = ++rafSeq;
        rafQueue.set(id, cb);
        return id;
      },
      cancelAnimationFrame: (id: number) => {
        rafQueue.delete(id);
      },
      IS_REACT_ACT_ENVIRONMENT: true,
    };
    for (const key of Object.getOwnPropertyNames(dom.window)) {
      if (/^(HTML|SVG|CSS|Shadow|Document|Mutation|WheelEvent|KeyboardEvent)/.test(key) && !(key in scope)) {
        replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
      }
    }
    const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
    Object.assign(scope, replacements);

    const VIEWPORT = 600;
    const proto = dom.window.HTMLElement.prototype;
    Object.defineProperty(proto, "clientWidth", { configurable: true, get: () => 760 });
    installJsdomScroller(dom.window as never, () => VIEWPORT);

    // Real rendered rows in chat B are 220px taller than their ~23px single-line estimates.
    const REAL_ROW_HEIGHT = 240;
    let rowRectReads = 0;
    const box = (h: number) =>
      ({ left: 0, top: 0, width: 760, height: h, right: 760, bottom: h, x: 0, y: 0, toJSON: () => ({}) }) as DOMRect;
    proto.getBoundingClientRect = function (this: HTMLElement) {
      if (this.classList.contains("acpmux-scroll")) return box(VIEWPORT);
      if (this.classList.contains("acpmux-row")) {
        rowRectReads += 1;
        return box(REAL_ROW_HEIGHT);
      }
      return box(0);
    };
    proto.getClientRects = function (this: HTMLElement) {
      if (this.classList.contains("acpmux-row")) return [box(REAL_ROW_HEIGHT)] as unknown as DOMRectList;
      return [] as unknown as DOMRectList;
    };

    const { VirtualTranscript } = await import("./VirtualTranscript");
    const stage = dom.window.document.createElement("div");
    dom.window.document.body.append(stage);
    const root = createRoot(stage);
    const expanded = new Set<string>();
    const makeRows = (prefix: string) =>
      Array.from({ length: 30 }, (_, i) => reply(`${prefix}-${i}`, `${prefix} short line ${i}`));
    const rowsA = makeRows("a");
    const rowsB = makeRows("b");

    try {
      await act(async () => {
        root.render(
          <KeepThoughtsContext.Provider value={true}>
            <VirtualTranscript
              streams
              sessionId="chat-a"
              rows={rowsA}
              expanded={expanded}
              onToggleActivity={() => {}}
            />
          </KeepThoughtsContext.Provider>,
        );
      });
      await flushFrames();

      const scroller = stage.querySelector<HTMLElement>(".acpmux-scroll")!;
      const spacer = stage.querySelector<HTMLElement>(".acpmux-spacer")!;
      // Spacer must reflect the measured 240px rows, and scrollTop must land at the measured bottom.
      expect(parseFloat(spacer.style.height)).toBeGreaterThan(2000);
      expect(scroller.scrollTop).toBeGreaterThan(parseFloat(spacer.style.height) - VIEWPORT - 2);

      // Switch to chat B (cold): batch-measures chat B and lands at measured bottom without clamping.
      await act(async () => {
        root.render(
          <KeepThoughtsContext.Provider value={true}>
            <VirtualTranscript
              streams
              sessionId="chat-b"
              rows={rowsB}
              expanded={expanded}
              onToggleActivity={() => {}}
            />
          </KeepThoughtsContext.Provider>,
        );
      });
      await flushFrames();
      expect(scroller.scrollTop).toBeGreaterThan(parseFloat(spacer.style.height) - VIEWPORT - 2);

      // Switch back to chat A (warm return): must reuse cached measurements with zero row getBoundingClientRect() calls.
      rowRectReads = 0;
      await act(async () => {
        root.render(
          <KeepThoughtsContext.Provider value={true}>
            <VirtualTranscript
              streams
              sessionId="chat-a"
              rows={rowsA}
              expanded={expanded}
              onToggleActivity={() => {}}
            />
          </KeepThoughtsContext.Provider>,
        );
      });
      expect(rowRectReads).toBe(0);
      expect(scroller.scrollTop).toBeGreaterThan(parseFloat(spacer.style.height) - VIEWPORT - 2);

      // Toggling a disclosure while away invalidates the warm measurement signature so returning re-measures.
      await act(async () => {
        root.render(
          <KeepThoughtsContext.Provider value={true}>
            <VirtualTranscript
              streams
              sessionId="chat-b"
              rows={rowsB}
              expanded={expanded}
              onToggleActivity={() => {}}
            />
          </KeepThoughtsContext.Provider>,
        );
      });
      notifyDisclosure("chat-a");
      rowRectReads = 0;
      await act(async () => {
        root.render(
          <KeepThoughtsContext.Provider value={true}>
            <VirtualTranscript
              streams
              sessionId="chat-a"
              rows={rowsA}
              expanded={expanded}
              onToggleActivity={() => {}}
            />
          </KeepThoughtsContext.Provider>,
        );
      });
      expect(rowRectReads).toBeGreaterThan(0);
    } finally {
      await act(async () => root.unmount());
      stage.remove();
      await teardownDom(saved, { window: dom.window, scope });
      delete scope.__maxOffStats;
    }
  });

  test("switching into a working chat whose real rows are shorter than estimates creates zero phantom tail room", async () => {
    resetSessionHeights();
    resetTranscriptDisclosure();
    const dom = new JSDOM("<!doctype html><html><body></body></html>", {
      url: "http://localhost/",
      virtualConsole: new VirtualConsole(),
    });
    const scope = globalThis as Record<string, unknown>;
    let rafId = 0;
    const rafQueue = new Map<number, FrameRequestCallback>();
    let timerId = 0;
    const timerQueue = new Map<number, () => void>();
    const flushFrames = async () => {
      for (let pass = 0; pass < 4 && rafQueue.size > 0; pass += 1) {
        const pending = [...rafQueue.values()];
        rafQueue.clear();
        await act(async () => {
          for (const cb of pending) cb(performance.now());
        });
      }
    };
    const flushTimers = async () => {
      for (let pass = 0; pass < 4 && timerQueue.size > 0; pass += 1) {
        const pending = [...timerQueue.values()];
        timerQueue.clear();
        await act(async () => {
          for (const cb of pending) cb();
        });
        await flushFrames();
      }
    };
    const replacements: Record<string, unknown> = {
      window: dom.window,
      document: dom.window.document,
      navigator: dom.window.navigator,
      Node: dom.window.Node,
      Element: dom.window.Element,
      HTMLElement: dom.window.HTMLElement,
      ResizeObserver: class {
        observe() {}
        unobserve() {}
        disconnect() {}
      },
      requestAnimationFrame: (cb: FrameRequestCallback) => {
        const id = ++rafId;
        rafQueue.set(id, cb);
        return id;
      },
      cancelAnimationFrame: (id: number) => {
        rafQueue.delete(id);
      },
      setTimeout: (cb: () => void) => {
        const id = ++timerId;
        timerQueue.set(id, cb);
        return id as unknown as ReturnType<typeof setTimeout>;
      },
      clearTimeout: (id: ReturnType<typeof setTimeout>) => {
        timerQueue.delete(id as unknown as number);
      },
      IS_REACT_ACT_ENVIRONMENT: true,
    };
    for (const key of Object.getOwnPropertyNames(dom.window)) {
      if (/^(HTML|SVG|CSS|Shadow|Document|Mutation|WheelEvent|KeyboardEvent)/.test(key) && !(key in scope)) {
        replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
      }
    }
    const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
    Object.assign(scope, replacements);

    const VIEWPORT = 600;
    const REAL_ROW_HEIGHT = 32;
    const proto = dom.window.HTMLElement.prototype;
    Object.defineProperty(proto, "clientWidth", { configurable: true, get: () => 760 });
    installJsdomScroller(dom.window as never, () => VIEWPORT);
    const box = (h: number) =>
      ({ left: 0, top: 0, width: 760, height: h, right: 760, bottom: h, x: 0, y: 0, toJSON: () => ({}) }) as DOMRect;
    proto.getBoundingClientRect = function (this: HTMLElement) {
      if (this.classList.contains("acpmux-scroll")) return box(VIEWPORT);
      if (this.classList.contains("acpmux-row")) return box(REAL_ROW_HEIGHT);
      return box(0);
    };
    proto.getClientRects = function (this: HTMLElement) {
      if (this.classList.contains("acpmux-row")) return [box(REAL_ROW_HEIGHT)] as unknown as DOMRectList;
      return [] as unknown as DOMRectList;
    };

    const { VirtualTranscript } = await import("./VirtualTranscript");
    const stage = dom.window.document.createElement("div");
    dom.window.document.body.append(stage);
    const root = createRoot(stage);
    const expanded = new Set<string>();
    const longEstimateText = Array.from(
      { length: 12 },
      (_, i) => `- item ${i} with enough words to estimate tall`,
    ).join("\n");
    const makeWorkingChat = (prefix: string): AcpmuxRow[] => [
      { id: `${prefix}-u1`, kind: "user", text: "work on this", version: 1 },
      ...Array.from({ length: 12 }, (_, i) => reply(`${prefix}-r${i}`, longEstimateText)),
    ];
    const rowsA = makeWorkingChat("a");
    const rowsB = makeWorkingChat("b");

    try {
      await act(async () => {
        root.render(
          <KeepThoughtsContext.Provider value={true}>
            <VirtualTranscript
              streams
              working
              sessionId="chat-shrink-a"
              rows={rowsA}
              expanded={expanded}
              onToggleActivity={() => {}}
            />
          </KeepThoughtsContext.Provider>,
        );
      });
      await flushFrames();

      // Switch to a cold working chat whose initial estimates are ~300px/row while real DOM is 32px/row.
      await act(async () => {
        root.render(
          <KeepThoughtsContext.Provider value={true}>
            <VirtualTranscript
              streams
              working
              sessionId="chat-shrink-b"
              rows={rowsB}
              expanded={expanded}
              onToggleActivity={() => {}}
            />
          </KeepThoughtsContext.Provider>,
        );
      });
      await flushFrames();

      const spacer = stage.querySelector<HTMLElement>(".acpmux-spacer")!;
      const initialHeight = parseFloat(spacer.style.height);

      // Flush any scheduled quiet-drop timers (e.g. TAIL_ROOM_QUIET_MS): if phantom tailRoomHold
      // was created, the spacer would shrink and lower the transcript once those timers fire.
      await flushTimers();
      const settledHeight = parseFloat(spacer.style.height);
      expect(Math.abs(initialHeight - settledHeight)).toBeLessThanOrEqual(2);
      // 13 rows x 32px real height + gaps/insets should stay compact, never padded by 100+ px of phantom hold.
      expect(settledHeight).toBeLessThan(900);
    } finally {
      await act(async () => root.unmount());
      stage.remove();
      await teardownDom(saved, { window: dom.window, scope });
      delete scope.__maxOffStats;
    }
  });
});
