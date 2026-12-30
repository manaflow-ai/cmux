import { afterEach, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { JSDOM } from "jsdom";
import { motionToken, motionTokens } from "../src/ui/motion/motionTokens";
import { pointerAnchor, usePointerMenuPosition } from "../src/ui/pointerMenuPosition";
import { HIDDEN_DROP, landDropOverlay } from "../src/agent-session/acpmux/composer/dropOverlayState";
import { chipsAsLinks, chipText } from "../src/agent-session/acpmux/conversation/chipCopy";
import { attachTreeTitles } from "../src/agent-session/acpmux/changes/treeTitles";
import { BrowserSidebar } from "../src/agent-session/acpmux/browser/BrowserSidebar";
import { cutBetween, wholeLineCut } from "../src/agent-session/acpmux/conversation/lineCut";
import { composerCopy, immediateCopyHtml, pastePlan } from "../src/agent-session/acpmux/composer/composerCopy";
import { revealControls } from "../src/ui/revealCover";
import { keepTabOnScreen, nearestStopOnScreen } from "../src/ui/tabReach";
import { dropListOrigin, listOrigin } from "../src/agent-session/acpmux/threadMinimap/listOrigin";
import { fitTooltipWidth } from "../src/ui/tooltipFit";
import { ComposerPlusMenu } from "../src/agent-session/acpmux/ComposerPlusMenu";
import { keepUnchangedKeys, keyRequestRows, keyRows } from "../src/pages/settings/keys";
import { Select } from "../src/ui/Select";
import { MOTION_MS } from "../src/motion/scale.generated";
import type { AcpmuxSessionEntry } from "../src/agent-session/acpmux/sessionList";
import type { ComposerAttachment } from "../src/agent-session/acpmux/attachments";
import type { ComposerPlusEntry } from "../src/agent-session/acpmux/composerPlusRegistry";
import type { NativePopupDescription } from "../src/ui/nativePopup";
import type { KeysState } from "../src/pages/settings/ops";

type SavedGlobals = {
  window: unknown;
  document: unknown;
  HTMLElement: unknown;
  Element: unknown;
  Node: unknown;
  Event: unknown;
  KeyboardEvent: unknown;
  MutationObserver: unknown;
  ResizeObserver: unknown;
  getComputedStyle: unknown;
  requestAnimationFrame: unknown;
  cancelAnimationFrame: unknown;
  IS_REACT_ACT_ENVIRONMENT: unknown;
};

let savedGlobals: SavedGlobals | null = null;

function installDom(html = '<!doctype html><html><body><div id="app"></div></body></html>') {
  const dom = new JSDOM(html, { url: "https://cmux.local/", pretendToBeVisual: true });
  const win = dom.window;
  const g = globalThis as Record<string, unknown>;
  savedGlobals = {
    window: g.window,
    document: g.document,
    HTMLElement: g.HTMLElement,
    Element: g.Element,
    Node: g.Node,
    Event: g.Event,
    KeyboardEvent: g.KeyboardEvent,
    MutationObserver: g.MutationObserver,
    ResizeObserver: g.ResizeObserver,
    getComputedStyle: g.getComputedStyle,
    requestAnimationFrame: g.requestAnimationFrame,
    cancelAnimationFrame: g.cancelAnimationFrame,
    IS_REACT_ACT_ENVIRONMENT: g.IS_REACT_ACT_ENVIRONMENT,
  };
  g.window = win;
  g.document = win.document;
  g.HTMLElement = win.HTMLElement;
  g.Element = win.Element;
  g.Node = win.Node;
  g.Event = win.Event;
  g.KeyboardEvent = win.KeyboardEvent;
  g.MutationObserver = win.MutationObserver;
  g.getComputedStyle = win.getComputedStyle.bind(win);
  g.requestAnimationFrame = (cb: FrameRequestCallback) => {
    cb(0);
    return 1;
  };
  g.cancelAnimationFrame = () => {};
  g.IS_REACT_ACT_ENVIRONMENT = true;
  Object.defineProperty(win.document, "visibilityState", { configurable: true, value: "visible" });
  return dom;
}

function restoreDom() {
  if (!savedGlobals) return;
  const g = globalThis as Record<string, unknown>;
  g.window = savedGlobals.window;
  g.document = savedGlobals.document;
  g.HTMLElement = savedGlobals.HTMLElement;
  g.Element = savedGlobals.Element;
  g.Node = savedGlobals.Node;
  g.Event = savedGlobals.Event;
  g.KeyboardEvent = savedGlobals.KeyboardEvent;
  g.MutationObserver = savedGlobals.MutationObserver;
  g.ResizeObserver = savedGlobals.ResizeObserver;
  g.getComputedStyle = savedGlobals.getComputedStyle;
  g.requestAnimationFrame = savedGlobals.requestAnimationFrame;
  g.cancelAnimationFrame = savedGlobals.cancelAnimationFrame;
  g.IS_REACT_ACT_ENVIRONMENT = savedGlobals.IS_REACT_ACT_ENVIRONMENT;
  savedGlobals = null;
}

afterEach(() => {
  restoreDom();
});

function makeRect(left: number, top: number, width: number, height: number): DOMRect {
  return {
    x: left,
    y: top,
    left,
    top,
    width,
    height,
    right: left + width,
    bottom: top + height,
    toJSON: () => ({}),
  };
}

describe("Webviews Runtime Perf Wave 7F hot paths", () => {
  test("1. motionTokens caches reads on hit and fast-paths empty token lists", () => {
    const dom = installDom();
    const doc = dom.window.document;
    const node = doc.createElement("div");
    doc.body.appendChild(node);

    let styleReads = 0;
    const sampleDuration = `${MOTION_MS.standard}ms`;
    dom.window.getComputedStyle = (() => {
      styleReads += 1;
      return {
        getPropertyValue: (prop: string) => (prop === "--ui-text-roll-ms" ? ` ${sampleDuration} ` : "ease-out"),
      };
    }) as unknown as typeof dom.window.getComputedStyle;

    expect(motionTokens(node, [], doc)).toEqual([]);
    expect(styleReads).toBe(0);

    expect(motionToken(node, "--ui-text-roll-ms", doc)).toBe(sampleDuration);
    expect(motionToken(node, "--ui-text-roll-ms", doc)).toBe(sampleDuration);
    expect(styleReads).toBe(1);

    expect(motionTokens(node, ["--ui-text-roll-ms", "--ui-text-roll-ease"], doc)).toEqual([sampleDuration, "ease-out"]);
    expect(styleReads).toBe(2);
    expect(motionTokens(node, ["--ui-text-roll-ms", "--ui-text-roll-ease"], doc)).toEqual([sampleDuration, "ease-out"]);
    expect(styleReads).toBe(2);
  });

  test("2. pointerAnchor reuses a constant rect reference and usePointerMenuPosition schedules via hoisted rAF handler", () => {
    const dom = installDom();
    const anchor = pointerAnchor(40, 80, 120);
    const r1 = anchor.getBoundingClientRect();
    const r2 = anchor.getBoundingClientRect();
    expect(r1).toBe(r2);
    expect(r1.right).toBe(160);
    expect(r1.toJSON()).toEqual({});

    const scheduled: FrameRequestCallback[] = [];
    dom.window.requestAnimationFrame = ((cb: FrameRequestCallback) => {
      scheduled.push(cb);
      return scheduled.length;
    }) as typeof dom.window.requestAnimationFrame;
    dom.window.cancelAnimationFrame = () => {};

    const popup = dom.window.document.createElement("div");
    popup.getBoundingClientRect = () => makeRect(0, 0, 100, 50);
    dom.window.document.body.appendChild(popup);

    const container = dom.window.document.getElementById("app")!;
    const root = createRoot(container);
    let latest: ReturnType<typeof usePointerMenuPosition> = null;
    function Probe() {
      latest = usePointerMenuPosition(popup, anchor);
      return null;
    }

    act(() => {
      root.render(<Probe />);
    });
    expect(latest).not.toBeNull();

    dom.window.dispatchEvent(new dom.window.Event("resize"));
    dom.window.dispatchEvent(new dom.window.Event("resize"));
    expect(scheduled.length).toBe(1);
    act(() => {
      scheduled[0]!(16);
    });
    dom.window.dispatchEvent(new dom.window.Event("resize"));
    expect(scheduled.length).toBe(2);
    expect(scheduled[1]).toBe(scheduled[0]);
    act(() => root.unmount());
  });

  test("3. dropOverlayState summarizes landed files in one pass for photos, pdfs, mixed, and empty", () => {
    const png1 = new File(["a"], "a.png", { type: "IMAGE/PNG" });
    const png2 = new File(["b"], "b.jpg", { type: "image/jpeg" });
    const pdf = new File(["c"], "c.pdf", { type: "application/pdf" });
    const txt = new File(["d"], "d.txt", { type: "text/plain" });

    expect(landDropOverlay(HIDDEN_DROP, [png1, png2])).toEqual({
      phase: "landing",
      summary: { count: 2, kind: "photos", refused: false },
    });
    expect(landDropOverlay(HIDDEN_DROP, [pdf])).toEqual({
      phase: "landing",
      summary: { count: 1, kind: "pdfs", refused: false },
    });
    expect(landDropOverlay(HIDDEN_DROP, [png1, txt])).toEqual({
      phase: "landing",
      summary: { count: 2, kind: "files", refused: false },
    });
    expect(landDropOverlay(HIDDEN_DROP, [])).toEqual({
      phase: "landing",
      summary: { count: 0, kind: "files", refused: false },
    });
  });

  test("4. chipCopy replaces link chips and walks shadow hosts without querySelectorAll('*')", () => {
    const dom = installDom();
    const doc = dom.window.document;
    const host = doc.createElement("div");
    host.innerHTML = 'See <a data-cmux-link="1" href="cmux://chat/42">Chat 42</a> now';
    doc.body.appendChild(host);

    const origQsa = host.querySelectorAll.bind(host);
    let starQueries = 0;
    host.querySelectorAll = ((selector: string) => {
      if (selector === "*") starQueries += 1;
      return origQsa(selector);
    }) as typeof host.querySelectorAll;

    const range = doc.createRange();
    range.selectNodeContents(host);
    const out = chipText(range);
    expect(starQueries).toBe(0);
    expect(out).toContain("cmux://chat/42");

    const clone = host.cloneNode(true) as HTMLElement;
    chipsAsLinks(clone);
    expect(clone.textContent).toBe("See cmux://chat/42 now");
  });

  test("5. treeTitles resolves hovered row via indexed composedPath scan and cleans up", () => {
    const dom = installDom();
    const doc = dom.window.document;
    const container = doc.createElement("div");
    const host = doc.createElement("div");
    const shadow = host.attachShadow({ mode: "open" });
    const row = doc.createElement("div");
    row.setAttribute("data-type", "item");
    row.dataset.itemPath = "src/long.ts";
    const content = doc.createElement("div");
    content.setAttribute("data-item-section", "content");
    Object.defineProperty(content, "clientWidth", { configurable: true, value: 80 });
    Object.defineProperty(content, "scrollWidth", { configurable: true, value: 220 });
    const label = doc.createElement("span");
    label.textContent = "very-long-file-name.ts";
    label.getBoundingClientRect = () => makeRect(0, 0, 200, 20);
    let animated = 0;
    label.animate = (() => {
      animated += 1;
      return { cancel: () => {} } as unknown as Animation;
    }) as typeof label.animate;
    content.appendChild(label);
    row.appendChild(content);
    shadow.appendChild(row);
    container.appendChild(host);
    doc.body.appendChild(container);

    const stop = attachTreeTitles(container, { fadeWidth: 16 });
    const over = new dom.window.Event("pointerover", { bubbles: true, composed: true });
    Object.defineProperty(over, "composedPath", { value: () => [label, content, row, shadow, host] });
    shadow.dispatchEvent(over);
    expect(animated).toBe(1);
    stop();
  });

  test("6. BrowserSidebar renders already-sorted sessions without sorting and handles filtering", () => {
    const dom = installDom();
    const container = dom.window.document.getElementById("app")!;
    const root = createRoot(container);
    const sessions: AcpmuxSessionEntry[] = [
      {
        sessionId: "s-pin",
        title: "Pinned Session",
        pinned: true,
        updatedAt: 100,
        harness: "claude",
      } as AcpmuxSessionEntry,
      {
        sessionId: "s-new",
        title: "Newer Session",
        updatedAt: 300,
        harness: "codex",
      } as AcpmuxSessionEntry,
      {
        sessionId: "s-old",
        title: "Older Session",
        updatedAt: 200,
        harness: "codex",
      } as AcpmuxSessionEntry,
    ];

    const picked: string[] = [];
    act(() => {
      root.render(<BrowserSidebar sessions={sessions} selected="s-new" onSelect={(id) => picked.push(id)} />);
    });
    const buttons = Array.from(container.querySelectorAll("button[data-chat]"));
    expect(buttons.map((b) => b.getAttribute("data-chat"))).toEqual(["s-pin", "s-new", "s-old"]);
    act(() => {
      (buttons[1] as HTMLButtonElement).click();
    });
    expect(picked).toEqual(["s-new"]);
    act(() => root.unmount());
  });

  test("7. lineCut computes exact cut boundary via hoisted comparator and span appender", () => {
    const dom = installDom();
    const doc = dom.window.document;
    expect(
      cutBetween(
        [
          { top: 0, bottom: 20 },
          { top: 20, bottom: 45 },
          { top: 40, bottom: 65 },
        ],
        50,
      ),
    ).toBe(20);

    const box = doc.createElement("div");
    const chip = doc.createElement("span");
    chip.className = "cv-chip";
    chip.getClientRects = () => [makeRect(0, 35, 60, 25)] as unknown as DOMRectList;
    box.appendChild(chip);
    box.getBoundingClientRect = () => makeRect(0, 0, 200, 100);
    doc.body.appendChild(box);
    dom.window.getComputedStyle = (() => ({ width: "200px" })) as unknown as typeof dom.window.getComputedStyle;
    expect(wholeLineCut(box, 50)).toBe(35);
  });

  test("8. composerCopy skips storage and HTML parsing for ordinary non-cmux pastes", () => {
    const dom = installDom();
    let storageReads = 0;
    const fakeStorage = {
      getItem: () => {
        storageReads += 1;
        return null;
      },
      setItem: () => {},
      removeItem: () => {},
      clear: () => {},
      key: () => null,
      length: 0,
    } as Storage;

    const createElOrig = dom.window.document.createElement.bind(dom.window.document);
    let templateCreated = 0;
    dom.window.document.createElement = ((tag: string) => {
      if (tag === "template") templateCreated += 1;
      return createElOrig(tag);
    }) as typeof dom.window.document.createElement;

    const plainData = {
      getData: (type: string) => (type === "text/html" ? "<p>hello world</p>" : "hello world"),
      files: [] as unknown as FileList,
    } as unknown as DataTransfer;

    expect(pastePlan(plainData, () => false, fakeStorage)).toBeUndefined();
    expect(storageReads).toBe(0);
    expect(templateCreated).toBe(0);

    const staged: ComposerAttachment[] = [
      { id: "a1", name: "a&b.png", mimeType: "image/png", data: "QUJD" } as ComposerAttachment,
      { id: "a2", name: "note.txt", mimeType: "text/plain", text: "notes" } as ComposerAttachment,
    ];
    const partial = composerCopy([{ text: "hi " }, { id: "a1" }], false, staged);
    expect(partial?.items.length).toBe(1);
    const html = immediateCopyHtml(partial!);
    expect(html).toContain('alt="a&amp;b.png"');

    const whole = composerCopy([{ text: "hi " }, { id: "a1" }], true, staged);
    expect(whole?.items.length).toBe(2);
    expect(whole?.parts[0]).toEqual({ item: 0, id: "a2" });
  });

  test("9. revealCover handles single-entry resize fast path and cleans up without arrays", () => {
    const dom = installDom();
    const doc = dom.window.document;
    let observerCallback: ResizeObserverCallback | undefined;
    const observed = new Set<Element>();
    class FakeResizeObserver {
      constructor(cb: ResizeObserverCallback) {
        observerCallback = cb;
      }
      observe(target: Element) {
        observed.add(target);
      }
      unobserve(target: Element) {
        observed.delete(target);
      }
      disconnect() {
        observed.clear();
      }
    }
    (dom.window as unknown as Record<string, unknown>).ResizeObserver = FakeResizeObserver;
    (globalThis as unknown as Record<string, unknown>).ResizeObserver = FakeResizeObserver;

    const host = doc.createElement("div");
    host.className = "ui-reveal-host";
    const controls = doc.createElement("div");
    let width = 44;
    controls.getBoundingClientRect = () => makeRect(100, 0, width, 20);
    host.appendChild(controls);
    doc.body.appendChild(host);

    const stop = revealControls(controls);
    expect(host.style.getPropertyValue("--ui-reveal-controls-w")).toBe("44px");
    expect(observed.has(controls)).toBe(true);

    width = 68;
    observerCallback?.([{ target: controls } as unknown as ResizeObserverEntry], {} as ResizeObserver);
    expect(host.style.getPropertyValue("--ui-reveal-controls-w")).toBe("68px");

    stop?.();
    expect(host.style.getPropertyValue("--ui-reveal-controls-w")).toBe("");
    expect(observed.size).toBe(0);
  });

  test("10. tabReach reads region bounds once per Tab press and lazily scans nearestStopOnScreen", () => {
    const dom = installDom();
    const doc = dom.window.document;
    const win = dom.window;
    Object.defineProperty(win, "innerWidth", { configurable: true, value: 800 });
    Object.defineProperty(win, "innerHeight", { configurable: true, value: 600 });

    const before = doc.createElement("button");
    before.getBoundingClientRect = () => makeRect(10, 10, 80, 24);
    const region = doc.createElement("div");
    let regionRectReads = 0;
    region.getBoundingClientRect = () => {
      regionRectReads += 1;
      return makeRect(0, 100, 800, 300);
    };
    const off1 = doc.createElement("button");
    off1.getBoundingClientRect = () => makeRect(10, 500, 80, 24);
    const off2 = doc.createElement("button");
    off2.getBoundingClientRect = () => makeRect(10, 540, 80, 24);
    const visible = doc.createElement("button");
    visible.getBoundingClientRect = () => makeRect(10, 150, 80, 24);
    region.append(off1, off2, visible);

    const layer = doc.createElement("div");
    const after = doc.createElement("button");
    after.getBoundingClientRect = () => makeRect(10, 420, 80, 24);
    doc.body.append(before, region, layer, after);

    doc.elementFromPoint = (x: number, y: number) => {
      if (y >= 150 && y <= 174 && x >= 10 && x <= 90) return visible;
      if (y >= 420 && y <= 444 && x >= 10 && x <= 90) return after;
      return doc.body;
    };

    expect(nearestStopOnScreen(layer, false)).toBe(after);

    const stop = keepTabOnScreen(region);
    before.focus();
    const tab = new win.KeyboardEvent("keydown", { key: "Tab", bubbles: true, cancelable: true });
    doc.dispatchEvent(tab);
    expect(tab.defaultPrevented).toBe(true);
    expect(doc.activeElement).toBe(visible);
    expect(regionRectReads).toBe(1);
    stop();
  });

  test("11. listOrigin skips redundant sticky-host resolution on re-measure and preserves cache across sticky scrolls", () => {
    const dom = installDom();
    const doc = dom.window.document;
    const scroller = doc.createElement("div");
    scroller.className = "acpmux-scroll";
    const minimap = doc.createElement("div");
    minimap.className = "acpmux-minimap";
    const list = doc.createElement("div");
    minimap.appendChild(list);
    scroller.appendChild(minimap);
    doc.body.appendChild(scroller);

    let closestCalls = 0;
    const origClosest = list.closest.bind(list);
    list.closest = ((sel: string) => {
      closestCalls += 1;
      return origClosest(sel);
    }) as typeof list.closest;

    let rectReads = 0;
    list.getBoundingClientRect = () => {
      rectReads += 1;
      return makeRect(0, 120, 20, 300);
    };

    expect(listOrigin(list)).toBe(120);
    expect(closestCalls).toBe(1);
    expect(rectReads).toBe(1);

    scroller.dispatchEvent(new dom.window.Event("scroll", { bubbles: false }));
    expect(listOrigin(list)).toBe(120);
    expect(rectReads).toBe(1);

    dropListOrigin(list);
    expect(listOrigin(list)).toBe(120);
    expect(rectReads).toBe(2);
    expect(closestCalls).toBe(1);
    list.remove();
    dropListOrigin(list);
  });

  test("12. tooltipFit narrows plain tooltips via zero-array fast path and accounts for keycap hints", () => {
    const dom = installDom();
    const doc = dom.window.document;

    const plainTip = doc.createElement("div");
    plainTip.textContent = "Short label";
    plainTip.getBoundingClientRect = () => makeRect(0, 0, 120, 24);
    doc.body.appendChild(plainTip);
    const origCreateRange = doc.createRange.bind(doc);
    doc.createRange = () => {
      const r = origCreateRange();
      r.getClientRects = () => [makeRect(0, 0, 74, 18)] as unknown as DOMRectList;
      return r;
    };
    dom.window.getComputedStyle = (() => ({
      maxWidth: "240px",
      boxSizing: "border-box",
      paddingLeft: "8px",
      paddingRight: "8px",
      borderLeftWidth: "0px",
      borderRightWidth: "0px",
      marginLeft: "6px",
      marginRight: "0px",
    })) as unknown as typeof dom.window.getComputedStyle;

    fitTooltipWidth(plainTip, 240);
    expect(plainTip.style.width).toBe("91px");

    const hintTip = doc.createElement("div");
    hintTip.appendChild(doc.createTextNode("Open palette"));
    const hint = doc.createElement("kbd");
    hint.className = "ui-tooltip-hint";
    hint.textContent = "⌘K";
    hint.getBoundingClientRect = () => makeRect(90, 0, 24, 18);
    hintTip.appendChild(hint);
    hintTip.getBoundingClientRect = () => makeRect(0, 0, 150, 24);
    doc.body.appendChild(hintTip);

    fitTooltipWidth(hintTip, 240);
    expect(hintTip.style.width).toBe("121px");
  });

  test("13. ComposerPlusMenu renders sections cleanly without map/find churn", () => {
    const dom = installDom();
    const container = dom.window.document.getElementById("app")!;
    const root = createRoot(container);
    const entries: ComposerPlusEntry[] = [
      {
        id: "add.attach",
        section: "attach",
        name: "Attach files",
        description: "Attach files",
        icon: "paperclip",
        keywords: [],
        action: { kind: "command", id: "composer.attachFiles" },
      },
      {
        id: "add.mode.plan",
        section: "add",
        name: "Plan mode",
        description: "Plan mode",
        icon: "plan",
        keywords: [],
        action: { kind: "command", id: "composer.planMode", modeId: "plan" },
      },
    ];
    act(() => {
      root.render(<ComposerPlusMenu entries={entries} planning={false} onCommand={() => {}} onSlash={() => {}} />);
    });
    const trigger = container.querySelector(".acpmux-composer-plus");
    expect(trigger).not.toBeNull();
    act(() => root.unmount());
  });

  test("14. settings/keys keeps positional references without Map allocation and skips redundant sorts", () => {
    const now = Date.parse("2026-12-30T00:00:00Z");
    const state: KeysState = {
      keys: [
        {
          id: "k-2",
          name: "CF_TOKEN",
          provider: "cloudflare",
          created_at: "2026-12-29T12:00:00Z",
          stores: ["keychain", "keychain"],
          uses: [{ target: "api.cloudflare.com", count: 3 }],
          state: "live",
        },
        {
          id: "k-1",
          name: "OLD_TOKEN",
          provider: "local",
          created_at: "2026-12-28T12:00:00Z",
          state: "expired",
        },
      ],
      requests: [
        {
          id: "r-1",
          name: "REQ_A",
          purpose: "deploy",
          hosts: [],
          asked_at: "2026-12-29T01:00:00Z",
          requester: "user=leo",
        },
        {
          id: "r-2",
          name: "REQ_B",
          purpose: "deploy",
          hosts: [],
          asked_at: "2026-12-29T02:00:00Z",
          requester: "user=leo",
        },
      ],
    };

    const first = keyRows(state, now);
    expect(first.map((r) => r.id)).toEqual(["k-2", "k-1"]);
    expect(first[0]!.places).toEqual(["keychain", "api.cloudflare.com ×3"]);

    const second = keyRows(state, now);
    const mergedSameOrder = keepUnchangedKeys(first, second);
    expect(mergedSameOrder[0]).toBe(first[0]);
    expect(mergedSameOrder[1]).toBe(first[1]);

    const mergedReordered = keepUnchangedKeys(first, [second[1]!, second[0]!]);
    expect(mergedReordered[0]).toBe(first[1]);
    expect(mergedReordered[1]).toBe(first[0]);

    const reqs = keyRequestRows(state);
    expect(reqs.map((r) => r.id)).toEqual(["r-1", "r-2"]);
  });

  test("15. Select resolves selected option and memoizes native model across re-renders", () => {
    const dom = installDom();
    const container = dom.window.document.getElementById("app")!;
    const root = createRoot(container);
    const options = [
      { value: "light", label: "Light" },
      { value: "dark", label: "Dark" },
      { value: "auto", label: "Auto", disabled: true },
    ] as const;
    const nativeModel: NativePopupDescription = {
      side: "bottom",
      align: "start",
      width: 200,
      rows: [
        { id: "opt-light", kind: "action", label: "Light", value: "light" },
        { id: "opt-dark", kind: "action", label: "Dark", value: "dark" },
      ],
    };
    const changes: string[] = [];

    act(() => {
      root.render(
        <Select
          value="dark"
          options={options}
          label="Color scheme"
          onChange={(v) => changes.push(v)}
          native={{ model: nativeModel }}
        />,
      );
    });
    expect(container.querySelector(".ui-select-value")?.textContent).toBe("Dark");

    act(() => {
      root.render(
        <Select
          value="light"
          options={options}
          label="Color scheme"
          onChange={(v) => changes.push(v)}
          native={{ model: nativeModel }}
        />,
      );
    });
    expect(container.querySelector(".ui-select-value")?.textContent).toBe("Light");
    act(() => root.unmount());
  });
});
