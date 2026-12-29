import { afterEach, describe, expect, test } from "bun:test";
import {
  agentRef,
  resetSessionRefs,
  resolveSessionRef,
  setKnownSessionRefHosts,
  setSessionRefResolver,
  subscribeSessionRefs,
} from "../src/agent-session/acpmux/conversation/sessionRefs";
import { modelChipIconShown, setModelChipIcon } from "../src/agent-session/acpmux/modelChipIcon";
import {
  modelCatalogStateForTests,
  receiveModelCatalog,
  resetModelCatalogForTests,
} from "../src/agent-session/acpmux/modelCatalogHost";
import {
  resetWarmNewTabForTests,
  seedWarmNewTab,
  warmNewTabSessions,
} from "../src/agent-session/acpmux/newtab/warmSnapshot";
import { blockWrapOf, outputWraps, setBlockWrap } from "../src/agent-session/acpmux/conversation/blockWrap";
import {
  draftFrom,
  draftsFrom,
  dropStashed,
  resetStashForTests,
  setStashTab,
  stashDraft,
  stashedNow,
  stashPreview,
  type StashTransport,
} from "../src/agent-session/acpmux/composer/draftStash";
import { sizeStore, startPopupResize } from "../src/ui/popupResizeDrag";

afterEach(() => {
  resetSessionRefs();
  setSessionRefResolver(undefined);
  setModelChipIcon(true);
  resetModelCatalogForTests();
  resetWarmNewTabForTests();
  resetStashForTests();
});

describe("Wave 117: 120Hz hot-path optimizations", () => {
  test("sessionRefs agentRef avoids split allocation and COW listeners guard mid-dispatch unsubscribe", async () => {
    expect(agentRef("host-a/my-session")).toEqual({ kind: "name", query: "host-a/my-session" });
    expect(agentRef("10/31")).toBeUndefined();
    expect(agentRef("src/app.ts")).toBeUndefined();
    expect(agentRef("plain-text")).toBeUndefined();

    const hits: string[] = [];
    let unsub2 = () => {};
    const unsub1 = subscribeSessionRefs(() => {
      hits.push("1");
      unsub2();
    });
    unsub2 = subscribeSessionRefs(() => hits.push("2"));

    setKnownSessionRefHosts(["host-a"]);
    expect(hits).toEqual(["1"]);

    setSessionRefResolver(async () => ({ session: { sessionId: "s-1", name: "my-session", host: "host-a" } }));
    const resolved = await resolveSessionRef("host-a/my-session");
    expect(resolved?.sessionId).toBe("s-1");
    expect(hits).toEqual(["1", "1"]);

    unsub1();
  });

  test("modelChipIcon toggles cleanly", () => {
    setModelChipIcon(false);
    expect(modelChipIconShown()).toBe(false);
    setModelChipIcon(true);
    expect(modelChipIconShown()).toBe(true);
  });

  test("modelCatalogHost receiveModelCatalog settles provisional state cleanly", () => {
    receiveModelCatalog({ catalog: null, user: undefined });
    expect(modelCatalogStateForTests().provisional).toBe(false);
  });

  test("warmSnapshot seedWarmNewTab filters malformed entries without Array.filter", () => {
    seedWarmNewTab(
      JSON.stringify({
        sessions: [null, { nope: 1 }, { sessionId: "s-a", title: "Alpha" }, { sessionId: "s-b", title: "Beta" }],
      }),
    );
    expect(warmNewTabSessions().map((s) => s.sessionId)).toEqual(["s-a", "s-b"]);
  });

  test("blockWrap outputWraps detects tables vs prose without per-line trim allocations", () => {
    expect(outputWraps("a long single line of prose output without columns")).toBe(true);
    expect(outputWraps("PID   CMD\n101   node\n102   bun\n")).toBe(false);
    expect(outputWraps("   \n\t\nhello world\n")).toBe(true);
    expect(outputWraps("a  b\nc  d\n\u2003\n\u2003\n\u2003")).toBe(false);

    setBlockWrap("code", true);
    expect(blockWrapOf("code")).toBe(true);
    setBlockWrap("code", false);
    expect(blockWrapOf("code")).toBe(false);
  });

  test("draftStash parses drafts, pushes/drops without filter chains, and handles tab listeners", async () => {
    expect(draftFrom({ id: "d1", text: "hi", at: 1, attachments: [null, { kind: "image" }] })?.attachments.length).toBe(
      1,
    );
    expect(draftsFrom({ drafts: [null, { id: "d1", text: "hello   world", at: 2 }] }).length).toBe(1);
    expect(stashPreview({ id: "d1", text: "  hello\n\tworld  ", at: 1, attachments: [] })).toBe("hello world");

    const store: Record<string, { id: string; text: string; at: number; attachments: unknown[] }[]> = {};
    const transport: StashTransport = {
      async list(chat) {
        return { drafts: store[chat] ?? [] };
      },
      async push(chat, text, attachments) {
        const draft = {
          id: `id-${(store[chat]?.length ?? 0) + 1}`,
          text,
          at: Date.now(),
          attachments: [...attachments],
        };
        store[chat] = [draft, ...(store[chat] ?? [])];
        return { draft };
      },
      async get() {
        return {};
      },
      async drop(chat, id) {
        store[chat] = (store[chat] ?? []).filter((d) => d.id !== id);
        return {};
      },
      async move() {
        return { ids: [] };
      },
    };

    resetStashForTests(transport);
    expect(await stashDraft("c1", "first draft", [])).toBe(true);
    expect(await stashDraft("c1", "second draft", [])).toBe(true);
    expect(stashedNow("c1").length).toBe(2);
    const firstId = stashedNow("c1")[0]!.id;
    expect(await dropStashed("c1", firstId)).toBe(true);
    expect(stashedNow("c1").length).toBe(1);
    setStashTab("tab-1");
  });

  test("popupResizeDrag sizeStore COW listeners skip unsubscribed listeners mid-dispatch", () => {
    const key = "cmux.test.wave117.size";
    globalThis.localStorage?.removeItem(key);
    const store = sizeStore(key, 120);
    const seen: string[] = [];
    let unsub2 = () => {};
    const unsub1 = store.subscribe(() => {
      seen.push("1");
      unsub2();
    });
    unsub2 = store.subscribe(() => seen.push("2"));

    store.set(240);
    expect(store.get()).toBe(240);
    expect(seen).toEqual(["1"]);

    store.set(300);
    expect(store.get()).toBe(300);
    expect(seen).toEqual(["1", "1"]);

    unsub1();
    globalThis.localStorage?.removeItem(key);
  });

  test("startPopupResize skips redundant style writes on repeated rounded frames and updates on positioner shift", () => {
    const docListeners = new Map<string, Set<(e: Event) => void>>();
    let rafQueue: Array<() => void> = [];
    const fakeWin = {
      getComputedStyle: () => ({ getPropertyValue: () => "" }),
      requestAnimationFrame(cb: () => void) {
        rafQueue.push(cb);
        return rafQueue.length;
      },
      cancelAnimationFrame() {
        rafQueue = [];
      },
      addEventListener(type: string, fn: (e: Event) => void) {
        let set = docListeners.get(type);
        if (!set) {
          set = new Set();
          docListeners.set(type, set);
        }
        set.add(fn);
      },
      removeEventListener(type: string, fn: (e: Event) => void) {
        docListeners.get(type)?.delete(fn);
      },
    };
    const fakeDoc = {
      defaultView: fakeWin,
      documentElement: { hasAttribute: () => false },
      visibilityState: "visible",
      addEventListener(type: string, fn: (e: Event) => void) {
        let set = docListeners.get(type);
        if (!set) {
          set = new Set();
          docListeners.set(type, set);
        }
        set.add(fn);
      },
      removeEventListener(type: string, fn: (e: Event) => void) {
        docListeners.get(type)?.delete(fn);
      },
    };

    let widthWrites = 0;
    let heightWrites = 0;
    let translateWrites = 0;
    let curWidth = "";
    let curHeight = "";
    let curTranslate = "";
    let posLeft = 100;
    const posTop = 50;

    const positioner = {
      style: {
        getPropertyValue: (name: string) =>
          name === "--available-width" ? "600" : name === "--available-height" ? "500" : "",
      },
      getBoundingClientRect: () => ({
        left: posLeft,
        top: posTop,
        right: posLeft + 200,
        bottom: posTop + 200,
        width: 200,
        height: 200,
      }),
    };

    const popupStyle = {
      minWidth: "",
      maxWidth: "",
      minHeight: "",
      maxHeight: "",
      get width() {
        return curWidth;
      },
      set width(v: string) {
        widthWrites += 1;
        curWidth = v;
      },
      get height() {
        return curHeight;
      },
      set height(v: string) {
        heightWrites += 1;
        curHeight = v;
      },
      get translate() {
        return curTranslate;
      },
      set translate(v: string) {
        translateWrites += 1;
        curTranslate = v;
      },
    };

    const popup = {
      ownerDocument: fakeDoc,
      parentElement: positioner,
      style: popupStyle,
      getBoundingClientRect: () => ({ left: 100, top: 50, right: 300, bottom: 250, width: 200, height: 200 }),
    } as unknown as HTMLElement;

    const grip = { dataset: {} as Record<string, string>, setPointerCapture() {} } as unknown as HTMLElement;

    let observerCb: (() => void) | undefined;
    let disconnected = false;
    const prevMO = globalThis.MutationObserver;
    (globalThis as unknown as { MutationObserver: unknown }).MutationObserver = class {
      private cb: () => void;
      private isPositioner = false;
      constructor(cb: () => void) {
        this.cb = cb;
      }
      observe(target: unknown) {
        if (target === positioner) {
          this.isPositioner = true;
          observerCb = this.cb;
        }
      }
      disconnect() {
        if (this.isPositioner) disconnected = true;
      }
    };

    let ended: { width?: number; height?: number } | undefined;
    try {
      const started = startPopupResize(
        {
          button: 0,
          clientX: 300,
          clientY: 250,
          pointerId: 1,
          currentTarget: grip,
          preventDefault() {},
          stopPropagation() {},
        },
        {
          popup,
          axes: "both",
          fromEnd: false,
          fromTop: false,
          least: { width: 100, height: 100 },
          bound: { left: 0, right: 800, top: 0, bottom: 600 },
          onEnd(size) {
            ended = size;
          },
        },
      );
      expect(started).toBe(true);

      const fireMove = (clientX: number, clientY: number) => {
        for (const fn of docListeners.get("pointermove") ?? []) {
          fn({ pointerId: 1, buttons: 1, clientX, clientY } as unknown as Event);
        }
        const pending = rafQueue.splice(0);
        for (const cb of pending) cb();
      };

      fireMove(320.2, 270.2);
      expect(curWidth).toBe("220px");
      expect(curHeight).toBe("220px");
      expect(widthWrites).toBe(1);
      expect(heightWrites).toBe(1);

      // Repeated frame rounding to the exact same 220x220 skips redundant DOM style writes.
      fireMove(320.4, 270.4);
      expect(widthWrites).toBe(1);
      expect(heightWrites).toBe(1);

      // Next move changes rounded size -> writes again.
      fireMove(350, 290);
      expect(curWidth).toBe("250px");
      expect(curHeight).toBe("240px");
      expect(widthWrites).toBe(2);
      expect(heightWrites).toBe(2);

      // Positioner shifts -> pin() updates translate.
      posLeft = 112;
      observerCb?.();
      expect(curTranslate).toBe("-12px 0px");
      expect(translateWrites).toBe(1);

      // Positioner shifts back to anchor -> translate clears and observer disconnects after pointerup.
      posLeft = 100;
      for (const fn of docListeners.get("pointerup") ?? []) {
        fn({ pointerId: 1 } as unknown as Event);
      }
      expect(curTranslate).toBe("");
      expect(disconnected).toBe(true);
      expect(ended).toEqual({ width: 250, height: 240 });
    } finally {
      globalThis.MutationObserver = prevMO;
    }
  });
});
