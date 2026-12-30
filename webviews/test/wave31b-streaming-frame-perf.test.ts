import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { endOffscreenMotion } from "../src/agent-session/acpmux/conversation/offscreenMotion";
import { contentKey, watchFirstLoad } from "../src/agent-session/acpmux/firstLoadWatch";
import { inlineParts } from "../src/agent-session/acpmux/conversation/inlineThoughts";
import { holdLeakedSystemMessageTail } from "../src/agent-session/acpmux/conversation/leakedSystemMessage";
import { latestLocalUrl } from "../src/agent-session/acpmux/conversation/previewUrl";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { isPureTextAppend, markPureTextAppend } from "../src/agent-session/acpmux/rowChanges";
import { textOnlyRow } from "../src/agent-session/acpmux/streamingRow";
import { pullRequestRowKey } from "../src/agent-session/acpmux/summary/transcriptPullRequests";
import { mentionedRepository } from "../src/githubReferences";
import { MOTION_MS } from "../src/motion/scale.generated";
import { motionToken, motionTokens } from "../src/ui/motion/motionTokens";

function referenceContentKey(raw: string | null | undefined): string {
  const text = (raw ?? "").replace(/\s+/g, " ").trim();
  let hash = 0x811c9dc5;
  for (let at = 0; at < text.length; at += 1) hash = Math.imul(hash ^ text.charCodeAt(at), 0x01000193);
  return `${text.length}:${(hash >>> 0).toString(36)}`;
}

describe("Wave 31B: offscreenMotion visible streaming fast paths", () => {
  function setupScroller() {
    const dom = new JSDOM('<!doctype html><div class="acpmux-scroll"></div>', {
      pretendToBeVisual: true,
    });
    const { window } = dom;
    const doc = window.document;
    const style = doc.createElement("style");
    style.textContent = `
      .cv-fresh { animation: cv-enter-fade ${MOTION_MS.standard}ms ease-out; }
      .cv-spinner { animation: cv-spin 800ms linear infinite; }
    `;
    doc.head.append(style);

    const px = (value: string, fallback: number) => (value === "" ? fallback : Number.parseFloat(value));
    let rectReads = 0;
    const proto = window.HTMLElement.prototype;
    proto.getBoundingClientRect = function (this: HTMLElement) {
      rectReads += 1;
      const top = px(this.style.top, 0);
      const height = px(this.style.height, 0);
      const width = px(this.style.width, 100);
      return { top, bottom: top + height, height, width, left: 0, right: width, x: 0, y: top, toJSON() {} };
    };

    const scroller = doc.querySelector<HTMLElement>(".acpmux-scroll")!;
    scroller.style.top = "0px";
    scroller.style.height = "300px";

    class FakeMotion {
      playState = "running";
      finished = 0;
      readonly effect: {
        target?: Element;
        getKeyframes(): Keyframe[];
        getComputedTiming(): { endTime: number };
      };
      constructor(target?: Element) {
        this.effect = {
          target,
          getKeyframes: () => [{ opacity: 0 }, { opacity: 1 }],
          getComputedTiming: () => ({ endTime: MOTION_MS.standard }),
        };
      }
      finish(): void {
        this.finished += 1;
        this.playState = "finished";
      }
    }
    class CssAnimation extends FakeMotion {}
    class CssTransition extends FakeMotion {}

    const scope = window as unknown as Record<string, unknown>;
    scope.CSSAnimation = CssAnimation;
    scope.CSSTransition = CssTransition;

    const rafQueue: FrameRequestCallback[] = [];
    let rafId = 0;
    window.requestAnimationFrame = (cb: FrameRequestCallback) => {
      rafQueue.push(cb);
      rafId += 1;
      return rafId;
    };
    window.cancelAnimationFrame = () => {};

    const active: CssAnimation[] = [];
    let docGetAnimationsCalls = 0;
    let elGetAnimationsCalls = 0;
    (doc as unknown as { getAnimations: () => Animation[] }).getAnimations = () => {
      docGetAnimationsCalls += 1;
      return active as unknown as Animation[];
    };
    window.Element.prototype.getAnimations = function (this: Element) {
      elGetAnimationsCalls += 1;
      return active.filter((m) => m.effect.target === this) as unknown as Animation[];
    };

    const globals = globalThis as Record<string, unknown>;
    const hadElement = "Element" in globals;
    const prevElement = globals.Element;
    globals.Element = window.Element;

    const flush = () =>
      new Promise<void>((resolve) =>
        setTimeout(() => {
          const pending = rafQueue.splice(0, rafQueue.length);
          for (const cb of pending) cb(0);
          setTimeout(resolve, 0);
        }, 0),
      );

    const add = (parent: Element, className: string, box: { top: number; height: number }) => {
      const el = doc.createElement("div");
      el.className = className;
      el.style.top = `${box.top}px`;
      el.style.height = `${box.height}px`;
      parent.append(el);
      return el;
    };

    const cleanup = () => {
      if (hadElement) globals.Element = prevElement;
      else delete globals.Element;
      window.close();
    };

    return {
      window,
      doc,
      scroller,
      CssAnimation,
      active,
      add,
      flush,
      cleanup,
      get docCalls() {
        return docGetAnimationsCalls;
      },
      get elCalls() {
        return elGetAnimationsCalls;
      },
      get rectCalls() {
        return rectReads;
      },
      resetCounts() {
        docGetAnimationsCalls = 0;
        elGetAnimationsCalls = 0;
        rectReads = 0;
      },
    };
  }

  test("visible streaming leaf spans in a tall row skip document.getAnimations() in judge() and started()", async () => {
    const s = setupScroller();
    const stop = endOffscreenMotion(s.scroller);
    try {
      // Prime stylesheet index
      s.add(s.scroller, "acpmux-row", { top: 0, height: 60 });
      await s.flush();
      s.resetCounts();

      // Tall streaming row extending above the top of the viewport (so not wholly in view)
      const tallRow = s.add(s.scroller, "acpmux-row", { top: -200, height: 480 });
      await s.flush();
      s.resetCounts();

      // Append a visible `.cv-fresh` leaf span near the bottom of the viewport
      const visibleSpan = s.add(tallRow, "cv-fresh", { top: 240, height: 20 });
      const visibleAnim = new s.CssAnimation(visibleSpan);
      s.active.push(visibleAnim);
      await s.flush();

      // judge() ran its box check and proved both row and leaf span are in view -> zero getAnimations calls!
      expect(s.rectCalls).toBeGreaterThan(0);
      expect(s.docCalls).toBe(0);
      expect(s.elCalls).toBe(0);
      expect(visibleAnim.finished).toBe(0);

      // Clean-style animationstart on visible span also skips element.getAnimations()
      const startEv = new s.window.Event("animationstart", { bubbles: true });
      Object.defineProperty(startEv, "animationName", { value: "cv-enter-fade" });
      visibleSpan.dispatchEvent(startEv);
      expect(s.docCalls).toBe(0);
      expect(s.elCalls).toBe(0);
      expect(visibleAnim.finished).toBe(0);

      // Offscreen leaf span inside the same tall row is still finished via doc.getAnimations()
      const offscreenSpan = s.add(tallRow, "cv-fresh", { top: 360, height: 20 });
      const offscreenAnim = new s.CssAnimation(offscreenSpan);
      s.active.push(offscreenAnim);
      await s.flush();
      expect(s.docCalls).toBe(1);
      expect(offscreenAnim.finished).toBe(1);
      expect(visibleAnim.finished).toBe(0);
    } finally {
      stop();
      s.cleanup();
    }
  });

  test("post-paint flushStarted() skips document.getAnimations() when all targets are in view", async () => {
    const s = setupScroller();
    const stop = endOffscreenMotion(s.scroller);
    try {
      const row = s.add(s.scroller, "acpmux-row", { top: -100, height: 380 });
      const visibleTarget = s.add(row, "cv-fresh", { top: 200, height: 20 });
      await s.flush();
      s.resetCounts();

      const anim = new s.CssAnimation(visibleTarget);
      s.active.push(anim);

      // Dirty style via scroll, then dispatch animationstart on visible target
      s.scroller.dispatchEvent(new s.window.Event("scroll"));
      const ev = new s.window.Event("animationstart", { bubbles: true });
      Object.defineProperty(ev, "animationName", { value: "cv-enter-fade" });
      visibleTarget.dispatchEvent(ev);

      // Flush rAF + post-paint task (using a MessageChannel turn, no fixed sleeps)
      await s.flush();
      await new Promise<void>((resolve) => {
        const ch = new MessageChannel();
        ch.port1.onmessage = () => {
          ch.port1.close();
          ch.port2.close();
          resolve();
        };
        ch.port2.postMessage(null);
      });

      expect(s.docCalls).toBe(0);
      expect(s.elCalls).toBe(0);
      expect(anim.finished).toBe(0);
    } finally {
      stop();
      s.cleanup();
    }
  });
});

describe("Wave 31B: firstLoadWatch contentKey and post-paint scheduling", () => {
  test("single-pass contentKey matches regex whitespace collapse across ASCII and Unicode spaces", () => {
    const samples = [
      "",
      "   \t\n\r  ",
      "hello world",
      "  leading\t\tand\n\nmultiple   spaces  ",
      "nbsp\u00a0here\u3000and\u2003em-space\ufeffend",
      "\u00a0\u3000",
      "line1\r\nline2\u2028line3\u2029line4",
    ];
    for (const sample of samples) {
      const el = { textContent: sample } as unknown as Element;
      expect(contentKey(el)).toBe(referenceContentKey(sample));
    }
  });

  test("watchFirstLoad defers readFrame to post-paint MessageChannel and cancels cleanly on wheel", () => {
    const rafCallbacks: Array<() => void> = [];
    const postedTasks: Array<() => void> = [];
    let closedPorts = 0;
    let queryCalls = 0;

    class FakeMessageChannel {
      port1 = {
        onmessage: null as null | (() => void),
        close: () => {
          closedPorts += 1;
        },
      };
      port2 = {
        postMessage: () => {
          postedTasks.push(() => this.port1.onmessage?.());
        },
        close: () => {
          closedPorts += 1;
        },
      };
    }

    const listeners: Array<{ type: string; run: () => void }> = [];
    const doc = {
      visibilityState: "visible",
      documentElement: {},
      getElementById: () => ({ style: { opacity: "1" } }),
      querySelector: () => {
        queryCalls += 1;
        return null;
      },
      querySelectorAll: () => [],
      addEventListener: (type: string, run: () => void) => listeners.push({ type, run }),
      removeEventListener: () => {},
    };

    const win = {
      document: doc,
      performance: { now: () => 50 },
      MessageChannel: FakeMessageChannel,
      MutationObserver: class {
        observe() {}
        disconnect() {}
      },
      requestAnimationFrame: (cb: () => void) => {
        rafCallbacks.push(cb);
        return rafCallbacks.length;
      },
      cancelAnimationFrame: () => {},
      addEventListener: (type: string, run: () => void) => listeners.push({ type, run }),
      removeEventListener: () => {},
    } as unknown as Window;

    watchFirstLoad(win, () => {});
    expect(rafCallbacks).toHaveLength(1);
    expect(queryCalls).toBe(0);

    // Running rAF queues post-paint MessageChannel without forcing synchronous readFrame inside rAF
    rafCallbacks.shift()!();
    expect(queryCalls).toBe(0);
    expect(postedTasks).toHaveLength(1);

    // User wheel ends the watch before post-paint runs -> closes channel and skips readFrame
    for (const l of listeners) if (l.type === "wheel") l.run();
    expect(closedPorts).toBe(2);
    postedTasks.shift()!();
    expect(queryCalls).toBe(0);
  });
});

describe("Wave 31B: motionTokens zero-closest cache hits", () => {
  test("documentElement and real descendant elements skip closest() while reflecting attribute changes", () => {
    const dom = new JSDOM('<!doctype html><html><body><div id="outer"><span id="inner"></span></div></body></html>', {
      pretendToBeVisual: true,
    });
    const { window } = dom;
    const doc = window.document;
    const outer = doc.getElementById("outer")!;
    const inner = doc.getElementById("inner")!;
    let computedReads = 0;
    const standardMs = `${MOTION_MS.standard}ms`;
    let value = standardMs;
    window.getComputedStyle = (() => ({
      getPropertyValue: () => {
        computedReads += 1;
        return value;
      },
    })) as unknown as typeof window.getComputedStyle;

    let closestCalls = 0;
    const origClosest = window.Element.prototype.closest;
    window.Element.prototype.closest = function (this: Element, selector: string) {
      closestCalls += 1;
      return origClosest.call(this, selector);
    };

    try {
      expect(motionToken(doc.documentElement, "--agent-motion-in", doc)).toBe(standardMs);
      expect(motionToken(doc.documentElement, "--agent-motion-in", doc)).toBe(standardMs);
      expect(motionTokens(inner, ["--agent-motion-in", "--agent-motion-move"], doc)).toEqual([standardMs, standardMs]);
      expect(motionTokens(inner, ["--agent-motion-in", "--agent-motion-move"], doc)).toEqual([standardMs, standardMs]);
      expect(closestCalls).toBe(0);
      expect(computedReads).toBe(3);

      // Ancestor attribute change invalidates cache immediately in the same task
      value = "0ms";
      outer.setAttribute("data-chat-motion", "minimal");
      expect(motionToken(inner, "--agent-motion-in", doc)).toBe("0ms");
      expect(closestCalls).toBe(0);
      expect(computedReads).toBe(4);
    } finally {
      window.Element.prototype.closest = origClosest;
      window.close();
    }
  });
});

describe("Wave 31B: O(1) pure-text-append chain and streaming hot-path guards", () => {
  test("markPureTextAppend chains across streaming chunks and textOnlyRow honors it", () => {
    const r0: AcpmuxRow = { id: "a1", version: 1, at: 1, kind: "assistant", text: "Hello", streaming: true };
    const r1: AcpmuxRow = { id: "a1", version: 2, at: 1, kind: "assistant", text: "Hello world", streaming: true };
    const r2: AcpmuxRow = { id: "a1", version: 3, at: 1, kind: "assistant", text: "Hello world!", streaming: true };
    const unrelated: AcpmuxRow = { id: "a1", version: 4, at: 1, kind: "assistant", text: "Other", streaming: true };

    markPureTextAppend(r1, r0);
    markPureTextAppend(r2, r1);
    expect(isPureTextAppend(r2, r0)).toBe(true);
    expect(isPureTextAppend(r2, r2)).toBe(true);
    expect(isPureTextAppend(unrelated, r0)).toBe(false);

    expect(textOnlyRow([r0], [r2])).toBe(0);
    expect(textOnlyRow([r0], [unrelated])).toBe(-1);
    expect(textOnlyRow([r0], [{ ...r2, at: 99 }])).toBe(-1);
  });

  test("pullRequestRowKey reuses mid-word streaming appends safely and recomputes on PR markers", () => {
    const r1: AcpmuxRow = {
      id: "a1",
      version: 1,
      at: 1,
      kind: "assistant",
      text: "See PR #12 and stream",
      streaming: true,
    };
    const r2: AcpmuxRow = {
      id: "a1",
      version: 2,
      at: 1,
      kind: "assistant",
      text: "See PR #12 and streaming",
      streaming: true,
    };
    const k1 = pullRequestRowKey(r1, true);
    const k2 = pullRequestRowKey(r2, true, r1);
    expect(k1).not.toBe("");
    expect(k2).toBe(k1);
    expect(isPureTextAppend(r2, r1)).toBe(true);

    // Extending a trailing `#1` -> `#12` MUST recompute
    const p1: AcpmuxRow = { id: "a2", version: 1, at: 1, kind: "assistant", text: "Fixed PR #1", streaming: true };
    const p2: AcpmuxRow = { id: "a2", version: 2, at: 1, kind: "assistant", text: "Fixed PR #12", streaming: true };
    const pk1 = pullRequestRowKey(p1, true);
    const pk2 = pullRequestRowKey(p2, true, p1);
    expect(pk2).not.toBe(pk1);
    expect(pk2).toContain(",12,");

    // Adding a new `#99` in delta MUST recompute
    const p3: AcpmuxRow = {
      id: "a2",
      version: 3,
      at: 1,
      kind: "assistant",
      text: "Fixed PR #12 and #99",
      streaming: true,
    };
    const pk3 = pullRequestRowKey(p3, true, p2);
    expect(pk3).not.toBe(pk2);
    expect(pk3).toContain(",99,");
  });

  test("leakedSystemMessage tail check fast-paths prose containing user while still holding leak prefixes", () => {
    const prose = `${"Normal paragraph discussing the user interface.\n".repeat(40)}The user clicks submit.`;
    expect(holdLeakedSystemMessageTail(prose)).toBe(prose);
    expect(holdLeakedSystemMessageTail("Answer\n\nuser")).toBe("Answer");
    expect(holdLeakedSystemMessageTail("Answer\nuser\nThe following is a <SYSTEM")).toBe("Answer");
    expect(holdLeakedSystemMessageTail("Answer\nThe following is a <SYSTEM")).toBe("Answer");
    expect(holdLeakedSystemMessageTail("Answer\n<SYSTEM_MESSAGE>")).toBe("Answer");
    expect(holdLeakedSystemMessageTail("Answer\n<SYSTEM_MESSAGE>\n[Message] tim")).toBe("Answer");
  });

  test("inlineParts, mentionedRepository, and latestLocalUrl fast-guards preserve exact semantics", () => {
    expect(inlineParts("Use Array<string> when a < b and <div>ok</div>")).toBeUndefined();
    expect(inlineParts("<think>\nreason\n</think>\nreply")).toEqual([
      { thought: true, text: "reason" },
      { thought: false, text: "reply" },
    ]);

    expect(mentionedRepository("# Heading\n\n## Section 2\nNo refs #0 here")).toBeUndefined();
    expect(mentionedRepository("# Heading\nSee manaflow-ai/cmux#42")).toBe("manaflow-ai/cmux");
    expect(mentionedRepository("Link https://github.com/manaflow-ai/cmux")).toBe("manaflow-ai/cmux");

    expect(latestLocalUrl(["Docs at https://example.com/guide and https://docs.rs/tokio"])).toBeUndefined();
    expect(latestLocalUrl(["Serving at http://LOCALHOST:5173/app"])).toBe("http://localhost:5173/app");
    expect(latestLocalUrl(["Ready on http://0.0.0.0:3000/"])).toBe("http://localhost:3000/");
  });
});
