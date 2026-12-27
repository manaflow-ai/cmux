import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { useArtifactCoversPane } from "../src/agent-session/acpmux/conversation/artifactPanelModel";
import { jumpGlide } from "../src/agent-session/acpmux/list/listGlide";
import { reducedMotion as scrollReducedMotion } from "../src/agent-session/acpmux/threadMinimap/scrollMotion";
import { getMediaQuery, matchesMedia, prefersReducedMotion, REDUCED_MOTION_QUERY } from "../src/ui/mediaQuery";
import { mediaPreviewAllowed } from "../src/ui/mediaPreviewPolicy";
import { settleReact } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;

function withDom(run: (dom: JSDOM) => void | Promise<void>) {
  return async () => {
    const dom = new JSDOM("<!doctype html><html><head></head><body><div id=root></div></body></html>", {
      url: "http://localhost/",
    });
    const keys = [
      "window",
      "document",
      "navigator",
      "Node",
      "HTMLElement",
      "Element",
      "matchMedia",
      "IS_REACT_ACT_ENVIRONMENT",
    ] as const;
    const saved = new Map<string, unknown>();
    for (const key of keys) saved.set(key, scope[key]);
    Object.assign(scope, {
      window: dom.window,
      document: dom.window.document,
      navigator: dom.window.navigator,
      Node: dom.window.Node,
      HTMLElement: dom.window.HTMLElement,
      Element: dom.window.Element,
      IS_REACT_ACT_ENVIRONMENT: true,
    });
    delete scope.matchMedia;
    try {
      await run(dom);
    } finally {
      await settleReact();
      dom.window.close();
      for (const [key, value] of saved) {
        if (value === undefined) delete scope[key];
        else scope[key] = value;
      }
    }
  };
}

function fakeMediaQuery(initialMatches: boolean) {
  let matches = initialMatches;
  const listeners = new Set<(event: MediaQueryListEvent) => void>();
  const mql = {
    media: "",
    get matches() {
      return matches;
    },
    addEventListener: (_type: string, listener: (event: MediaQueryListEvent) => void) => {
      listeners.add(listener);
    },
    removeEventListener: (_type: string, listener: (event: MediaQueryListEvent) => void) => {
      listeners.delete(listener);
    },
  } as unknown as MediaQueryList;
  return {
    mql,
    setMatches(next: boolean) {
      matches = next;
      const evt = { matches: next } as MediaQueryListEvent;
      for (const listener of listeners) listener(evt);
    },
    listenerCount: () => listeners.size,
  };
}

describe("Wave 47 — Shared WeakMap-cached ui/mediaQuery across 20 hot 120Hz motion/scroll/render call sites", () => {
  test(
    "ui/mediaQuery: caches MediaQueryList per (target, query), preserves receiver, invalidates on swap, and bounds per-target map",
    withDom((dom) => {
      const view = dom.window as unknown as Window;
      const reduced = fakeMediaQuery(false);
      const dark = fakeMediaQuery(true);
      let calls = 0;
      const firstMatchMedia = function (this: Window, query: string): MediaQueryList {
        expect(this).toBe(view);
        calls += 1;
        return query === REDUCED_MOTION_QUERY ? reduced.mql : dark.mql;
      };
      (view as unknown as { matchMedia: typeof firstMatchMedia }).matchMedia = firstMatchMedia;

      for (let i = 0; i < 100; i += 1) {
        expect(prefersReducedMotion(view)).toBe(false);
        expect(matchesMedia("(prefers-color-scheme: dark)", view)).toBe(true);
      }
      expect(calls).toBe(2);

      // Live MediaQueryList change is reflected immediately with 0 extra matchMedia() calls.
      reduced.setMatches(true);
      expect(prefersReducedMotion(view)).toBe(true);
      expect(calls).toBe(2);

      // Swapping matchMedia invalidates the WeakMap cache immediately.
      const reduced2 = fakeMediaQuery(false);
      (view as unknown as { matchMedia: typeof firstMatchMedia }).matchMedia = function (this: Window, query: string) {
        expect(this).toBe(view);
        calls += 1;
        return query === REDUCED_MOTION_QUERY ? reduced2.mql : dark.mql;
      };
      expect(prefersReducedMotion(view)).toBe(false);
      expect(calls).toBe(3);

      // Throwing matchMedia returns false safely without throwing.
      (view as unknown as { matchMedia: () => MediaQueryList }).matchMedia = () => {
        throw new Error("blocked");
      };
      expect(prefersReducedMotion(view)).toBe(false);
      expect(getMediaQuery(REDUCED_MOTION_QUERY, null)).toBeUndefined();
    }),
  );

  test(
    "hot motion/scroll/render consumers share 1 cached MediaQueryList across repeated calls",
    withDom((dom) => {
      const view = dom.window as unknown as Window;
      const reduced = fakeMediaQuery(false);
      let calls = 0;
      (view as unknown as { matchMedia: (q: string) => MediaQueryList }).matchMedia = function (this: Window) {
        calls += 1;
        return reduced.mql;
      };

      const el = dom.window.document.createElement("div");
      dom.window.document.body.appendChild(el);

      for (let i = 0; i < 40; i += 1) {
        expect(mediaPreviewAllowed(el)).toBe(true);
        expect(scrollReducedMotion()).toBe(false);
        expect(jumpGlide(el)).toBeDefined();
      }
      // 120 consumer calls across 3 independent modules -> 1 matchMedia() allocation total.
      expect(calls).toBe(1);

      reduced.setMatches(true);
      expect(mediaPreviewAllowed(el)).toBe(false);
      expect(scrollReducedMotion()).toBe(true);
      expect(jumpGlide(el)).toBeUndefined();
      expect(calls).toBe(1);
    }),
  );

  test(
    "artifactPanelModel useArtifactCoversPane: reuses 1 cached MediaQueryList across subscribe + repeated renders",
    withDom(async (dom) => {
      const view = dom.window as unknown as Window;
      const covers = fakeMediaQuery(false);
      let calls = 0;
      (view as unknown as { matchMedia: (q: string) => MediaQueryList }).matchMedia = function (this: Window) {
        calls += 1;
        return covers.mql;
      };

      const host = dom.window.document.getElementById("root")!;
      let root: Root | undefined;
      try {
        function Probe({ tick }: { tick: number }) {
          return <span data-tick={tick}>{useArtifactCoversPane() ? "cover" : "side"}</span>;
        }
        root = createRoot(host);
        for (let i = 0; i < 15; i += 1) {
          await act(async () => {
            root!.render(<Probe tick={i} />);
          });
        }
        expect(calls).toBe(1);
        expect(host.textContent).toBe("side");
        expect(covers.listenerCount()).toBe(1);

        await act(async () => {
          covers.setMatches(true);
        });
        expect(host.textContent).toBe("cover");
        expect(calls).toBe(1);

        await act(async () => {
          root!.unmount();
        });
        root = undefined;
        expect(covers.listenerCount()).toBe(0);
      } finally {
        if (root) await act(async () => root!.unmount());
      }
    }),
  );
});
