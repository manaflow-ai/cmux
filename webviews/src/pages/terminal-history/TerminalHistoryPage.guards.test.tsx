// l10n-allow-file: test fixture strings, not shipped UI.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, StrictMode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { Strings } from "../shared/i18n";
import { TerminalHistoryStore, type HistorySnapshot } from "./store";
import { TerminalHistoryPage } from "./TerminalHistoryPage";
import { TERMINAL_HISTORY_FIND, type TranscriptHit, type TranscriptPage, type TranscriptProvider } from "./types";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

let nextRafId = 1;
const pendingRafs = new Map<number, FrameRequestCallback>();

function flushRafs() {
  const entries = Array.from(pendingRafs.entries());
  pendingRafs.clear();
  for (const [, cb] of entries) cb(0);
}

function makeStrings(): Strings {
  return { language: "en", t: (key) => key, format: (key) => key };
}

function setInputValue(input: HTMLInputElement, value: string) {
  const setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, "value")?.set;
  setter?.call(input, value);
  input.dispatchEvent(new window.Event("input", { bubbles: true }));
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  const raf = (cb: FrameRequestCallback) => {
    const id = nextRafId++;
    pendingRafs.set(id, cb);
    return id;
  };
  const caf = (id: number) => {
    pendingRafs.delete(id);
  };
  win.requestAnimationFrame = raf;
  win.cancelAnimationFrame = caf;
  win.HTMLElement.prototype.scrollIntoView = () => undefined;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    HTMLInputElement: win.HTMLInputElement,
    Event: win.Event,
    requestAnimationFrame: raf,
    cancelAnimationFrame: caf,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
});

afterEach(async () => {
  pendingRafs.clear();
  if (root) {
    await act(async () => {
      root?.unmount();
    });
    root = null;
  }
  container?.remove();
  container = null;
  await settleReact();
});

afterAll(() => {
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

describe("TerminalHistoryPage async jump and loadOlder guards", () => {
  test("drops stale jump resolutions when superseded by a newer jump or search query change, and cancels pending scroll frames on unmount", async () => {
    const hitA: TranscriptHit = { pageEnd: 10, turn: 1, role: "user", snippet: "first hit" };
    const hitB: TranscriptHit = { pageEnd: 20, turn: 2, role: "user", snippet: "second hit" };
    let snapshot: HistorySnapshot = {
      title: "Shell",
      turns: [
        { prompt: "alpha", answer: "a", tools: [], pageEnd: 10, turnIndex: 1 },
        { prompt: "beta", answer: "b", tools: [], pageEnd: 20, turnIndex: 2 },
      ],
      before: 10,
      loading: false,
      loadingOlder: false,
      query: "hit",
      hits: [hitA, hitB],
      searchBefore: null,
      searchComplete: true,
      searching: false,
      hasNewer: false,
    };
    const listeners = new Set<() => void>();
    const resolvers = new Map<TranscriptHit, (ok: boolean) => void>();
    const store = {
      subscribe: (fn: () => void) => {
        listeners.add(fn);
        return () => listeners.delete(fn);
      },
      getSnapshot: () => snapshot,
      jumpToHit: (hit: TranscriptHit) =>
        new Promise<boolean>((resolve) => {
          resolvers.set(hit, resolve);
        }),
      find: async (q: string) => {
        snapshot = { ...snapshot, query: q };
        listeners.forEach((fn) => fn());
      },
      loadOlder: async () => {},
      continueFind: async () => {},
      returnToLatest: async () => {},
    } as unknown as TerminalHistoryStore;

    const scrolledKeys: string[] = [];
    const origScrollIntoView = dom.window.HTMLElement.prototype.scrollIntoView;
    dom.window.HTMLElement.prototype.scrollIntoView = function (this: HTMLElement) {
      scrolledKeys.push(this.getAttribute("data-turn-key") ?? "");
    };

    try {
      container = document.createElement("div");
      document.body.append(container);
      root = createRoot(container);
      await act(async () => {
        root?.render(
          <StrictMode>
            <TerminalHistoryPage store={store} strings={makeStrings()} />
          </StrictMode>,
        );
      });

      const hitButtons = Array.from(container.querySelectorAll<HTMLButtonElement>(".terminal-history-results button"));
      expect(hitButtons.length).toBe(2);

      // Start jump A, then supersede with jump B before A settles.
      await act(async () => {
        hitButtons[0]!.click();
        hitButtons[1]!.click();
      });

      await act(async () => {
        resolvers.get(hitB)!(true);
        await Promise.resolve();
      });
      flushRafs();
      expect(scrolledKeys).toEqual(["20:2"]);

      // Late resolution of hit A must be ignored.
      await act(async () => {
        resolvers.get(hitA)!(true);
        await Promise.resolve();
      });
      flushRafs();
      expect(scrolledKeys).toEqual(["20:2"]);

      // Start a jump, then edit search query before it settles: late jump must not scroll.
      await act(async () => {
        hitButtons[0]!.click();
      });
      const input = container.querySelector<HTMLInputElement>("input[type=search]")!;
      await act(async () => {
        setInputValue(input, "other");
      });
      await act(async () => {
        resolvers.get(hitA)!(true);
        await Promise.resolve();
      });
      flushRafs();
      expect(scrolledKeys).toEqual(["20:2"]);
    } finally {
      dom.window.HTMLElement.prototype.scrollIntoView = origScrollIntoView;
    }
  });

  test("deduplicates same-tick loadOlder clicks and releases the lock after rejection", async () => {
    let snapshot: HistorySnapshot = {
      title: "Shell",
      turns: [{ prompt: "alpha", answer: "a", tools: [], pageEnd: 10, turnIndex: 1 }],
      before: 10,
      loading: false,
      loadingOlder: false,
      query: "",
      hits: [],
      searchBefore: null,
      searchComplete: true,
      searching: false,
      hasNewer: false,
    };
    const listeners = new Set<() => void>();
    let loadCalls = 0;
    let rejectLoad!: (err: Error) => void;
    let resolveLoad!: () => void;
    const store = {
      subscribe: (fn: () => void) => {
        listeners.add(fn);
        return () => listeners.delete(fn);
      },
      getSnapshot: () => snapshot,
      loadOlder: () => {
        loadCalls += 1;
        return new Promise<void>((resolve, reject) => {
          resolveLoad = resolve;
          rejectLoad = reject;
        });
      },
      jumpToHit: async () => false,
      find: async () => {},
      continueFind: async () => {},
      returnToLatest: async () => {},
    } as unknown as TerminalHistoryStore;

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<TerminalHistoryPage store={store} strings={makeStrings()} />);
    });

    const olderButton = container.querySelector<HTMLButtonElement>(".terminal-history-older")!;
    // Same-tick double click triggers loadOlder only once.
    await act(async () => {
      olderButton.click();
      olderButton.click();
    });
    expect(loadCalls).toBe(1);

    // Rejection resets the in-flight lock so a retry succeeds.
    await act(async () => {
      rejectLoad(new Error("network"));
      await Promise.resolve();
    });
    await act(async () => {
      olderButton.click();
    });
    expect(loadCalls).toBe(2);
    await act(async () => {
      snapshot = { ...snapshot, before: 5 };
      listeners.forEach((fn) => fn());
      resolveLoad();
      await Promise.resolve();
    });
    flushRafs();
  });

  test("store.jumpToHit cancels in-flight remote jump when superseded by an already-loaded hit or by store.find()", async () => {
    let resolveRemoteA!: (page: TranscriptPage) => void;
    let resolveRemoteC!: (page: TranscriptPage) => void;
    const provider: TranscriptProvider = {
      call: (method, params) => {
        if (method === TERMINAL_HISTORY_FIND) {
          return Promise.resolve({ hits: [], before: null }) as never;
        }
        const before = (params as { before?: number }).before;
        if (before === undefined) {
          return Promise.resolve({
            key: "k",
            title: "Shell",
            createdMs: 0,
            updatedMs: 0,
            turns: [{ prompt: "loaded-turn", answer: "ok", tools: [] }],
            before: 50,
            pageEnd: 100,
          }) as never;
        }
        if (before === 20) {
          return new Promise<TranscriptPage>((resolve) => {
            resolveRemoteA = resolve;
          }) as never;
        }
        if (before === 10) {
          return new Promise<TranscriptPage>((resolve) => {
            resolveRemoteC = resolve;
          }) as never;
        }
        throw new Error(`unexpected call ${method} ${JSON.stringify(params)}`);
      },
    };

    const store = new TerminalHistoryStore(provider, "k");
    await store.load();
    expect(store.getSnapshot().turns[0]?.prompt).toBe("loaded-turn");

    const remoteHitA: TranscriptHit = { pageEnd: 20, turn: 0, role: "user", snippet: "old remote A" };
    const localHitB: TranscriptHit = { pageEnd: 100, turn: 0, role: "user", snippet: "already loaded B" };
    const remoteHitC: TranscriptHit = { pageEnd: 10, turn: 0, role: "user", snippet: "old remote C" };

    // Start remote jump A, then pick already-loaded hit B before A resolves.
    const jumpA = store.jumpToHit(remoteHitA);
    const resB = await store.jumpToHit(localHitB);
    expect(resB).toEqual({ pageEnd: 100, turn: 0 });

    resolveRemoteA({
      key: "k",
      title: "Shell",
      createdMs: 0,
      updatedMs: 0,
      turns: [{ prompt: "stale-page-A", answer: "no", tools: [] }],
      before: null,
      pageEnd: 20,
    });
    expect(await jumpA).toBeUndefined();
    expect(store.getSnapshot().turns[0]?.prompt).toBe("loaded-turn");

    // Start remote jump C, then edit the search query before C resolves.
    const jumpC = store.jumpToHit(remoteHitC);
    await store.find("next-query");
    resolveRemoteC({
      key: "k",
      title: "Shell",
      createdMs: 0,
      updatedMs: 0,
      turns: [{ prompt: "stale-page-C", answer: "no", tools: [] }],
      before: null,
      pageEnd: 10,
    });
    expect(await jumpC).toBeUndefined();
    expect(store.getSnapshot().turns[0]?.prompt).toBe("loaded-turn");
  });

  test("superseding a slow loadOlder via jump releases the lock immediately and old completion does not unlock the new loadOlder", async () => {
    const hit: TranscriptHit = { pageEnd: 20, turn: 1, role: "user", snippet: "target" };
    let snapshot: HistorySnapshot = {
      title: "Shell",
      turns: [{ prompt: "alpha", answer: "a", tools: [], pageEnd: 10, turnIndex: 1 }],
      before: 10,
      loading: false,
      loadingOlder: false,
      query: "target",
      hits: [hit],
      searchBefore: null,
      searchComplete: true,
      searching: false,
      hasNewer: false,
    };
    const listeners = new Set<() => void>();
    const loadResolvers: Array<() => void> = [];
    const store = {
      subscribe: (fn: () => void) => {
        listeners.add(fn);
        return () => listeners.delete(fn);
      },
      getSnapshot: () => snapshot,
      loadOlder: () =>
        new Promise<void>((resolve) => {
          loadResolvers.push(resolve);
        }),
      jumpToHit: async () => {
        snapshot = { ...snapshot, before: 20, loadingOlder: false };
        listeners.forEach((fn) => fn());
        return { pageEnd: 20, turn: 1 };
      },
      find: async () => {},
      continueFind: async () => {},
      returnToLatest: async () => {},
    } as unknown as TerminalHistoryStore;

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<TerminalHistoryPage store={store} strings={makeStrings()} />);
    });

    const olderButton = container.querySelector<HTMLButtonElement>(".terminal-history-older")!;
    const hitButton = container.querySelector<HTMLButtonElement>(".terminal-history-results button")!;

    // Start slow loadOlder #1, then jump to hit before #1 finishes.
    await act(async () => {
      olderButton.click();
    });
    expect(loadResolvers.length).toBe(1);

    await act(async () => {
      hitButton.click();
      await Promise.resolve();
    });

    // Clicking Earlier on the new page must immediately fire loadOlder #2 even while #1 is still in flight.
    await act(async () => {
      olderButton.click();
    });
    expect(loadResolvers.length).toBe(2);

    // Stale loadOlder #1 resolving must NOT unlock loadOlder #2.
    await act(async () => {
      loadResolvers[0]!();
      await Promise.resolve();
    });
    await act(async () => {
      olderButton.click();
    });
    expect(loadResolvers.length).toBe(2);

    // Finishing loadOlder #2 unlocks for a subsequent loadOlder #3.
    await act(async () => {
      loadResolvers[1]!();
      await Promise.resolve();
    });
    await act(async () => {
      olderButton.click();
    });
    expect(loadResolvers.length).toBe(3);
  });

  test("blocks loadOlder while a remote jump is pending on the real store so Earlier never stays disabled after the jump finishes", async () => {
    const pageCalls: Array<number | undefined> = [];
    const resolvers = new Map<number, (page: TranscriptPage) => void>();
    const hit: TranscriptHit = { pageEnd: 20, turn: 0, role: "user", snippet: "distant hit" };
    const provider: TranscriptProvider = {
      call: (method, params) => {
        if (method === TERMINAL_HISTORY_FIND) {
          return Promise.resolve({ hits: [hit], before: null }) as never;
        }
        const before = (params as { before?: number }).before;
        pageCalls.push(before);
        if (before === undefined) {
          return Promise.resolve({
            key: "k",
            title: "Shell",
            createdMs: 0,
            updatedMs: 0,
            turns: [{ prompt: "latest", answer: "ok", tools: [] }],
            before: 50,
            pageEnd: 100,
          }) as never;
        }
        return new Promise<TranscriptPage>((resolve) => {
          resolvers.set(before, resolve);
        }) as never;
      },
    };

    const store = new TerminalHistoryStore(provider, "k");
    await store.load();
    await store.find("distant");

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<TerminalHistoryPage store={store} strings={makeStrings()} />);
    });

    const olderButton = () => container!.querySelector<HTMLButtonElement>(".terminal-history-older")!;
    const hitButton = () => container!.querySelector<HTMLButtonElement>(".terminal-history-results button")!;

    // 1. Start loadOlder #1 (before=50), leaving it pending.
    await act(async () => {
      olderButton().click();
    });
    expect(pageCalls).toEqual([undefined, 50]);
    expect(store.getSnapshot().loadingOlder).toBe(true);

    // 2. Start remote jump (before=20) while loadOlder #1 is still pending.
    await act(async () => {
      hitButton().click();
    });
    expect(pageCalls).toEqual([undefined, 50, 20]);
    expect(store.getSnapshot().loadingOlder).toBe(false);

    // 3. Clicking Earlier (or calling store.loadOlder directly) while the remote jump is still pending must be blocked.
    await act(async () => {
      olderButton().click();
      await store.loadOlder();
    });
    expect(pageCalls).toEqual([undefined, 50, 20]);
    expect(store.getSnapshot().loadingOlder).toBe(false);

    // 4. Remote jump resolves first, updating before -> 10.
    await act(async () => {
      resolvers.get(20)!({
        key: "k",
        title: "Shell",
        createdMs: 0,
        updatedMs: 0,
        turns: [{ prompt: "jumped-turn", answer: "ok", tools: [] }],
        before: 10,
        pageEnd: 20,
      });
      await Promise.resolve();
    });
    flushRafs();
    expect(store.getSnapshot().before).toBe(10);
    expect(store.getSnapshot().loadingOlder).toBe(false);
    expect(olderButton().disabled).toBe(false);

    // 5. Stale loadOlder #1 resolving late does not corrupt state.
    await act(async () => {
      resolvers.get(50)!({
        key: "k",
        title: "Shell",
        createdMs: 0,
        updatedMs: 0,
        turns: [{ prompt: "stale-older", answer: "no", tools: [] }],
        before: 40,
        pageEnd: 50,
      });
      await Promise.resolve();
    });
    expect(store.getSnapshot().before).toBe(10);
    expect(store.getSnapshot().loadingOlder).toBe(false);

    // 6. Clicking Earlier on the jumped page works immediately and fetches before=10.
    await act(async () => {
      olderButton().click();
    });
    expect(pageCalls).toEqual([undefined, 50, 20, 10]);
    await act(async () => {
      resolvers.get(10)!({
        key: "k",
        title: "Shell",
        createdMs: 0,
        updatedMs: 0,
        turns: [{ prompt: "earlier-on-jumped-page", answer: "ok", tools: [] }],
        before: null,
        pageEnd: 10,
      });
      await Promise.resolve();
    });
    flushRafs();
    expect(store.getSnapshot().loadingOlder).toBe(false);
    expect(store.getSnapshot().turns[0]?.prompt).toBe("earlier-on-jumped-page");
  });
});
