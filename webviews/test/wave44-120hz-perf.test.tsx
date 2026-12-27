import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import {
  matchesBackgroundFocus,
  requestBackgroundFocus,
  syncBackgroundFocus,
} from "../src/agent-session/acpmux/backgroundTasks/openBackgroundTasks";
import { useComputerUsePreviewRoom } from "../src/agent-session/acpmux/computerUse/computerUsePreview";
import {
  loadResolvedAlias,
  loadResolvedDefaults,
  rememberResolvedAlias,
  rememberResolvedDefault,
} from "../src/agent-session/acpmux/defaultChoice";
import { loadRecentEmoji, rememberEmoji } from "../src/agent-session/acpmux/emojiShortcodes";
import { setModelPickerOrder, useModelPickerOrder } from "../src/agent-session/acpmux/modelPickerOrder";
import {
  MAX_OFFER_WORKTREES,
  offerWorktree,
  offerWorktreeStats,
  resetOfferWorktreeForTest,
} from "../src/agent-session/acpmux/offer/offerWorktree";
import {
  loadRecentCommandNames,
  recentCommands,
  rememberRecentCommand,
} from "../src/agent-session/acpmux/recentCommands";
import {
  MAX_WORKTREE_SETUPS,
  rememberWorktreeSetup,
  resetWorktreeSetupsForTests,
  startedWorktreeSetup,
  worktreeSetupStoreSizeForTests,
} from "../src/agent-session/acpmux/worktreeSetupStore";
import { motionHeld } from "../src/ui/glass/engine/engineRenderer";
import { attachSeeThroughBlur, seeThroughBlurApplies } from "../src/ui/glass/seeThroughBlur";
import { settleReact } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;

function withDom(run: (dom: JSDOM) => void | Promise<void>) {
  return async () => {
    const dom = new JSDOM(
      "<!doctype html><html data-cmux-see-through><head></head><body><div id=root></div></body></html>",
      {
        url: "http://localhost/",
      },
    );
    const keys = [
      "window",
      "document",
      "navigator",
      "Node",
      "HTMLElement",
      "Element",
      "localStorage",
      "StorageEvent",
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
      localStorage: dom.window.localStorage,
      StorageEvent: dom.window.StorageEvent,
      IS_REACT_ACT_ENVIRONMENT: true,
    });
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

function spyJsonParse() {
  const real = JSON.parse;
  let calls = 0;
  JSON.parse = ((...args: Parameters<typeof JSON.parse>) => {
    calls += 1;
    return real(...args);
  }) as typeof JSON.parse;
  return {
    get calls() {
      return calls;
    },
    reset() {
      calls = 0;
    },
    restore() {
      JSON.parse = real;
    },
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
    onchange: null,
    addEventListener: (_type: string, listener: (event: MediaQueryListEvent) => void) => {
      listeners.add(listener);
    },
    removeEventListener: (_type: string, listener: (event: MediaQueryListEvent) => void) => {
      listeners.delete(listener);
    },
    addListener: (listener: (event: MediaQueryListEvent) => void) => {
      listeners.add(listener);
    },
    removeListener: (listener: (event: MediaQueryListEvent) => void) => {
      listeners.delete(listener);
    },
    dispatchEvent: () => true,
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

afterEach(() => {
  resetWorktreeSetupsForTests();
  resetOfferWorktreeForTest();
});

describe("Wave 44 — Webviews 120Hz & RAM optimizations", () => {
  test(
    "defaultChoice: memoizes resolvedDefaults & resolvedAliases across repeated reads and updates on write/external edit",
    withDom((dom) => {
      const parseSpy = spyJsonParse();
      try {
        rememberResolvedDefault("claude", "claude-opus-5-5");
        rememberResolvedAlias("claude", "opus", "claude-opus-5-5");
        parseSpy.reset();

        for (let i = 0; i < 50; i += 1) {
          expect(loadResolvedDefaults().claude).toBe("claude-opus-5-5");
          expect(loadResolvedAlias("claude", "opus")).toBe("claude-opus-5-5");
        }
        expect(parseSpy.calls).toBe(0);

        // Mutating a returned snapshot must not corrupt the cached object.
        const copy = loadResolvedDefaults();
        copy.claude = "mutated";
        expect(loadResolvedDefaults().claude).toBe("claude-opus-5-5");

        // External localStorage update invalidates the memoized snapshot.
        dom.window.localStorage.setItem("cmux.acpmux.resolvedDefaults", JSON.stringify({ claude: "claude-sonnet-5" }));
        dom.window.localStorage.setItem(
          "cmux.acpmux.resolvedAliases",
          JSON.stringify({ "claude\u0000opus": "claude-opus-6" }),
        );
        expect(loadResolvedDefaults().claude).toBe("claude-sonnet-5");
        expect(loadResolvedAlias("claude", "opus")).toBe("claude-opus-6");
        expect(parseSpy.calls).toBe(2);

        // Subsequent 50 steady reads hit the refreshed cache.
        parseSpy.reset();
        for (let i = 0; i < 50; i += 1) {
          expect(loadResolvedDefaults().claude).toBe("claude-sonnet-5");
          expect(loadResolvedAlias("claude", "opus")).toBe("claude-opus-6");
        }
        expect(parseSpy.calls).toBe(0);
      } finally {
        parseSpy.restore();
      }
    }),
  );

  test(
    "recentCommands: memoizes reads, skips redundant setItem when head is unchanged, and deduplicates O(1)",
    withDom((dom) => {
      const parseSpy = spyJsonParse();
      const origSetItem = dom.window.Storage.prototype.setItem;
      let setItemCalls = 0;
      dom.window.Storage.prototype.setItem = function (key: string, value: string) {
        setItemCalls += 1;
        return origSetItem.call(this, key, value);
      };
      try {
        expect(rememberRecentCommand("review")).toEqual(["review"]);
        expect(rememberRecentCommand("deploy")).toEqual(["deploy", "review"]);
        expect(setItemCalls).toBe(2);

        // Re-selecting the head command skips redundant localStorage.setItem.
        expect(rememberRecentCommand("deploy")).toEqual(["deploy", "review"]);
        expect(setItemCalls).toBe(2);

        // 50 steady reads do zero JSON.parse calls.
        parseSpy.reset();
        for (let i = 0; i < 50; i += 1) {
          expect(loadRecentCommandNames()).toEqual(["deploy", "review"]);
        }
        expect(parseSpy.calls).toBe(0);

        // Clearing storage forces a fresh write even for the same head command.
        dom.window.localStorage.clear();
        expect(rememberRecentCommand("deploy")).toEqual(["deploy"]);
        expect(setItemCalls).toBe(3);

        // Deduplicates and skips "goal"
        const picked = recentCommands(
          ["goal", "deploy", "deploy", "review"],
          [
            { name: "goal", description: "Goal" },
            { name: "deploy", description: "Deploy" },
            { name: "review", description: "Review" },
          ],
        );
        expect(picked.map((c) => c.name)).toEqual(["deploy", "review"]);
      } finally {
        dom.window.Storage.prototype.setItem = origSetItem;
        parseSpy.restore();
      }
    }),
  );

  test(
    "emojiShortcodes: memoizes loadRecentEmoji across steady keystrokes and invalidates on external change",
    withDom((dom) => {
      const parseSpy = spyJsonParse();
      try {
        const saved = rememberEmoji("🎉", 1_700_000_000_000, 2);
        expect(saved.tone).toBe(2);
        parseSpy.reset();

        for (let i = 0; i < 50; i += 1) {
          const prefs = loadRecentEmoji();
          expect(prefs.tone).toBe(2);
          expect(prefs.recents[0]?.key).toBe("🎉");
        }
        expect(parseSpy.calls).toBe(0);

        dom.window.localStorage.setItem(
          "cmux.acpmux.recentEmoji",
          JSON.stringify({ tone: 4, recents: [{ key: "🚀", count: 3, last: 1_700_000_001_000 }] }),
        );
        const refreshed = loadRecentEmoji();
        expect(refreshed.tone).toBe(4);
        expect(refreshed.recents[0]?.key).toBe("🚀");
        expect(parseSpy.calls).toBe(1);
      } finally {
        parseSpy.restore();
      }
    }),
  );

  test(
    "modelPickerOrder: consolidates N subscribers into 1 shared storage listener and parses storage once",
    withDom(async (dom) => {
      const target = globalThis as unknown as {
        addEventListener: (type: string, ...rest: unknown[]) => void;
        removeEventListener: (type: string, ...rest: unknown[]) => void;
      };
      const realAdd = target.addEventListener;
      const realRemove = target.removeEventListener;
      let activeStorageListeners = 0;
      target.addEventListener = function (this: unknown, type: string, ...rest: unknown[]) {
        if (type === "storage") activeStorageListeners += 1;
        return realAdd.call(this, type, ...rest);
      };
      target.removeEventListener = function (this: unknown, type: string, ...rest: unknown[]) {
        if (type === "storage") activeStorageListeners -= 1;
        return realRemove.call(this, type, ...rest);
      };

      const parseSpy = spyJsonParse();
      let root: Root | undefined;
      try {
        const host = dom.window.document.getElementById("root")!;
        function Consumer({ id }: { id: number }) {
          const order = useModelPickerOrder();
          return <span data-id={id}>{order.join(",")}</span>;
        }
        root = createRoot(host);
        await act(async () => {
          root!.render(
            <div>
              {Array.from({ length: 10 }, (_, i) => (
                <Consumer key={i} id={i} />
              ))}
            </div>,
          );
        });
        expect(activeStorageListeners).toBe(1);

        parseSpy.reset();
        dom.window.localStorage.setItem("cmux.acpmux.modelPickerOrder", JSON.stringify(["codex", "claude"]));
        const event = new Event("storage");
        Object.assign(event, { key: "cmux.acpmux.modelPickerOrder" });
        await act(async () => {
          globalThis.dispatchEvent(event);
        });
        expect(parseSpy.calls).toBe(1);
        expect(host.querySelector("[data-id='0']")?.textContent).toBe("codex,claude");
        expect(host.querySelector("[data-id='9']")?.textContent).toBe("codex,claude");

        // Local setter updates cache cleanly and resets order.
        await act(async () => {
          setModelPickerOrder([]);
        });
        await act(async () => {
          root!.unmount();
        });
        root = undefined;
        expect(activeStorageListeners).toBe(0);
      } finally {
        if (root) await act(async () => root!.unmount());
        target.addEventListener = realAdd;
        target.removeEventListener = realRemove;
        parseSpy.restore();
      }
    }),
  );

  test(
    "openBackgroundTasks: memoizes stored() across repeated syncBackgroundFocus calls",
    withDom((dom) => {
      const parseSpy = spyJsonParse();
      try {
        requestBackgroundFocus("sess-44", { toolCallId: "tc-1" }, 10_000);
        parseSpy.reset();

        for (let i = 0; i < 50; i += 1) {
          const focus = syncBackgroundFocus();
          expect(matchesBackgroundFocus({ id: "task-1", toolCallId: "tc-1" }, focus)).toBe(true);
        }
        expect(parseSpy.calls).toBe(0);

        // External write with newer timestamp is parsed once and then cached.
        const nextAt = (syncBackgroundFocus()?.at ?? 10_000) + 50;
        dom.window.localStorage.setItem(
          "cmux.acpmux.backgroundFocus",
          JSON.stringify({ sessionId: "sess-44", toolCallId: "tc-2", at: nextAt }),
        );
        expect(syncBackgroundFocus()?.toolCallId).toBe("tc-2");
        expect(parseSpy.calls).toBe(1);
        for (let i = 0; i < 20; i += 1) {
          expect(syncBackgroundFocus()?.toolCallId).toBe("tc-2");
        }
        expect(parseSpy.calls).toBe(1);
      } finally {
        parseSpy.restore();
      }
    }),
  );

  test(
    "engineRenderer & seeThroughBlur: WeakMap-caches matchMedia per Window, invalidates on swap, and marks resize passive",
    withDom((dom) => {
      const view = dom.window as unknown as Window;
      const doc = dom.window.document;
      const rootEl = doc.documentElement;
      const motionMedia = fakeMediaQuery(false);
      const transMedia = fakeMediaQuery(false);
      let matchMediaCalls = 0;
      const firstMatchMedia = function (this: Window, query: string): MediaQueryList {
        expect(this).toBe(view);
        matchMediaCalls += 1;
        return query.includes("reduced-motion") ? motionMedia.mql : transMedia.mql;
      };
      (view as unknown as { matchMedia: typeof firstMatchMedia }).matchMedia = firstMatchMedia;

      for (let i = 0; i < 50; i += 1) {
        expect(motionHeld(rootEl, view)).toBe(false);
        expect(seeThroughBlurApplies(doc, view)).toBe(true);
      }
      expect(matchMediaCalls).toBe(2);

      // Live MediaQueryList state changes are observed without re-calling matchMedia.
      motionMedia.setMatches(true);
      transMedia.setMatches(true);
      expect(motionHeld(rootEl, view)).toBe(true);
      expect(seeThroughBlurApplies(doc, view)).toBe(false);
      expect(matchMediaCalls).toBe(2);

      // Replacing window.matchMedia invalidates the WeakMap cache immediately.
      const secondMotion = fakeMediaQuery(false);
      const secondTrans = fakeMediaQuery(false);
      (view as unknown as { matchMedia: typeof firstMatchMedia }).matchMedia = function (this: Window, query: string) {
        matchMediaCalls += 1;
        return query.includes("reduced-motion") ? secondMotion.mql : secondTrans.mql;
      };
      expect(motionHeld(rootEl, view)).toBe(false);
      expect(seeThroughBlurApplies(doc, view)).toBe(true);
      expect(matchMediaCalls).toBe(4);

      // Verify attachSeeThroughBlur registers view resize as passive.
      let resizeOptions: unknown;
      const realAdd = view.addEventListener.bind(view);
      view.addEventListener = ((type: string, listener: EventListenerOrEventListenerObject, options?: unknown) => {
        if (type === "resize") resizeOptions = options;
        return realAdd(type, listener, options as AddEventListenerOptions);
      }) as typeof view.addEventListener;
      (view as unknown as Record<string, unknown>).CSS = { supports: () => false };
      (view as unknown as Record<string, unknown>).ResizeObserver = class {
        observe() {}
        disconnect() {}
      };
      (view as unknown as Record<string, unknown>).requestAnimationFrame = () => 1;
      (view as unknown as Record<string, unknown>).cancelAnimationFrame = () => {};

      const parent = doc.createElement("div");
      const surface = doc.createElement("div");
      parent.appendChild(surface);
      doc.body.appendChild(parent);
      const detach = attachSeeThroughBlur(surface);
      expect(resizeOptions).toEqual({ passive: true });
      detach();
    }),
  );

  test(
    "computerUsePreview: caches roomQuery MediaQueryList across renders and responds to live changes",
    withDom(async (dom) => {
      const view = dom.window as unknown as Window;
      const roomMedia = fakeMediaQuery(true);
      let matchMediaCalls = 0;
      (view as unknown as { matchMedia: (q: string) => MediaQueryList }).matchMedia = function (this: Window) {
        expect(this).toBe(view);
        matchMediaCalls += 1;
        return roomMedia.mql;
      };

      const host = dom.window.document.getElementById("root")!;
      let root: Root | undefined;
      try {
        function Probe({ tick }: { tick: number }) {
          const room = useComputerUsePreviewRoom();
          return <span data-tick={tick}>{room ? "wide" : "narrow"}</span>;
        }
        root = createRoot(host);
        for (let i = 0; i < 15; i += 1) {
          await act(async () => {
            root!.render(<Probe tick={i} />);
          });
        }
        expect(matchMediaCalls).toBe(1);
        expect(host.textContent).toBe("wide");
        expect(roomMedia.listenerCount()).toBe(1);

        await act(async () => {
          roomMedia.setMatches(false);
        });
        expect(host.textContent).toBe("narrow");
        expect(matchMediaCalls).toBe(1);

        await act(async () => {
          root!.unmount();
        });
        root = undefined;
        expect(roomMedia.listenerCount()).toBe(0);
      } finally {
        if (root) await act(async () => root!.unmount());
      }
    }),
  );

  test("worktreeSetupStore: bounds entries to MAX_WORKTREE_SETUPS and protects active setups over settled ones", () => {
    // Insert active setups first, then flood with settled setups beyond the cap.
    rememberWorktreeSetup("/active/running", { state: "running", port: 3001 });
    rememberWorktreeSetup("/active/copying", { state: "copying" });
    rememberWorktreeSetup("/active/approval", { state: "awaiting_approval" });

    for (let i = 0; i < MAX_WORKTREE_SETUPS + 40; i += 1) {
      rememberWorktreeSetup(`/settled/${i}`, { state: "succeeded" });
    }

    expect(worktreeSetupStoreSizeForTests()).toBe(MAX_WORKTREE_SETUPS);
    // Active entries were preserved even though they are older than settled ones.
    expect(startedWorktreeSetup("/active/running")?.state).toBe("running");
    expect(startedWorktreeSetup("/active/copying")?.state).toBe("copying");
    expect(startedWorktreeSetup("/active/approval")?.state).toBe("awaiting_approval");
    // Oldest settled entries were evicted; newest survived.
    expect(startedWorktreeSetup("/settled/0")).toBeUndefined();
    expect(startedWorktreeSetup(`/settled/${MAX_WORKTREE_SETUPS + 39}`)?.state).toBe("succeeded");

    // Even if all entries are active, the cap is strictly enforced.
    resetWorktreeSetupsForTests();
    for (let i = 0; i < MAX_WORKTREE_SETUPS + 20; i += 1) {
      rememberWorktreeSetup(`/all-active/${i}`, { state: "running" });
    }
    expect(worktreeSetupStoreSizeForTests()).toBe(MAX_WORKTREE_SETUPS);
    expect(startedWorktreeSetup("/all-active/0")).toBeUndefined();
    expect(startedWorktreeSetup(`/all-active/${MAX_WORKTREE_SETUPS + 19}`)?.state).toBe("running");
  });

  test("offerWorktree: bounds cached offer worktrees to MAX_OFFER_WORKTREES with LRU hit promotion", async () => {
    let created = 0;
    const callNative = async (method: string) => {
      if (method === "git.worktree.create") {
        created += 1;
        return { value: { root: `/wt/offer-${created}` } };
      }
      return {};
    };
    const makeOffer = (id: string) =>
      ({
        offerId: id,
        cwd: "/repo",
      }) as Parameters<typeof offerWorktree>[1];

    // Insert MAX_OFFER_WORKTREES entries.
    for (let i = 0; i < MAX_OFFER_WORKTREES; i += 1) {
      await offerWorktree(callNative, makeOffer(`offer-${i}`));
    }
    expect(offerWorktreeStats().entries).toBe(MAX_OFFER_WORKTREES);
    expect(created).toBe(MAX_OFFER_WORKTREES);

    // Promote offer-0 via a cache hit (no new native call).
    const promoted = await offerWorktree(callNative, makeOffer("offer-0"));
    expect(promoted).toBe("/wt/offer-1");
    expect(created).toBe(MAX_OFFER_WORKTREES);

    // Inserting one more evicts offer-1 (now LRU), preserving promoted offer-0.
    await offerWorktree(callNative, makeOffer("offer-extra"));
    expect(offerWorktreeStats().entries).toBe(MAX_OFFER_WORKTREES);
    expect(await offerWorktree(callNative, makeOffer("offer-0"))).toBe("/wt/offer-1");
    expect(created).toBe(MAX_OFFER_WORKTREES + 1);

    // offer-1 was evicted, so asking for it invokes native creation again.
    await offerWorktree(callNative, makeOffer("offer-1"));
    expect(created).toBe(MAX_OFFER_WORKTREES + 2);
    expect(offerWorktreeStats().entries).toBe(MAX_OFFER_WORKTREES);
  });
});
