import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import React, { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

type SavedGlobals = Array<readonly [key: string, had: boolean, value: unknown]>;
type PendingTimer = { id: number; at: number; fn: () => void };

const DOM_GLOBALS = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "Element",
  "Node",
  "DOMParser",
  "Event",
  "CustomEvent",
  "MouseEvent",
  "KeyboardEvent",
  "MutationObserver",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;

function saveGlobals(): SavedGlobals {
  const saved: SavedGlobals = [];
  const g = globalThis as Record<string, unknown>;
  for (const key of DOM_GLOBALS) saved.push([key, key in g, g[key]]);
  return saved;
}

function createDom(html = "<!doctype html><html><body><div id='root'></div></body></html>") {
  const dom = new JSDOM(html, { url: "https://cmux.test/" });
  const g = globalThis as Record<string, unknown>;
  g.window = dom.window;
  g.document = dom.window.document;
  g.navigator = dom.window.navigator;
  g.HTMLElement = dom.window.HTMLElement;
  g.Element = dom.window.Element;
  g.Node = dom.window.Node;
  g.DOMParser = dom.window.DOMParser;
  g.Event = dom.window.Event;
  g.CustomEvent = dom.window.CustomEvent;
  g.MouseEvent = dom.window.MouseEvent;
  g.KeyboardEvent = dom.window.KeyboardEvent;
  g.MutationObserver = dom.window.MutationObserver;
  g.IS_REACT_ACT_ENVIRONMENT = true;
  return dom;
}

function setDocumentHidden(doc: Document, hidden: boolean): void {
  if (hidden) {
    doc.documentElement.setAttribute("data-cmux-page-hidden", "true");
  } else {
    doc.documentElement.removeAttribute("data-cmux-page-hidden");
  }
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    value: hidden ? "hidden" : "visible",
  });
  Object.defineProperty(doc, "hidden", {
    configurable: true,
    value: hidden,
  });
  doc.dispatchEvent(new doc.defaultView!.Event("visibilitychange"));
}

async function flushMicrotasks(turns = 6): Promise<void> {
  for (let i = 0; i < turns; i += 1) {
    await Promise.resolve();
  }
}

let activeDom: JSDOM | undefined;
let activeSaved: SavedGlobals | undefined;
let activeRoot: Root | undefined;
const cleanups: Array<() => void> = [];

afterEach(async () => {
  while (cleanups.length > 0) {
    cleanups.pop()!();
  }
  if (activeRoot) {
    act(() => {
      activeRoot!.unmount();
    });
    activeRoot = undefined;
  }
  if (activeDom && activeSaved) {
    const dom = activeDom;
    const saved = activeSaved;
    activeDom = undefined;
    activeSaved = undefined;
    await teardownDom(saved, { window: dom.window });
  }
});

describe("Wave 4G: parked-tab hibernation", () => {
  test("FactsHoverCard defers idle chunk preload while hidden and schedules on reveal", async () => {
    activeSaved = saveGlobals();
    activeDom = createDom();
    const doc = activeDom.window.document;
    setDocumentHidden(doc, true);

    const g = globalThis as Record<string, unknown>;
    const origRic = g.requestIdleCallback;
    const ricCallbacks: Array<() => void> = [];
    g.requestIdleCallback = (cb: () => void) => {
      ricCallbacks.push(cb);
      return ricCallbacks.length;
    };
    cleanups.push(() => {
      if (origRic === undefined) delete g.requestIdleCallback;
      else g.requestIdleCallback = origRic;
    });

    const mod = await importWithDom(() => import("../src/agent-session/acpmux/chips/FactsHoverCard"));

    const container = doc.getElementById("root")!;
    activeRoot = createRoot(container);
    act(() => {
      activeRoot!.render(
        <div>
          <mod.WithFacts facts={[{ label: "Path", value: "/tmp/project" }]}>
            {(trigger) => (
              <button type="button" {...trigger}>
                chip
              </button>
            )}
          </mod.WithFacts>
          <mod.WithFacts facts={[]}>{(trigger) => <span {...trigger}>empty</span>}</mod.WithFacts>
        </div>,
      );
    });

    expect(ricCallbacks.length).toBe(0);
    expect(container.querySelector("button")?.getAttribute("aria-describedby")).toBeTruthy();
    expect(container.querySelector("span")?.getAttribute("aria-describedby")).toBeNull();

    act(() => {
      setDocumentHidden(doc, false);
    });
    expect(ricCallbacks.length).toBe(1);
  });

  test("FactsHoverCard detaches visibility listeners on hidden hover overwrite and hidden unmount", async () => {
    activeSaved = saveGlobals();
    activeDom = createDom();
    const doc = activeDom.window.document;
    setDocumentHidden(doc, true);

    let visAdds = 0;
    let visRemoves = 0;
    const origAdd = doc.addEventListener.bind(doc);
    const origRemove = doc.removeEventListener.bind(doc);
    doc.addEventListener = ((
      type: string,
      listener: EventListenerOrEventListenerObject,
      opts?: boolean | AddEventListenerOptions,
    ) => {
      if (type === "visibilitychange") visAdds += 1;
      return origAdd(type, listener, opts);
    }) as typeof doc.addEventListener;
    doc.removeEventListener = ((
      type: string,
      listener: EventListenerOrEventListenerObject,
      opts?: boolean | AddEventListenerOptions,
    ) => {
      if (type === "visibilitychange") visRemoves += 1;
      return origRemove(type, listener, opts);
    }) as typeof doc.removeEventListener;

    const freshPath = "../src/agent-session/acpmux/chips/FactsHoverCard.tsx?w4g-vis-leak";
    const mod = await importWithDom(
      () => import(freshPath) as Promise<typeof import("../src/agent-session/acpmux/chips/FactsHoverCard")>,
    );
    const mount = doc.getElementById("root")!;
    activeRoot = createRoot(mount);

    // 1) Hidden mount -> unmount while still hidden must detach its visibilitychange listener.
    act(() => {
      activeRoot!.render(
        <mod.WithFacts facts={[{ label: "a", value: "1" }]}>
          {(trigger) => (
            <button type="button" {...trigger}>
              row
            </button>
          )}
        </mod.WithFacts>,
      );
    });
    expect(visAdds).toBeGreaterThan(0);
    act(() => {
      activeRoot!.unmount();
    });
    expect(visRemoves).toBe(visAdds);

    // 2) Hidden mount -> hover intent (wanted=false) -> unmount while still hidden must detach cleanly.
    activeRoot = createRoot(mount);
    act(() => {
      activeRoot!.render(
        <mod.WithFacts facts={[{ label: "b", value: "2" }]}>
          {(trigger) => (
            <button type="button" {...trigger}>
              row2
            </button>
          )}
        </mod.WithFacts>,
      );
    });
    const btn = mount.querySelector("button")!;
    act(() => {
      btn.dispatchEvent(new activeDom!.window.MouseEvent("pointerover", { bubbles: true, clientX: 10, clientY: 10 }));
    });
    await flushMicrotasks();
    act(() => {
      activeRoot!.unmount();
    });
    expect(visRemoves).toBe(visAdds);

    // 3) Hidden mount -> hover intent -> loadFactsCard() -> unmount must not leak prior listener.
    activeRoot = createRoot(mount);
    act(() => {
      activeRoot!.render(
        <mod.WithFacts facts={[{ label: "c", value: "3" }]}>
          {(trigger) => (
            <button type="button" {...trigger}>
              row3
            </button>
          )}
        </mod.WithFacts>,
      );
    });
    const btn3 = mount.querySelector("button")!;
    act(() => {
      btn3.dispatchEvent(new activeDom!.window.MouseEvent("pointerover", { bubbles: true, clientX: 12, clientY: 12 }));
    });
    await flushMicrotasks();
    await mod.loadFactsCard();
    act(() => {
      activeRoot!.unmount();
    });
    activeRoot = undefined;
    expect(visRemoves).toBe(visAdds);
  });

  test("QueuedImages pauses retry backoff timers while hidden and deduplicates keys in O(N)", async () => {
    activeSaved = saveGlobals();
    activeDom = createDom();
    const doc = activeDom.window.document;
    const win = activeDom.window;

    let now = 10_000;
    const origNow = Date.now;
    const origSetTimeout = globalThis.setTimeout;
    const origClearTimeout = globalThis.clearTimeout;
    const timers = new Map<number, PendingTimer>();
    let nextTimerId = 1;

    Date.now = () => now;
    (globalThis as unknown as Record<string, unknown>).setTimeout = (fn: () => void, ms = 0) => {
      const id = nextTimerId++;
      timers.set(id, { id, at: now + ms, fn });
      return id;
    };
    (globalThis as unknown as Record<string, unknown>).clearTimeout = (id?: number) => {
      if (id !== undefined) timers.delete(id);
    };
    cleanups.push(() => {
      Date.now = origNow;
      globalThis.setTimeout = origSetTimeout;
      globalThis.clearTimeout = origClearTimeout;
    });

    const mod = await importWithDom(() => import("../src/agent-session/acpmux/QueuedImages"));

    let readCalls = 0;
    const read = async (_id: string) => {
      readCalls += 1;
      return readCalls >= 2 ? "data:image/png;base64,AAAA" : undefined;
    };
    const t = ((key: string) => key) as never;

    const container = doc.getElementById("root")!;
    activeRoot = createRoot(container);
    act(() => {
      activeRoot!.render(
        React.createElement(mod.QueuedImages, {
          images: [
            { id: "img-a", mimeType: "image/png" },
            { id: "img-a", mimeType: "image/png", src: "data:image/png;base64,BBBB" },
          ],
          t,
          read,
        }),
      );
    });
    await act(async () => {
      await flushMicrotasks();
    });

    expect(readCalls).toBe(1);
    expect(timers.size).toBe(1);
    expect(container.querySelectorAll(".acpmux-queued-image-slot").length).toBe(2);

    // Hide cancels pending retry timer.
    act(() => {
      setDocumentHidden(doc, true);
    });
    expect(timers.size).toBe(0);

    // Reveal after deadline elapsed retries immediately without scheduling another timer.
    now += mod.READ_RETRY_MS + 50;
    await act(async () => {
      setDocumentHidden(doc, false);
      await flushMicrotasks();
    });
    expect(readCalls).toBe(2);
    expect(timers.size).toBe(0);
    expect(container.querySelector("img")?.getAttribute("src")).toBe("data:image/png;base64,AAAA");
    expect(win.document).toBe(doc);
  });

  test("SteerQueue pauses DONE_MS clear timer while hidden and flushes elapsed deadline on reveal", async () => {
    activeSaved = saveGlobals();
    activeDom = createDom();
    const doc = activeDom.window.document;
    const win = activeDom.window;

    let now = 50_000;
    const origNow = Date.now;
    const origWinSet = win.setTimeout.bind(win);
    const origWinClear = win.clearTimeout.bind(win);
    const timers = new Map<number, PendingTimer>();
    let nextId = 1;

    Date.now = () => now;
    (win as unknown as Record<string, unknown>).setTimeout = (fn: () => void, ms = 0) => {
      const id = nextId++;
      timers.set(id, { id, at: now + ms, fn });
      return id;
    };
    (win as unknown as Record<string, unknown>).clearTimeout = (id?: number) => {
      if (id !== undefined) timers.delete(id);
    };
    cleanups.push(() => {
      Date.now = origNow;
      (win as unknown as Record<string, unknown>).setTimeout = origWinSet;
      (win as unknown as Record<string, unknown>).clearTimeout = origWinClear;
    });

    const mod = await importWithDom(() => import("../src/agent-session/acpmux/steerQueue/SteerQueue"));

    const actions = {
      steer: async () => undefined,
      redirect: async () => undefined,
      stop: async () => undefined,
      fork: async () => undefined,
      open: async () => undefined,
    };
    const items = [
      {
        sessionId: "s1",
        title: "Alpha",
        reason: "running" as const,
        running: true,
        at: now - 5_000,
        harness: "claude",
        host: "local",
      },
    ];

    const container = doc.getElementById("root")!;
    activeRoot = createRoot(container);
    act(() => {
      activeRoot!.render(
        React.createElement(mod.SteerQueue, {
          items,
          now,
          actions,
          onClose: () => {},
          look: "split",
        }),
      );
    });

    // Split detail metadata includes harness and host.
    const meta = container.querySelector(".acpmux-steer-detail-meta")?.textContent ?? "";
    expect(meta).toContain("claude");
    expect(meta).toContain("local");

    // Trigger steer by typing and pressing Enter.
    const input = container.querySelector<HTMLInputElement>(".acpmux-steer-field")!;
    const setter = Object.getOwnPropertyDescriptor(win.HTMLInputElement.prototype, "value")!.set!;
    act(() => {
      setter.call(input, "check tests");
      input.dispatchEvent(new win.Event("input", { bubbles: true }));
    });
    await act(async () => {
      input.dispatchEvent(new win.KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
      await flushMicrotasks();
    });

    // Done state armed a timer.
    expect(container.querySelector('[data-step="done"]')).not.toBeNull();
    expect(timers.size).toBe(1);

    // Hide cancels the timer.
    act(() => {
      setDocumentHidden(doc, true);
    });
    expect(timers.size).toBe(0);

    // Reveal after DONE_MS elapsed immediately clears done state.
    now += 3_000;
    act(() => {
      setDocumentHidden(doc, false);
    });
    expect(container.querySelector('[data-step="done"]')).toBeNull();
  });

  test("useWaitingControls disconnects MutationObserver while hidden and catches up on reveal", async () => {
    activeSaved = saveGlobals();
    activeDom = createDom();
    const doc = activeDom.window.document;

    let observeCalls = 0;
    let disconnectCalls = 0;
    let activeObservers = 0;
    const OrigMO = activeDom.window.MutationObserver;
    class TrackingMO {
      private inner: MutationObserver;
      private connected = false;
      constructor(cb: MutationCallback) {
        this.inner = new OrigMO(cb);
      }
      observe(target: Node, opts?: MutationObserverInit) {
        observeCalls += 1;
        if (!this.connected) {
          this.connected = true;
          activeObservers += 1;
        }
        this.inner.observe(target, opts);
      }
      disconnect() {
        disconnectCalls += 1;
        if (this.connected) {
          this.connected = false;
          activeObservers -= 1;
        }
        this.inner.disconnect();
      }
      takeRecords() {
        return this.inner.takeRecords();
      }
    }
    (globalThis as Record<string, unknown>).MutationObserver = TrackingMO;
    cleanups.push(() => {
      (globalThis as Record<string, unknown>).MutationObserver = OrigMO;
    });

    const mod = await importWithDom(() => import("../src/pages/settings/cardWindow"));

    const host = doc.createElement("div");
    const firstBtn = doc.createElement("button");
    host.appendChild(firstBtn);
    doc.body.appendChild(host);

    function Harness({ busy }: { busy: boolean }) {
      mod.useWaitingControls(host, "button", busy, 0);
      return null;
    }

    const container = doc.getElementById("root")!;
    activeRoot = createRoot(container);
    act(() => {
      activeRoot!.render(React.createElement(Harness, { busy: true }));
    });
    expect(firstBtn.getAttribute("aria-disabled")).toBe("true");
    expect(observeCalls).toBe(1);
    expect(activeObservers).toBe(1);

    // Hide disconnects observer; button added while hidden is caught up on reveal.
    act(() => {
      setDocumentHidden(doc, true);
    });
    expect(activeObservers).toBe(0);
    expect(disconnectCalls).toBe(1);

    const addedWhileHidden = doc.createElement("button");
    host.appendChild(addedWhileHidden);
    expect(addedWhileHidden.hasAttribute("aria-disabled")).toBe(false);

    act(() => {
      setDocumentHidden(doc, false);
    });
    expect(activeObservers).toBe(1);
    expect(addedWhileHidden.getAttribute("aria-disabled")).toBe("true");

    // Clearing busy removes aria-disabled from both buttons.
    act(() => {
      activeRoot!.render(React.createElement(Harness, { busy: false }));
    });
    expect(firstBtn.hasAttribute("aria-disabled")).toBe(false);
    expect(addedWhileHidden.hasAttribute("aria-disabled")).toBe(false);
    expect(activeObservers).toBe(0);
    host.remove();
  });
});

describe("Wave 4G: hot-path allocation & parity regressions", () => {
  test("home-channels/transcript/rows preserves readers, receipts, RowCache, reactions, and typing", async () => {
    const mod = await import("../src/pages/home-channels/transcript/rows");
    const readers = mod.readersOf(
      { me: { seq: 5, at: 500 }, zoe: { seq: 4, at: 400 }, amy: { seq: 3, at: 300 } },
      "me",
    );
    expect(readers.map((r) => r.id)).toEqual(["amy", "zoe"]);

    const conversation = {
      id: "conv-1",
      owner: "local" as const,
      kind: "group" as const,
      title: "Team",
      participants: [
        { id: "me", name: "Me", kind: "human" as const, chief: false },
        { id: "amy", name: "Amy", kind: "agent" as const, chief: false },
      ],
      lastSeq: 2,
      rev: 1,
      unread: 0,
      mentions: 0,
      muted: false,
      pinned: false,
      updatedAt: 1000,
    };
    const msg1 = {
      id: "m1",
      conversation: "conv-1",
      seq: 1,
      author: "me",
      createdAt: 1_000,
      retracted: false,
      parts: [{ type: "text" as const, text: "hi", mentions: [] }],
      reactions: [{ partIndex: 0, value: "👍", author: "amy" }],
    };
    const msg2 = {
      id: "m2",
      conversation: "conv-1",
      seq: 2,
      author: "amy",
      createdAt: 2_000,
      retracted: false,
      parts: [{ type: "text" as const, text: "hello", mentions: [] }],
      reactions: [],
    };
    const cache = new mod.RowCache();
    const data = {
      me: "me",
      conversation,
      messages: [msg1, msg2],
      pending: [{ key: "p1", conversation: "conv-1", text: "oops", createdAt: 3_000, failed: true }],
      readCursors: { amy: { seq: 1, at: 1_500 } },
      typing: ["me", "amy"],
    };
    const first = mod.transcriptRows(data, 4_000, cache);
    const second = mod.transcriptRows(data, 4_000, cache);
    expect(first.some((r) => r.kind === "receipt" && r.receipt === "read")).toBe(true);
    expect(first.some((r) => r.kind === "label" && r.label === "notDelivered")).toBe(true);
    expect(first.some((r) => r.kind === "typing" && r.participants.join(",") === "amy")).toBe(true);
    // Cached rows retain object identity across identical calls.
    expect(second[1]).toBe(first[1]);
  });

  test("relativeTime formats relative, exact, replyTime, replyMenuTime, and messageAge consistently", async () => {
    const mod = await import("../src/agent-session/acpmux/conversation/relativeTime");
    const now = Date.UTC(2026, 9, 20, 18, 0, 0);
    expect(mod.relativeTime(now - 20_000, now, "en-US")).toBe("just now");
    expect(mod.relativeTime(now - 5 * 60_000, now, "en-US")).toBe("5 minutes ago");
    expect(mod.messageAge(now - 2 * 3_600_000, now, "en-US")).toBe("2 hours ago");
    expect(mod.replyTime(now - 86_400_000, now, "en-US")).not.toContain("2026");
    expect(mod.replyTime(Date.UTC(2025, 9, 18, 12, 0, 0), now, "en-US")).toContain("2025");
    // Fast-path (>3 days) matches exactTime.
    const oldAt = now - 10 * 86_400_000;
    expect(mod.replyMenuTime(oldAt, now, "en-US")).toBe(mod.exactTime(oldAt, "en-US"));
    expect(mod.replyMenuTime(now - 60_000, now, "en-US")).toContain("Today");
    expect(mod.messageAgeWidest("en-US")).toContain("just now");
    mod.resetAgesWidestCacheForTest();
  });

  test("teamAuditModel, cloudMachineMenu, and composerPlusRegistry preserve exact behavior", async () => {
    const auditMod = await import("../src/agent-session/acpmux/teamAudit/teamAuditModel");
    expect(auditMod.teamAuditParams("7d", "person", Date.UTC(2026, 9, 20), "json", {})).not.toHaveProperty("where");
    expect(auditMod.teamAuditParams("7d", "person", Date.UTC(2026, 9, 20), "json", { repo: "a/b" })).toHaveProperty(
      "where",
    );
    const parsed = auditMod.readTeamAudit({
      status: "ok",
      audit: {
        scope: "team",
        groupBy: "day",
        privacy: "full",
        range: { since: "2026-10-14", until: "2026-10-20" },
        totals: { inputTokens: 100, outputTokens: 50, turns: 2, toolCalls: 1, wallMs: 10, sessions: 1, machineMs: 5 },
        rows: [
          { key: "2026-10-20", turns: 2, inputTokens: 100, outlier: true },
          { key: "", turns: 99 },
        ],
      },
    });
    expect(parsed.kind).toBe("ready");
    if (parsed.kind === "ready") {
      expect(parsed.reply.rows.length).toBe(1);
      expect(parsed.reply.rows[0]!.outlier).toBe(true);
      expect(auditMod.auditRowLabel("day", parsed.reply.rows[0]!, "en-US")).toContain("Oct 20");
    }
    expect(auditMod.formatHitRate(0.5, "en-US")).toBe("50%");

    const cloudMod = await import("../src/agent-session/acpmux/cloudMachineMenu");
    const m1 = { id: "m1", name: "Box-A", stage: "ready" as const };
    const m1Dup = { id: "m1", name: "Box-A", stage: "paused" as const };
    const m2 = { id: "m2", name: "box-a", stage: "ready" as const };
    expect(cloudMod.chatCloudMachine({ hostKind: "cloud", peer: "box-a" }, [m1])).toBe(m1);
    expect(cloudMod.chatCloudMachine({ hostKind: "cloud", peer: "box-a" }, [m1, m1Dup])).toBe(m1Dup);
    expect(cloudMod.chatCloudMachine({ hostKind: "cloud", peer: "box-a" }, [m1, m2])).toBeUndefined();
    expect(cloudMod.chatCloudMachine({ hostKind: "local", peer: "box-a" }, [m1])).toBeUndefined();

    const plusMod = await import("../src/agent-session/acpmux/composerPlusRegistry");
    expect(plusMod.isComposerCommand("composer.attachFiles")).toBe(true);
    expect(plusMod.isComposerCommand("not.a.command")).toBe(false);
    const nativeExts = plusMod.nativeComposerExtensions([
      { id: "openBrowser", section: "tools", name: "Browser", description: "Open browser", icon: "" },
      { id: "toString", section: "tools", name: "Proto", description: "Safe icon lookup", icon: "" },
      { id: "", section: "tools", name: "Bad", description: "Skip", icon: "" },
    ]);
    expect(nativeExts.length).toBe(2);
    expect(nativeExts[0]!.icon).toBe("browser");
    expect(nativeExts[1]!.icon).toBe("terminal");
    const reg = plusMod.composerPlusRegistry({
      translate: ((k: string) => k) as never,
      extensions: nativeExts,
    });
    const sections = plusMod.composerPlusSections(reg);
    expect(sections.get("tools")?.length).toBe(2);
  });

  test("githubHTML imageSource matches WHATWG URL parity and renders srcset/table alignment", async () => {
    activeSaved = saveGlobals();
    activeDom = createDom();
    const mod = await importWithDom(() => import("../src/pages/github/githubHTML"));

    const cases = [
      "https://camo.githubusercontent.com",
      "https://camo.githubusercontent.com?a=1",
      "https://avatars.githubusercontent.com/u/42?s=40&v=4",
      "https://camo.githubusercontent.com/a/b/c.png",
      "https://camo.githubusercontent.com/a/../b.png",
      "https://camo.githubusercontent.com/%2e%2e/b.png",
      "https://camo.githubusercontent.com/a'b.png",
      "https://camo.githubusercontent.com/a?",
      "https://user:pass@camo.githubusercontent.com/a.png",
      "https://evil.example/a.png",
      "http://camo.githubusercontent.com/a.png",
      "  https://camo.githubusercontent.com/trimmed.png  ",
    ];
    const allowedHosts = new Set([
      "camo.githubusercontent.com",
      "private-user-images.githubusercontent.com",
      "user-images.githubusercontent.com",
      "avatars.githubusercontent.com",
    ]);
    for (const url of cases) {
      let expected: string | undefined;
      try {
        const u = new URL(url);
        expected =
          u.protocol === "https:" && allowedHosts.has(u.hostname) && !u.username && !u.password ? u.href : undefined;
      } catch {
        expected = undefined;
      }
      expect(mod.imageSource(url)).toBe(expected);
    }

    const rendered = mod.githubHTML(
      '<table><tr><td align="center"><img srcset="https://avatars.githubusercontent.com/u/1?s=40 1x, https://avatars.githubusercontent.com/u/1?s=80 2x" alt="a"></td></tr></table>',
      () => {},
    );
    expect(rendered?.length).toBe(1);
  });

  test("chatFontFaces, diff-viewer/git, and diff-languages/pack preserve exact behavior", async () => {
    const fontMod = await import("../src/agent-session/acpmux/chatFontFaces");
    const sampleData = "data:font/woff2;base64,AAAA";
    const faces = fontMod.resolveChatFontFaces({
      "B Font": sampleData,
      "A Font:italic": sampleData,
      "A Font": sampleData,
    });
    expect(faces.map((f) => `${f.family}:${f.italic}`)).toEqual(["A Font:false", "A Font:true", "B Font:false"]);
    expect(fontMod.chatFontFaceCss(faces)).toContain('font-family:"A Font"');
    expect(fontMod.chatFontFacesKey({ a: sampleData, b: 123 })).toContain("a\u0000");
    expect(fontMod.quoteFamilyStack(' "Folio Sans" , Georgia , serif ')).toBe('"Folio Sans", "Georgia", serif');
    expect(fontMod.measurableStack("Georgia, sans-serif")).toContain('"Georgia", sans-serif');

    const g = globalThis as Record<string, unknown>;
    const origPaneStrings = g.__cmuxPaneStrings;
    cleanups.push(() => {
      if (origPaneStrings === undefined) delete g.__cmuxPaneStrings;
      else g.__cmuxPaneStrings = origPaneStrings;
    });

    const gitMod = await import("../src/diff-viewer/git");
    const fakePage = { call: async () => ({}) } as never;
    expect(gitMod.diffGitSource(fakePage, [gitMod.DIFF_GIT_OPS.status])).toBeUndefined();
    const requiredOps = [
      gitMod.DIFF_GIT_OPS.status,
      gitMod.DIFF_GIT_OPS.diff,
      gitMod.DIFF_GIT_OPS.commit,
      gitMod.DIFF_GIT_OPS.push,
      gitMod.DIFF_GIT_OPS.stage,
      gitMod.DIFF_GIT_OPS.unstage,
    ];
    const sourceNoPr = gitMod.diffGitSource(fakePage, requiredOps);
    expect(sourceNoPr).toBeDefined();
    expect(sourceNoPr?.pullRequest).toBeUndefined();
    const sourceWithPr = gitMod.diffGitSource(fakePage, [...requiredOps, gitMod.DIFF_GIT_OPS.pullRequest]);
    expect(sourceWithPr?.pullRequest).toBeDefined();

    const packMod = await import("../src/diff-languages/pack");
    const pack = packMod.parseDiffLanguagePack({
      files: [
        {
          path: "sub\\my.language.json",
          text: JSON.stringify({
            id: "my-lang",
            grammar: "./../sub/my.tmLanguage.json",
            extensions: [" ml ", ""],
            aliases: ["MyLang"],
          }),
        },
        {
          path: "sub/my.tmLanguage.json",
          text: JSON.stringify({
            scopeName: "source.mylang",
            patterns: [{ match: "\\bfoo\\b" }],
            repository: { words: { patterns: [{ begin: "{", end: "}" }] } },
          }),
        },
        {
          path: "overrides.json",
          text: JSON.stringify({ extensions: { " h ": " c " } }),
        },
      ],
    });
    expect(pack.warnings).toEqual([]);
    expect(pack.languages.length).toBe(1);
    expect(pack.languages[0]!.extensions).toEqual(["ml"]);
    expect(pack.overrides.extensions).toEqual({ h: "c" });
  });
});
