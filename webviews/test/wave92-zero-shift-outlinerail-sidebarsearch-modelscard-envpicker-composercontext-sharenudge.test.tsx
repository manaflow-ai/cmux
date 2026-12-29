// l10n-allow-file: test fixtures and headings, not shipped UI.
import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act } from "react";
import { flushSync } from "react-dom";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "./support/domTeardown";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";
import { OutlineRail } from "../src/pages/markdown/OutlineRail";
import type { Outline, OutlineState } from "../src/pages/markdown/outline";
import { SidebarSearchResults } from "../src/pages/settings/components/SidebarSearchResults";
import type { SidebarSearchModel } from "../src/pages/settings/components/sidebarSearch";
import { ShareNudge } from "../src/agent-session/acpmux/share/ShareNudge";
import { Notice, NoticeSlot } from "../src/agent-session/acpmux/NoticeSlot";
import { createStrings } from "../src/pages/shared/i18n";
import markdownStringsTable from "../src/pages/markdown/generated/strings.json";

const virtualConsole = new VirtualConsole();
virtualConsole.on("jsdomError", () => {});
const dom = new JSDOM('<!doctype html><html><body><div id="root"></div></body></html>', {
  url: "http://localhost/",
  virtualConsole,
});

const scope = globalThis as unknown as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "HTMLElement",
  "HTMLDivElement",
  "HTMLButtonElement",
  "HTMLOListElement",
  "SVGElement",
  "Element",
  "Node",
  "Event",
  "MouseEvent",
  "KeyboardEvent",
  "CustomEvent",
  "MutationObserver",
  "ResizeObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "navigator",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);

class NoopResizeObserver {
  observe() {}
  unobserve() {}
  disconnect() {}
}

for (const [key, value] of [
  ["window", dom.window],
  ["document", dom.window.document],
  ["HTMLElement", dom.window.HTMLElement],
  ["HTMLDivElement", dom.window.HTMLDivElement],
  ["HTMLButtonElement", dom.window.HTMLButtonElement],
  ["HTMLOListElement", dom.window.HTMLOListElement],
  ["SVGElement", dom.window.SVGElement],
  ["Element", dom.window.Element],
  ["Node", dom.window.Node],
  ["Event", dom.window.Event],
  ["MouseEvent", dom.window.MouseEvent],
  ["KeyboardEvent", dom.window.KeyboardEvent],
  ["CustomEvent", dom.window.CustomEvent],
  ["MutationObserver", dom.window.MutationObserver],
  ["ResizeObserver", NoopResizeObserver],
  ["getComputedStyle", dom.window.getComputedStyle.bind(dom.window)],
  ["requestAnimationFrame", (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0) as unknown as number],
  ["cancelAnimationFrame", (id: number) => clearTimeout(id)],
  ["navigator", dom.window.navigator],
  ["IS_REACT_ACT_ENVIRONMENT", true],
] as const) {
  Object.defineProperty(scope, key, { configurable: true, writable: true, value });
}

function setPageHidden(hidden: boolean) {
  const doc = dom.window.document;
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });
  if (hidden) doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
  else doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
  doc.dispatchEvent(new dom.window.Event("visibilitychange"));
}

let activeRoot: Root | null = null;

afterEach(async () => {
  if (activeRoot) {
    const r = activeRoot;
    activeRoot = null;
    await act(async () => {
      r.unmount();
    });
  }
  await settleReact();
  dom.window.document.getElementById("root")!.innerHTML = "";
  setPageHidden(false);
});

afterAll(() => {
  for (const [key, had, val] of saved) {
    if (had) Object.defineProperty(scope, key, { configurable: true, writable: true, value: val });
    else delete scope[key];
  }
  dom.window.close();
});

describe("Wave 92: zero-shift pre-paint scroll/state resets and OutlineRail hidden-tab guards", () => {
  test("OutlineRail defers centerChild layout reads while hidden and centers once visible", () => {
    const listeners = new Set<() => void>();
    let state: OutlineState = {
      headings: [
        { level: 1, text: "Intro", slug: "intro", pos: 0 },
        { level: 2, text: "Details", slug: "details", pos: 100 },
        { level: 2, text: "Summary", slug: "summary", pos: 200 },
      ],
      active: 0,
    };
    const outline = {
      subscribe: (cb: () => void) => {
        listeners.add(cb);
        return () => listeners.delete(cb);
      },
      getState: () => state,
      attach: () => () => {},
      go: () => {},
    } as unknown as Outline;

    const strings = createStrings(markdownStringsTable, ["en"]);
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    let scrollHeightReads = 0;
    const origScrollHeight = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "scrollHeight");
    Object.defineProperty(dom.window.HTMLElement.prototype, "scrollHeight", {
      configurable: true,
      get() {
        if (this.classList?.contains("md-outline-rail")) scrollHeightReads += 1;
        return 400;
      },
    });
    const origClientHeight = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "clientHeight");
    Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get: () => 100,
    });

    try {
      setPageHidden(true);
      act(() => {
        activeRoot!.render(<OutlineRail outline={outline} strings={strings} />);
      });
      // Initial mount while hidden must skip centerChild layout reads.
      expect(scrollHeightReads).toBe(0);

      // Active heading changes while hidden must still skip layout reads.
      state = { ...state, active: 2 };
      act(() => {
        for (const l of listeners) l();
      });
      expect(scrollHeightReads).toBe(0);

      // Returning visible centers the rail once.
      act(() => {
        setPageHidden(false);
      });
      expect(scrollHeightReads).toBeGreaterThan(0);
    } finally {
      if (origScrollHeight) Object.defineProperty(dom.window.HTMLElement.prototype, "scrollHeight", origScrollHeight);
      else delete (dom.window.HTMLElement.prototype as { scrollHeight?: number }).scrollHeight;
      if (origClientHeight) Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", origClientHeight);
      else delete (dom.window.HTMLElement.prototype as { clientHeight?: number }).clientHeight;
    }
  });

  test("SidebarSearchResults resets viewport scrollTop pre-paint on query change and defers while hidden", () => {
    const model: SidebarSearchModel = {
      items: [
        {
          kind: "section",
          id: "general",
          sectionId: "general",
          title: "General",
          icon: "general",
          matchCount: 1,
        },
        {
          kind: "setting",
          id: "theme",
          sectionId: "general",
          title: "Theme",
          keywords: "",
        },
      ] as unknown as SidebarSearchModel["items"],
      sections: [
        {
          header: {
            kind: "section",
            id: "general",
            sectionId: "general",
            title: "General",
            icon: "general",
            matchCount: 1,
          },
          headerIndex: 0,
          children: [
            {
              item: {
                kind: "setting",
                id: "theme",
                sectionId: "general",
                title: "Theme",
                keywords: "",
              },
              index: 1,
            },
          ],
        },
      ] as unknown as SidebarSearchModel["sections"],
      totalCount: 2,
      defaultActiveIndex: 0,
    };

    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    let scrollIntoViewCalls = 0;
    const origSiv = dom.window.HTMLElement.prototype.scrollIntoView;
    dom.window.HTMLElement.prototype.scrollIntoView = () => {
      scrollIntoViewCalls += 1;
    };

    try {
      const renderTree = (query: string, scrollStep: number) => (
        <div className="sidebar-scroll-viewport">
          <SidebarSearchResults
            query={query}
            model={model}
            activeIndex={1}
            scrollStep={scrollStep}
            selectedId={null}
            onSelect={() => {}}
            onHover={() => {}}
          />
        </div>
      );

      // Mount initial query (scrollStep=0), then step with keyboard arrow (scrollStep=1).
      flushSync(() => {
        activeRoot!.render(renderTree("th", 0));
      });
      expect(scrollIntoViewCalls).toBe(0);

      // Visible keyboard step runs scrollIntoView synchronously in useLayoutEffect (pre-paint!)
      flushSync(() => {
        activeRoot!.render(renderTree("th", 1));
      });
      expect(scrollIntoViewCalls).toBe(1);

      const viewport = mount.querySelector<HTMLElement>(".sidebar-scroll-viewport")!;
      viewport.scrollTop = 120;

      // Hide page, change query -> must NOT reset scrollTop while hidden!
      setPageHidden(true);
      flushSync(() => {
        activeRoot!.render(renderTree("the", 1));
      });
      expect(viewport.scrollTop).toBe(120);

      // Become visible -> deferred scrollTop reset runs once!
      setPageHidden(false);
      expect(viewport.scrollTop).toBe(0);

      // Step again while visible, then change query while visible -> scrollTop resets pre-paint via flushSync!
      flushSync(() => {
        activeRoot!.render(renderTree("the", 2));
      });
      viewport.scrollTop = 90;
      flushSync(() => {
        activeRoot!.render(renderTree("them", 2));
      });
      expect(viewport.scrollTop).toBe(0);
    } finally {
      dom.window.HTMLElement.prototype.scrollIntoView = origSiv;
    }
  });

  test("ShareNudge settles closed pre-paint when suppressed by NoticeSlot without a mounted DOM node", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);
    const origMatchMedia = scope.matchMedia;
    const fakeMatchMedia = () => ({ matches: false }) as unknown as MediaQueryList;
    Object.defineProperty(scope, "matchMedia", { configurable: true, writable: true, value: fakeMatchMedia });
    Object.defineProperty(dom.window, "matchMedia", { configurable: true, writable: true, value: fakeMatchMedia });
    dom.window.document.documentElement.dataset.cmuxMotion = "on";
    try {
      act(() => {
        activeRoot!.render(
          <NoticeSlot>
            <Notice id="blocker" tier="error" when={true}>
              <div className="blocker">Blocker</div>
            </Notice>
            <ShareNudge open={true} onShare={() => {}} onInvite={() => {}} onDismiss={() => {}} />
          </NoticeSlot>,
        );
      });
      expect(mount.querySelector(".blocker")).not.toBeNull();
      expect(mount.querySelector(".acpmux-share-nudge")).toBeNull();

      // Close ShareNudge while suppressed: useLayoutEffect must clear present synchronously in flushSync
      // so removing the blocker never flashes the already-closed nudge.
      flushSync(() => {
        activeRoot!.render(
          <NoticeSlot>
            <Notice id="blocker" tier="error" when={true}>
              <div className="blocker">Blocker</div>
            </Notice>
            <ShareNudge open={false} onShare={() => {}} onInvite={() => {}} onDismiss={() => {}} />
          </NoticeSlot>,
        );
      });
      flushSync(() => {
        activeRoot!.render(
          <NoticeSlot>
            <Notice id="blocker" tier="error" when={false}>
              <div className="blocker">Blocker</div>
            </Notice>
            <ShareNudge open={false} onShare={() => {}} onInvite={() => {}} onDismiss={() => {}} />
          </NoticeSlot>,
        );
      });
      expect(mount.querySelector(".acpmux-share-nudge")).toBeNull();
    } finally {
      delete dom.window.document.documentElement.dataset.cmuxMotion;
      if (origMatchMedia === undefined) delete scope.matchMedia;
      else Object.defineProperty(scope, "matchMedia", { configurable: true, writable: true, value: origMatchMedia });
    }
  });
});
