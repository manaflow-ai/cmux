import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useRef } from "react";
import { createRoot } from "react-dom/client";
import {
  artifactForIdentity,
  artifactIdentity,
  chatDocuments,
  replyDocuments,
} from "../src/agent-session/acpmux/conversation/artifactVersions";
import { chipsAsLinks, chipText } from "../src/agent-session/acpmux/conversation/chipCopy";
import {
  leadingVerb,
  splitToolLabel,
  verbLeads,
  verbsCss,
} from "../src/agent-session/acpmux/conversation/toolVerbModel";
import { customizeMessage, customizeVerb } from "../src/agent-session/acpmux/customizeCommand";
import { HtmlPreview } from "../src/agent-session/acpmux/question/HtmlPreview";
import { resumeReference, shownResumeReference } from "../src/agent-session/acpmux/resumeCommand";
import { useDiffViewerWidth } from "../src/diff-viewer/useDiffViewerWidth";
import { parseSpendLimit, poolOf, spendLimitRefusal } from "../src/pages/cloud/pool";
import { cardOfHash, useCardSize } from "../src/pages/server-cards/host";
import { useLinkLanding } from "../src/pages/settings/components/linkLandingModel";
import { settlePopup } from "../src/ui/popupSettle";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";

const flushObservers = () => new Promise<void>((resolve) => setImmediate(resolve));

describe("PR #2at parked-tab popupSettle, diffWidth, serverCards, HtmlPreview, linkLanding", () => {
  let dom: JSDOM;
  let savedGlobals: Record<string, unknown>;
  let nextFrameId: number;
  let queuedFrames: Map<number, FrameRequestCallback>;
  let cancelledIds: number[];
  let resizeCallbacks: Array<{ cb: ResizeObserverCallback; targets: Set<Element> }>;

  beforeEach(() => {
    dom = new JSDOM("<!doctype html><html><body></body></html>");
    nextFrameId = 1;
    queuedFrames = new Map();
    cancelledIds = [];
    resizeCallbacks = [];
    savedGlobals = {
      window: globalThis.window,
      document: globalThis.document,
      Element: globalThis.Element,
      HTMLElement: globalThis.HTMLElement,
      HTMLButtonElement: globalThis.HTMLButtonElement,
      Node: globalThis.Node,
      Event: globalThis.Event,
      CustomEvent: globalThis.CustomEvent,
      MutationObserver: globalThis.MutationObserver,
      DOMParser: globalThis.DOMParser,
      ResizeObserver: globalThis.ResizeObserver,
      getComputedStyle: globalThis.getComputedStyle,
      requestAnimationFrame: globalThis.requestAnimationFrame,
      cancelAnimationFrame: globalThis.cancelAnimationFrame,
      IS_REACT_ACT_ENVIRONMENT: (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT,
    };

    const raf = (cb: FrameRequestCallback): number => {
      const id = nextFrameId++;
      queuedFrames.set(id, cb);
      return id;
    };
    const caf = (id: number): void => {
      if (queuedFrames.delete(id)) cancelledIds.push(id);
    };

    class MockResizeObserver {
      private entry: { cb: ResizeObserverCallback; targets: Set<Element> };
      constructor(cb: ResizeObserverCallback) {
        this.entry = { cb, targets: new Set() };
        resizeCallbacks.push(this.entry);
      }
      observe(target: Element) {
        this.entry.targets.add(target);
      }
      unobserve(target: Element) {
        this.entry.targets.delete(target);
      }
      disconnect() {
        this.entry.targets.clear();
      }
    }

    Object.assign(dom.window, {
      requestAnimationFrame: raf,
      cancelAnimationFrame: caf,
      ResizeObserver: MockResizeObserver,
    });
    Object.assign(globalThis, {
      window: dom.window,
      document: dom.window.document,
      Element: dom.window.Element,
      HTMLElement: dom.window.HTMLElement,
      HTMLButtonElement: dom.window.HTMLButtonElement,
      Node: dom.window.Node,
      Event: dom.window.Event,
      CustomEvent: dom.window.CustomEvent,
      MutationObserver: dom.window.MutationObserver,
      DOMParser: dom.window.DOMParser,
      ResizeObserver: MockResizeObserver,
      getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
      requestAnimationFrame: raf,
      cancelAnimationFrame: caf,
      IS_REACT_ACT_ENVIRONMENT: true,
    });
  });

  afterEach(() => {
    for (const [key, value] of Object.entries(savedGlobals)) {
      if (value === undefined) delete (globalThis as Record<string, unknown>)[key];
      else (globalThis as Record<string, unknown>)[key] = value;
    }
    dom.window.close();
  });

  const runQueuedFrames = () => {
    const entries = [...queuedFrames.entries()];
    queuedFrames.clear();
    for (const [, cb] of entries) cb(0);
  };

  const fireResize = (target: Element, width = 0) => {
    for (const { cb, targets } of resizeCallbacks) {
      if (targets.has(target)) {
        cb([{ target, contentRect: { width } } as ResizeObserverEntry], {} as ResizeObserver);
      }
    }
  };

  test("settlePopup registers passive resize, cancels queued rAF on hide, suppresses parked resize, and settles on reveal", async () => {
    let resizePassive: boolean | undefined;
    const origAdd = dom.window.addEventListener.bind(dom.window);
    dom.window.addEventListener = ((
      type: string,
      listener: EventListenerOrEventListenerObject,
      options?: boolean | AddEventListenerOptions,
    ) => {
      if (type === "resize" && typeof options === "object" && options !== null) resizePassive = options.passive;
      return origAdd(type, listener, options);
    }) as typeof dom.window.addEventListener;

    const popup = dom.window.document.createElement("div");
    let rectReads = 0;
    popup.getBoundingClientRect = () => {
      rectReads++;
      return { width: 240, height: 120 } as DOMRect;
    };
    dom.window.document.body.append(popup);

    const stop = settlePopup(popup);
    expect(resizePassive).toBe(true);
    expect(queuedFrames.size).toBe(1);

    // Park before the 2-frame settle chain finishes: frame must be cancelled.
    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
    await flushObservers();
    expect(queuedFrames.size).toBe(0);
    expect(cancelledIds.length).toBe(1);

    // ResizeObserver delivery while parked must skip layout reads and not queue frames.
    fireResize(popup, 260);
    expect(rectReads).toBe(0);
    expect(queuedFrames.size).toBe(0);

    // Reveal re-arms and settles after 2 animation frames.
    dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    await flushObservers();
    expect(queuedFrames.size).toBe(1);
    runQueuedFrames();
    expect(queuedFrames.size).toBe(1);
    runQueuedFrames();
    expect(popup.hasAttribute("data-popup-settled")).toBe(true);

    stop();
  });

  test("useDiffViewerWidth defers parked resize notifications and catches up on reveal", async () => {
    const widths: number[] = [];
    let currentWidth = 900;
    let viewerEl: HTMLDivElement | null = null;

    function DiffHarness() {
      const ref = useRef<HTMLDivElement | null>(null);
      useDiffViewerWidth(ref, (w) => widths.push(w));
      return (
        <div
          ref={(el) => {
            ref.current = el;
            viewerEl = el;
            if (el) {
              Object.defineProperty(el, "clientWidth", { configurable: true, get: () => currentWidth });
            }
          }}
        />
      );
    }

    const host = dom.window.document.createElement("div");
    dom.window.document.body.append(host);
    const root = createRoot(host);

    await act(async () => {
      root.render(<DiffHarness />);
    });
    expect(widths).toEqual([900]);

    // Park tab and fire resize: must not notify while parked.
    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
    await flushObservers();
    currentWidth = 520;
    await act(async () => {
      fireResize(viewerEl!, 520);
    });
    expect(widths).toEqual([900]);

    // Reveal catches up with latest width.
    await act(async () => {
      dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      await flushObservers();
    });
    expect(widths).toEqual([900, 520]);

    await act(async () => {
      root.unmount();
    });
  });

  test("useCardSize defers parked resize IPC calls and catches up on reveal; cardOfHash extracts route", async () => {
    expect(cardOfHash("#/server-panel")).toBe("server-panel");
    expect(cardOfHash("#/settings/extra")).toBe("settings");
    expect(cardOfHash("#invalid")).toBeNull();

    const calls: Array<{ op: string; params: unknown }> = [];
    const client = {
      call: async (op: string, params: unknown) => {
        calls.push({ op, params });
        return null;
      },
      on: () => () => {},
    };
    let width = 320;
    let height = 200;
    let cardEl: HTMLDivElement | null = null;

    function CardHarness() {
      const ref = useRef<HTMLDivElement | null>(null);
      useCardSize(client as never, "server-panel", ref);
      return (
        <div
          ref={(el) => {
            ref.current = el;
            cardEl = el;
            if (el) {
              Object.defineProperties(el, {
                offsetWidth: { configurable: true, get: () => width },
                offsetHeight: { configurable: true, get: () => height },
              });
            }
          }}
        />
      );
    }

    const host = dom.window.document.createElement("div");
    dom.window.document.body.append(host);
    const root = createRoot(host);

    await act(async () => {
      root.render(<CardHarness />);
    });
    expect(calls.length).toBe(1);

    // Park tab and resize: no IPC call while parked.
    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
    await flushObservers();
    height = 280;
    fireResize(cardEl!);
    expect(calls.length).toBe(1);

    // Reveal catches up once.
    dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    await flushObservers();
    expect(calls.length).toBe(2);
    expect(calls[1]!.params).toEqual({ card: "server-panel", width: 320, height: 280 });

    await act(async () => {
      root.unmount();
    });
  });

  test("HtmlPreview defers parked load and resize measurements and catches up on reveal", async () => {
    const host = dom.window.document.createElement("div");
    dom.window.document.body.append(host);
    const root = createRoot(host);

    await act(async () => {
      root.render(<HtmlPreview html="<p>Hello</p>" title="Preview" />);
    });

    const iframe = host.querySelector("iframe") as HTMLIFrameElement;
    expect(iframe).toBeTruthy();
    let docHeight = 180;
    let rectReads = 0;
    Object.defineProperty(iframe, "clientWidth", { configurable: true, get: () => 300 });
    Object.defineProperty(iframe, "contentDocument", {
      configurable: true,
      get: () => ({
        documentElement: {
          getBoundingClientRect: () => {
            rectReads++;
            return { height: docHeight } as DOMRect;
          },
        },
      }),
    });

    // Park tab and trigger load + resize: must defer layout reads.
    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
    await flushObservers();
    await act(async () => {
      iframe.dispatchEvent(new dom.window.Event("load"));
      fireResize(iframe, 300);
    });
    expect(rectReads).toBe(0);

    // Reveal catches up and resizes the iframe.
    await act(async () => {
      dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      await flushObservers();
    });
    expect(rectReads).toBe(1);
    expect(iframe.style.height).toBe("180px");

    await act(async () => {
      root.unmount();
    });
  });

  test("useLinkLanding defers parked hold-resize scrollIntoView calls and catches up on reveal", async () => {
    const doc = dom.window.document;
    const content = doc.createElement("div");
    content.className = "content";
    const section = doc.createElement("div");
    section.className = "section";
    const target = doc.createElement("div");
    target.setAttribute("data-row-key", "theme");
    let scrollCalls = 0;
    target.scrollIntoView = () => {
      scrollCalls++;
    };
    section.append(target);
    content.append(section);
    doc.body.append(content);

    function LandingHarness() {
      useLinkLanding('[data-row-key="theme"]', true, true);
      return null;
    }

    const host = doc.createElement("div");
    doc.body.append(host);
    const root = createRoot(host);

    await act(async () => {
      root.render(<LandingHarness />);
    });
    expect(scrollCalls).toBe(1);

    // Park tab and trigger resize on content root: must not call scrollIntoView while parked.
    doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
    await flushObservers();
    fireResize(content);
    expect(scrollCalls).toBe(1);

    // Reveal catches up once.
    doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    await flushObservers();
    expect(scrollCalls).toBe(2);

    await act(async () => {
      root.unmount();
    });
  });

  test("chipCopy chipsAsLinks and chipText handle chips and shadow-root code without spread allocations", () => {
    const doc = dom.window.document;
    const wrap = doc.createElement("div");
    wrap.innerHTML = 'See <a data-cmux-link="1" href="cmux://chat/1">Chat Title</a> now';
    chipsAsLinks(wrap);
    expect(wrap.textContent).toBe("See cmux://chat/1 now");

    const container = doc.createElement("div");
    container.innerHTML = 'Before <a data-cmux-link="1" href="cmux://ws/42">Workspace</a> after';
    doc.body.append(container);
    const range = doc.createRange();
    range.selectNodeContents(container);
    const sel = {
      rangeCount: 0,
      anchorNode: null,
      anchorOffset: 0,
      focusNode: null,
      focusOffset: 0,
      current: "",
      setBaseAndExtent(start: Node, startOffset: number, end: Node, endOffset: number) {
        const r = doc.createRange();
        r.setStart(start, startOffset);
        r.setEnd(end, endOffset);
        this.current = r.toString();
      },
      removeAllRanges() {},
      toString() {
        return this.current;
      },
    };
    Object.defineProperty(doc, "getSelection", { configurable: true, value: () => sel });
    expect(chipText(range)).toBe("Before cmux://ws/42 after");
  });
});

describe("PR #2at hoisted regex & generator-free hot-path helpers", () => {
  test("artifactVersions replyDocuments, artifactForIdentity, and chatDocuments preserve order without generator", () => {
    const md = [
      "Intro",
      "",
      "> ```html",
      "> <!doctype html><html><head><title>Doc One</title></head><body><p>hi</p></body></html>",
      "> ```",
      "",
      "- Graphic:",
      "",
      "  ```svg",
      '  <svg xmlns="http://www.w3.org/2000/svg"><title>Icon</title><circle r="4"/></svg>',
      "  ```",
    ].join("\n");
    const docs = replyDocuments({ text: md });
    expect(docs.length).toBe(2);
    expect(docs[0]!.kind).toBe("html");
    expect(docs[1]!.kind).toBe("svg");

    const rows = [{ id: "r1", version: 2, kind: "assistant", text: md }];
    expect(chatDocuments(rows).length).toBe(2);
    const found = artifactForIdentity(rows, artifactIdentity("r1", "1.q.0"), 1);
    expect(found?.kind).toBe("html");
    expect(artifactForIdentity(rows, artifactIdentity("r1", "1.q.0"), 2)).toBeUndefined();
  });

  test("customizeCommand customizeVerb and customizeMessage preserve verb parsing", () => {
    expect(customizeVerb("")).toBe("cmux customize status");
    expect(customizeVerb("undo #4")).toBe("cmux customize rollback 4");
    expect(customizeVerb("history")).toBe("cmux customize generations");
    expect(customizeVerb("try night-owl 15")).toBe("cmux customize try night-owl --minutes 15");
    expect(customizeVerb("save night-owl warm dark")).toBe("cmux customize save night-owl 'warm dark'");
    expect(customizeVerb("use a darker theme")).toBeUndefined();
    expect(customizeMessage("/customize status")).toContain("cmux customize status");
    expect(customizeMessage("hello")).toBeUndefined();
  });

  test("cloud/pool spendLimitRefusal, poolOf, and parseSpendLimit", () => {
    expect(spendLimitRefusal({ code: "cmux.cloud.forbidden" })).toBe("forbidden");
    expect(spendLimitRefusal({ upstream_code: "cloud.spend_limit.plan_required" })).toBe("plan_required");
    expect(spendLimitRefusal({ code: "cloud.spend_limit_off" })).toBe("off");
    expect(spendLimitRefusal({ code: "cloud.spend_limit.invalid" })).toBe("invalid");
    expect(spendLimitRefusal(null)).toBeUndefined();

    expect(
      poolOf({
        pool: {
          included_minutes: 100,
          used_minutes: 50,
          percent: 50,
          warning: null,
          overage_minutes: 0,
          overage_usd: 0,
          spend_limit_usd: 10,
          may_run: true,
        },
      } as never),
    ).toBeDefined();
    expect(poolOf({ pool: { included_minutes: Number.NaN } } as never)).toBeUndefined();

    expect(parseSpendLimit("$1,250.559")).toBe(1250.55);
    expect(parseSpendLimit("0")).toBe(0);
    expect(parseSpendLimit("99999")).toBeNull();
    expect(parseSpendLimit("abc")).toBeNull();
  });

  test("resumeCommand resumeReference and shownResumeReference", () => {
    const uuid = "920ab030-1234-4567-89ab-cdef01234567";
    expect(resumeReference(`/resume ${uuid}`)).toBe(uuid);
    expect(resumeReference(`"${uuid}"`)).toBe(uuid);
    expect(resumeReference(`claude --resume=${uuid}`)).toBe(uuid);
    expect(resumeReference(`claude -r ${uuid}`)).toBe(uuid);
    expect(resumeReference(`codex resume --full-auto ${uuid}`)).toBe(uuid);
    expect(resumeReference(`line1\n${uuid}`)).toBeUndefined();
    expect(shownResumeReference(uuid)).toBe("920ab030…");
    expect(shownResumeReference("/tmp/sessions/chat-alpha.jsonl")).toBe("chat-alpha.jsonl");
  });

  test("toolVerbModel splitToolLabel, verbLeads, leadingVerb, and verbsCss", () => {
    expect(splitToolLabel("Ran git status")).toEqual({ verb: "Ran", subject: "git status" });
    expect(splitToolLabel("singleword")).toBeUndefined();
    expect(verbLeads((_k, v) => `Ran ${v?.command}`)).toBe(true);
    expect(verbLeads((_k, v) => `${v?.command} を実行しました`)).toBe(false);
    expect(leadingVerb("Edited ")).toBe("Edited");
    expect(leadingVerb("Edited")).toBeUndefined();
    expect(verbsCss(["Ran", 'Quoted "x"'])).toBe('"Ran\\A Quoted \\"x\\""');
  });
});
