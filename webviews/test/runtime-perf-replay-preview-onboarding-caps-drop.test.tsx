// l10n-allow-file: test fixtures and behavioral assertions, not shipped UI.
import { afterAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement } from "react";
import { createRoot } from "react-dom/client";
import type { EventRecord } from "../src/agent-session/acpmux/direct";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import type { PickerCatalog } from "../src/agent-session/acpmux/modelCatalogData";
import type { Subagent } from "../src/agent-session/acpmux/subagents/subagentFold";
import type { ReleaseView } from "../src/pages/changelog/model";
import type { PartsContext } from "../src/pages/changelog/ReleaseParts";
import type { DaemonSocket } from "../src/pages/shared/daemonSocket";
import type { Strings } from "../src/pages/shared/i18n";
import type { PageClient } from "../src/pages/shared/pageClient";
import type { ImmersivePayload } from "../src/pages/onboarding/immersive/ImmersiveOnboarding";
import type { CapChat, CapProject } from "../src/sidebar/projectCapsModel";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const saveGlobals = (keys: readonly string[]) => {
  const scope = globalThis as Record<string, unknown>;
  return keys.map((key) => [key, Object.prototype.hasOwnProperty.call(scope, key), scope[key]] as const);
};

const setupDom = (html = "<!doctype html><html><body></body></html>") => {
  const dom = new JSDOM(html, { url: "http://localhost/" });
  const saved = saveGlobals([
    "window",
    "document",
    "Node",
    "Element",
    "HTMLElement",
    "HTMLInputElement",
    "MutationObserver",
    "Event",
    "KeyboardEvent",
    "MouseEvent",
    "getComputedStyle",
    "matchMedia",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "IS_REACT_ACT_ENVIRONMENT",
  ]);
  const g = globalThis as Record<string, unknown>;
  g.window = dom.window;
  g.document = dom.window.document;
  g.Node = dom.window.Node;
  g.Element = dom.window.Element;
  g.HTMLElement = dom.window.HTMLElement;
  g.HTMLInputElement = dom.window.HTMLInputElement;
  g.MutationObserver = dom.window.MutationObserver;
  g.Event = dom.window.Event;
  g.KeyboardEvent = dom.window.KeyboardEvent;
  g.MouseEvent = dom.window.MouseEvent;
  g.getComputedStyle = dom.window.getComputedStyle.bind(dom.window);
  g.IS_REACT_ACT_ENVIRONMENT = true;
  return { dom, saved };
};

const setDocHidden = (doc: Document, hidden: boolean) => {
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    value: hidden ? "hidden" : "visible",
  });
  Object.defineProperty(doc, "hidden", {
    configurable: true,
    value: hidden,
  });
  doc.dispatchEvent(new doc.defaultView!.Event("visibilitychange"));
};

const moduleGlobalsSaved = saveGlobals([]);

const [
  replayMod,
  immersiveSharedMod,
  immersiveSplashMod,
  offlineSendsMod,
  spanNewsMod,
  projectCapsMod,
  dropMod,
  surgeHoldMod,
  harnessRowsMod,
  subagentsSectionMod,
  daemonPeopleMod,
] = await importWithDom(async () =>
  Promise.all([
    import("../src/agent-session/acpmux/replay/ReplayScreen"),
    import("../src/pages/onboarding/immersive/immersiveStageShared"),
    import("../src/pages/onboarding/immersive/ImmersiveSplashEntry"),
    import("../src/agent-session/acpmux/offlineSends"),
    import("../src/pages/changelog/SpanNews"),
    import("../src/sidebar/projectCapsModel"),
    import("../src/viewer-empty/drop"),
    import("../src/agent-session/acpmux/conversation/surgeHold"),
    import("../src/agent-session/acpmux/harnesses/harnessRows"),
    import("../src/agent-session/acpmux/session-info/SubagentsSection"),
    import("../src/pages/home-channels/daemonPeople"),
  ]),
);

afterAll(async () => {
  await teardownDom(moduleGlobalsSaved);
});

describe("Wave 4B runtime perf — parked-tab rAF/timer hibernation & hot-path allocation cuts", () => {
  test("ReplayScreen hibernates replay rAF loop while hidden and resumes cleanly on visible", async () => {
    const { dom, saved } = setupDom();
    try {
      const doc = dom.window.document;
      const g = globalThis as Record<string, unknown>;
      let nextId = 1;
      const frames = new Map<number, FrameRequestCallback>();
      let cancelled = 0;
      const raf = (cb: FrameRequestCallback) => {
        const id = nextId++;
        frames.set(id, cb);
        return id;
      };
      const caf = (id: number) => {
        if (frames.delete(id)) cancelled += 1;
      };
      g.requestAnimationFrame = raf;
      g.cancelAnimationFrame = caf;
      Object.defineProperty(dom.window, "requestAnimationFrame", { configurable: true, value: raf });
      Object.defineProperty(dom.window, "cancelAnimationFrame", { configurable: true, value: caf });

      const events: EventRecord[] = [
        { seq: 1, at: 1_000, dir: "mux", kind: "user_message", msg: { text: "hello" } },
        { seq: 2, at: 6_000, dir: "mux", kind: "turn_result", msg: {} },
      ];
      const container = doc.createElement("div");
      doc.body.append(container);
      const root = createRoot(container);

      await act(async () => {
        root.render(
          createElement(replayMod.ReplayScreen, {
            sessionId: "replay-1",
            load: async () => events,
            onClose: () => {},
            transcript: () => createElement("div"),
          }),
        );
        await Promise.resolve();
        await Promise.resolve();
      });
      expect(frames.size).toBe(1);

      await act(async () => {
        setDocHidden(doc, true);
      });
      expect(frames.size).toBe(0);
      expect(cancelled).toBe(1);

      await act(async () => {
        setDocHidden(doc, false);
      });
      expect(frames.size).toBe(1);

      await act(async () => {
        root.unmount();
      });
      expect(frames.size).toBe(0);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("useIdleCtaShake and ImmersiveSplashEntry hibernate timers/rAF when hidden and clean up on unmount", async () => {
    const { dom, saved } = setupDom();
    try {
      const doc = dom.window.document;
      const win = dom.window as unknown as Window & typeof globalThis;
      const g = globalThis as Record<string, unknown>;
      let nextId = 1;
      const frames = new Map<number, FrameRequestCallback>();
      let cancelledRaf = 0;
      const raf = (cb: FrameRequestCallback) => {
        const id = nextId++;
        frames.set(id, cb);
        return id;
      };
      const caf = (id: number) => {
        if (frames.delete(id)) cancelledRaf += 1;
      };
      g.requestAnimationFrame = raf;
      g.cancelAnimationFrame = caf;
      win.requestAnimationFrame = raf;
      win.cancelAnimationFrame = caf;

      let nextTimer = 1;
      const timers = new Map<number, () => void>();
      const origSetTimeout = win.setTimeout.bind(win);
      const origClearTimeout = win.clearTimeout.bind(win);
      win.setTimeout = ((fn: () => void) => {
        const id = nextTimer++;
        timers.set(id, fn);
        return id;
      }) as unknown as typeof win.setTimeout;
      win.clearTimeout = ((id: number) => {
        timers.delete(id);
      }) as unknown as typeof win.clearTimeout;

      try {
        // resolveActiveStages keeps same reference when no Plans stage needs filtering.
        const cleanStages = [
          { stageIndex: 0, label: "Splash" },
          { stageIndex: 1, label: "Live Tour" },
        ];
        const same = immersiveSharedMod.resolveActiveStages({
          activeStages: cleanStages,
        } as unknown as ImmersivePayload);
        expect(same).toBe(cleanStages);
        const filtered = immersiveSharedMod.resolveActiveStages({
          activeStages: [...cleanStages, { stageIndex: 8, label: "Plans" }],
        } as unknown as ImmersivePayload);
        expect(filtered).toEqual(cleanStages);

        function Probe() {
          const shaking = immersiveSharedMod.useIdleCtaShake(true, "k1");
          return createElement("div", { "data-shaking": String(shaking) });
        }
        const container = doc.createElement("div");
        doc.body.append(container);
        const root = createRoot(container);
        await act(async () => {
          root.render(createElement(Probe));
        });
        expect(timers.size).toBe(1);

        // Hide page: clears wait timer and does not re-arm on activity while hidden.
        await act(async () => {
          setDocHidden(doc, true);
          win.dispatchEvent(new win.KeyboardEvent("keydown", { key: "a" }));
        });
        expect(timers.size).toBe(0);

        // Show page: re-arms wait timer cleanly.
        await act(async () => {
          setDocHidden(doc, false);
        });
        expect(timers.size).toBe(1);

        await act(async () => {
          root.unmount();
        });
        expect(timers.size).toBe(0);

        // ImmersiveSplashEntry cancels queued CTA hop rAF when hidden.
        const splashContainer = doc.createElement("div");
        doc.body.append(splashContainer);
        const splashRoot = createRoot(splashContainer);
        const client = {
          subscribe: async () => () => {},
          call: async () => ({}),
        } as unknown as PageClient;
        const strings = { t: (k: string) => k, format: (k: string) => k, language: "en" } as unknown as Strings;
        const initial = {
          immersive: true,
          surface: "overlay",
          stageIndex: 1,
          splashReplayNonce: 0,
          isExpandingFromSplash: false,
          handoffWait: null,
          safeInsets: { top: 0, bottom: 0, left: 0, right: 0 },
          completedShortcuts: ["cmd-k"],
        } as unknown as ImmersivePayload;
        await act(async () => {
          splashRoot.render(createElement(immersiveSplashMod.ImmersiveSplashEntry, { client, initial, strings }));
        });
        const immRoot = splashContainer.querySelector<HTMLElement>(".imm-root")!;
        await act(async () => {
          immRoot.dispatchEvent(new win.MouseEvent("pointerdown", { bubbles: true, button: 0 }));
        });
        expect(frames.size).toBe(1);
        await act(async () => {
          setDocHidden(doc, true);
        });
        expect(frames.size).toBe(0);
        expect(cancelledRaf).toBe(1);
        await act(async () => {
          splashRoot.unmount();
        });
      } finally {
        win.setTimeout = origSetTimeout;
        win.clearTimeout = origClearTimeout;
      }
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("drop.ts preserves exact dragMayOpen, CRLF uri-list, WHATWG file URL parity, and baseOf", () => {
    expect(dropMod.dragMayOpen(null)).toBe(false);
    expect(dropMod.dragMayOpen({ types: ["text/html"] })).toBe(false);
    expect(dropMod.dragMayOpen({ types: ["text/html", "Files"] })).toBe(true);
    expect(dropMod.dragMayOpen({ types: ["text/uri-list"] })).toBe(true);

    const makeTransfer = (map: Record<string, string>) => ({
      getData: (t: string) => map[t] ?? "",
    });
    expect(
      dropMod.droppedItem(makeTransfer({ "text/uri-list": "# comment\r\nfile:///tmp/demo/file.txt\r\n" })),
    ).toEqual({ path: "/tmp/demo/file.txt", name: "file.txt" });
    expect(dropMod.droppedItem(makeTransfer({ "text/uri-list": "file://LOCALHOST/tmp/dir///" }))).toEqual({
      path: "/tmp/dir",
      name: "dir",
    });
    expect(dropMod.droppedItem(makeTransfer({ "text/uri-list": "file:///tmp/a%20b/c.md" }))).toEqual({
      path: "/tmp/a b/c.md",
      name: "c.md",
    });
    expect(dropMod.droppedItem(makeTransfer({ "text/uri-list": "file:///tmp/a/../b.txt" }))).toEqual({
      path: "/tmp/b.txt",
      name: "b.txt",
    });
    expect(dropMod.droppedItem(makeTransfer({ "text/uri-list": "file://remote-host/tmp/a.txt" }))).toBeNull();
    expect(dropMod.droppedItem(makeTransfer({ "text/uri-list": "file://///" }))).toBeNull();
    expect(dropMod.droppedItem(makeTransfer({ "text/plain": "/" }))).toEqual({ path: "/", name: "/" });
  });

  test("projectCapsModel and SpanNews preserve exact caps/fold-of-1/needsYou and clip/lead/card semantics", async () => {
    const mk = (id: string, state: CapChat["state"] = "idle", extra: Partial<CapChat> = {}): CapChat => ({
      id,
      title: id,
      harness: "claude",
      age: "1m",
      state,
      ...extra,
    });
    const chats: CapChat[] = [
      mk("q0"),
      mk("u1", "unread"),
      mk("w1", "waiting"),
      mk("p1", "idle", { pinned: true }),
      mk("r1", "running"),
      ...Array.from({ length: 25 }, (_, i) => mk(`q${i + 1}`)),
    ];
    // 26 quiet chats: 5 on page 0 + [20, 1] folded to [21] on page 1.
    const layout = projectCapsMod.layoutProject(chats);
    expect(layout.pages).toBe(1);
    expect(layout.pageCounts).toEqual([21]);
    expect(layout.rows.slice(0, 4).map((r) => r.chat.id)).toEqual(["p1", "w1", "u1", "q0"]);
    expect(layout.rows.filter((r) => r.page === 1).length).toBe(21);
    expect(projectCapsMod.moreLabel(layout, 0)).toEqual({ kind: "more", count: 20 });
    expect(projectCapsMod.moreLabel(layout, 1)).toEqual({ kind: "less" });

    const projects: CapProject[] = [
      { id: "p1", name: "P1", chats: [mk("a", "unread"), mk("b", "waiting"), mk("c", "waiting")] },
      { id: "p2", name: "P2", chats: [mk("d", "waiting"), mk("e", "waiting"), mk("f", "unread")] },
    ];
    const ny = projectCapsMod.needsYou(projects);
    expect(ny.shown.map((c) => c.id)).toEqual(["b", "c", "d"]);
    expect(ny.rest.map((c) => c.id)).toEqual(["e", "a", "f"]);
    expect(ny.more).toBe(3);

    const hero = {
      id: "h1",
      category: "new" as const,
      title: "Hero",
      summary: "First para\n\nSecond para",
      media: { light: "data:image/webp;base64,AA", alt: "Hero clip" },
    };
    const fixClip = {
      id: "f1",
      category: "fixed" as const,
      title: "Fix",
      summary: "Fixed it",
      media: { light: "/clips/fix.WEBP", alt: "Fix clip" },
    };
    const view = {
      hero,
      groups: [
        { category: "new" as const, items: [hero, { id: "n2", category: "new" as const, title: "N2", summary: "S2" }] },
        { category: "fixed" as const, items: [fixClip] },
      ],
    } as unknown as ReleaseView;
    expect(spanNewsMod.clipItems(view).map((i) => i.id)).toEqual(["h1", "f1"]);
    expect(spanNewsMod.leadItems(view).map((i) => i.id)).toEqual(["h1", "n2"]);

    const { dom, saved } = setupDom();
    try {
      const container = dom.window.document.createElement("div");
      dom.window.document.body.append(container);
      const root = createRoot(container);
      const ctx = {
        news: "grid",
        strings: { t: (k: string) => k, format: (k: string) => k, language: "en" },
        openUrl: () => {},
      } as unknown as PartsContext;
      act(() => {
        root.render(createElement(spanNewsMod.SpanNews, { view, ctx }));
      });
      expect(container.querySelectorAll(".cln-clip").length).toBe(2);
      expect(container.querySelectorAll(".cln-card").length).toBe(1);
      act(() => {
        root.unmount();
      });
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("offlineSends, surgeHold, harnessRows, and daemonPeople preserve exact queue/search/row/DM behavior", async () => {
    const queue = new offlineSendsMod.OfflineSends();
    expect(queue.in("c1")).toEqual([]);
    expect(queue.pending("c1")).toBe(false);
    queue.adopt("c1", [
      { promptId: "p2", input: "second", attachments: [], at: 20, queued: true },
      { promptId: "p1", input: "first", attachments: [], at: 10, queued: true },
      { promptId: "p1", input: "dup", attachments: [], at: 5, queued: true },
      { promptId: "p3", input: "not-queued", attachments: [], at: 1 },
    ]);
    expect(queue.pending("c1")).toBe(true);
    expect(queue.in("c1").map((s) => s.id)).toEqual(["p1", "p2"]);
    // Trigger retry backoff then cancel timer cleanly via linkChanged().
    await queue.flush(
      "c1",
      () => true,
      async () => {
        throw new Error("lost");
      },
      () => "wait",
    );
    queue.linkChanged();
    queue.remove("p1");
    expect(queue.in("c1").map((s) => s.id)).toEqual(["p2"]);
    const rawSnap = { rows: [{ id: "local-p2", promptId: "p2" }] } as unknown as AcpmuxSnapshot;
    expect(offlineSendsMod.withOfflineSends(rawSnap, queue.in("c1"))).toBe(rawSnap);

    const threads = surgeHoldMod.heldThreads({
      threads: [
        { threadId: "t1", label: "Deploy", from: ["Alice"], newestPreview: "Ready", surgeHeld: true, newestAt: 10 },
        { threadId: "t2", label: "Ignore", from: ["Bob"], newestPreview: "Skip", newestAt: 50 },
        {
          threadId: "t3",
          label: "İstanbul",
          from: ["Carol"],
          newestPreview: "Needs approval",
          held: true,
          needYou: true,
          newestAt: 5,
        },
      ],
    });
    expect(threads.map((t) => t.threadId)).toEqual(["t3", "t1"]);
    expect(surgeHoldMod.searchThreads(threads, "istanbul approval").map((t) => t.threadId)).toEqual(["t3"]);
    expect(surgeHoldMod.searchThreads(threads, "alice ready").map((t) => t.threadId)).toEqual(["t1"]);

    const catalog = {
      harnesses: [
        { id: "codex", name: "Codex", installed: false, pickable: false },
        { id: "chief", name: "Chief", family: "chief", installed: true, pickable: true },
        { id: "claude", name: "Claude Code", installed: true, pickable: true },
      ],
    } as unknown as PickerCatalog;
    const rows = harnessRowsMod.harnessRows(catalog, [], {
      claude: { id: "claude", verdict: "installed-signed-out", login: "claude login" },
    });
    expect(rows.map((r) => [r.harness, r.status, r.needs?.harness])).toEqual([
      ["chief", "signIn", "claude"],
      ["claude", "signIn", undefined],
      ["codex", "notInstalled", undefined],
    ]);

    const c = daemonPeopleMod.chief({
      id: "ch1",
      display_name: "Ops",
      tools: ["shell", 123],
      engine: { harness: "claude", model: "" },
    });
    expect(c.tools).toEqual(["shell"]);
    expect(c.engine).toEqual({ harness: "claude" });

    const fakeSocket = {
      request: async (method: string) => {
        if (method === "conversation-list") {
          return {
            conversations: [
              { id: "conv-new", created_at: "2026-12-28T10:00:00Z", participants: [{ id: "me" }, { id: "u1" }] },
              { id: "conv-old", created_at: "2026-12-27T10:00:00Z", participants: [{ id: "u1" }, { id: "me" }] },
              {
                id: "conv-group",
                created_at: "2026-12-26T10:00:00Z",
                participants: [{ id: "me" }, { id: "u1" }, { id: "u2" }],
              },
            ],
          };
        }
        return {};
      },
      operation: async () => ({ chiefs: [] }),
    } as unknown as DaemonSocket;
    const people = new daemonPeopleMod.DaemonPeople(
      fakeSocket,
      () => "me",
      async () => false,
    );
    const dmId = await people.start(["u1", "me", "u1"], "", "k1");
    expect(dmId).toBe("conv-old");
    const dir = await people.directory((raw) => ({
      id: String(raw.id),
      name: String(raw.id),
      chief: raw.agent_class === "mux",
      kind: "human",
    }));
    expect(dir.map((p) => p.id)).toEqual(["u1", "u2"]);
  });

  test("SubagentsSection partitions live and ended agents in one pass with accurate ended counts", async () => {
    const { dom, saved } = setupDom();
    try {
      const doc = dom.window.document;
      const container = doc.createElement("div");
      doc.body.append(container);
      const root = createRoot(container);
      const agents: Subagent[] = [
        { id: "a1", name: "Runner", state: "running", startedAt: 100 } as unknown as Subagent,
        { id: "a2", name: "DoneOne", state: "completed", startedAt: 50, endedAt: 90 } as unknown as Subagent,
        { id: "a3", name: "FailedOne", state: "failed", startedAt: 60, endedAt: 95 } as unknown as Subagent,
        { id: "a4", name: "StoppedOne", state: "cancelled", startedAt: 70, endedAt: 96 } as unknown as Subagent,
      ];
      await act(async () => {
        root.render(
          createElement(subagentsSectionMod.SubagentsSection, {
            agents,
            waiting: new Set<string>(),
          }),
        );
      });
      expect(container.querySelectorAll(".acpmux-session-info-subagents__running li").length).toBe(1);
      const endedBtn = container.querySelector(".acpmux-session-info-subagents__ended");
      expect(endedBtn?.textContent).toBe("1 done · 1 failed · 1 stopped");
      await act(async () => {
        root.unmount();
      });
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });
});
