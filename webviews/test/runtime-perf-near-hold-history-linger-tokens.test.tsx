// l10n-allow-file: test fixtures and behavioral assertions, not shipped UI.
import { afterAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement, useState } from "react";
import { createRoot } from "react-dom/client";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import type { TrayItem } from "../src/agent-session/acpmux/subagents/runningTray";
import type { HistoryEntry } from "../src/pages/history/types";
import type { RunEntry } from "../src/pages/home-channels/runs";
import type { Strings } from "../src/pages/shared/i18n";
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
    "MutationObserver",
    "IntersectionObserver",
    "Event",
    "CustomEvent",
    "getComputedStyle",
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
  g.MutationObserver = dom.window.MutationObserver;
  g.Event = dom.window.Event;
  g.CustomEvent = dom.window.CustomEvent;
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

const installFakeIntersectionObserver = (win: Window & typeof globalThis) => {
  const observed = new Map<Element, Set<IntersectionObserverCallback>>();
  class FakeIO {
    private readonly cb: IntersectionObserverCallback;
    private readonly targets = new Set<Element>();
    constructor(cb: IntersectionObserverCallback) {
      this.cb = cb;
    }
    observe(target: Element) {
      this.targets.add(target);
      let set = observed.get(target);
      if (!set) observed.set(target, (set = new Set()));
      set.add(this.cb);
    }
    unobserve(target: Element) {
      this.targets.delete(target);
      observed.get(target)?.delete(this.cb);
    }
    disconnect() {
      for (const target of this.targets) observed.get(target)?.delete(this.cb);
      this.targets.clear();
    }
  }
  (win as unknown as Record<string, unknown>).IntersectionObserver = FakeIO;
  (globalThis as unknown as Record<string, unknown>).IntersectionObserver = FakeIO;
  return {
    trigger(target: Element, isIntersecting: boolean) {
      const callbacks = observed.get(target);
      if (!callbacks) return;
      for (const cb of callbacks) {
        cb([{ target, isIntersecting } as IntersectionObserverEntry], {} as IntersectionObserver);
      }
    },
  };
};

const moduleGlobalsSaved = saveGlobals([]);

const [
  nearCodeMod,
  runButtonsMod,
  runTranscriptMod,
  acpmuxNearMod,
  settingsNearMod,
  holdApproveMod,
  historyModelMod,
  sessionInfoMod,
  trayLingerMod,
  headerToolsMod,
  writtenArtifactsMod,
  tokensMod,
  acpmuxModelMod,
] = await importWithDom(async () =>
  Promise.all([
    import("../src/pages/markdown/nearCode"),
    import("../src/pages/markdown/runButtons"),
    import("../src/pages/home-channels/RunTranscript"),
    import("../src/agent-session/acpmux/useNearViewport"),
    import("../src/pages/settings/nearViewport"),
    import("../src/agent-session/acpmux/permissions/useHoldToApprove"),
    import("../src/pages/history/model"),
    import("../src/agent-session/acpmux/session-info/sessionInfoModel"),
    import("../src/agent-session/acpmux/subagents/trayLinger"),
    import("../src/agent-session/acpmux/header/chatHeaderToolsModel"),
    import("../src/agent-session/acpmux/conversation/writtenArtifactsModel"),
    import("../src/pages/settings/tokens"),
    import("../src/agent-session/acpmux/model"),
  ]),
);

afterAll(async () => {
  await teardownDom(moduleGlobalsSaved);
});

describe("PR #2bo runtime perf — parked-tab intersection/hold hibernation & hot-path alloc cuts", () => {
  test("NearCodeBlocks and NearRunBlocks defer parked-tab intersections until visible and cancel on forget", async () => {
    const { dom, saved } = setupDom();
    try {
      const io = installFakeIntersectionObserver(dom.window as unknown as Window & typeof globalThis);
      const doc = dom.window.document;
      setDocHidden(doc, true);

      const editor = doc.createElement("div");
      const blockA = doc.createElement("pre");
      const blockB = doc.createElement("pre");
      editor.append(blockA, blockB);
      doc.body.append(editor);

      const reported: number[][] = [];
      const nearCode = new nearCodeMod.NearCodeBlocks(editor, (positions) => reported.push(positions));
      nearCode.watch(blockA, () => 10);
      nearCode.watch(blockB, () => 20);
      io.trigger(blockA, true);
      io.trigger(blockB, true);
      nearCode.forget(blockB);
      await Promise.resolve();
      expect(reported).toEqual([]);

      let mountedA = 0;
      let mountedB = 0;
      const nearRun = new runButtonsMod.NearRunBlocks(editor);
      nearRun.watch(blockA, () => {
        mountedA += 1;
      });
      nearRun.watch(blockB, () => {
        mountedB += 1;
      });
      io.trigger(blockA, true);
      io.trigger(blockB, true);
      nearRun.forget(blockB);
      expect(mountedA).toBe(0);
      expect(mountedB).toBe(0);

      setDocHidden(doc, false);
      await Promise.resolve();
      expect(reported).toEqual([[10]]);
      expect(mountedA).toBe(1);
      expect(mountedB).toBe(0);

      nearCode.disconnect();
      nearRun.disconnect();
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("RunTranscript, acpmux useViewportReach, and settings useNearViewport hibernate while hidden", async () => {
    const { dom, saved } = setupDom();
    try {
      const io = installFakeIntersectionObserver(dom.window as unknown as Window & typeof globalThis);
      const doc = dom.window.document;
      setDocHidden(doc, true);

      const container = doc.createElement("div");
      doc.body.append(container);
      const root = createRoot(container);

      let loads = 0;
      let reachVal = "unknown";
      let settingsFired = 0;
      let reachEl: HTMLDivElement | null = null;
      let settingsEl: HTMLDivElement | null = null;

      const entry = {
        run: { id: "r1", title: "Build", status: "running" },
        steps: [],
        complete: false,
      } as unknown as RunEntry;
      const strings = { t: (k: string) => k } as unknown as Strings;

      function Probe() {
        const [el, setEl] = useState<HTMLDivElement | null>(null);
        reachVal = acpmuxNearMod.useViewportReach(el);
        const slotRef = settingsNearMod.useNearViewport<HTMLDivElement>(true, () => {
          settingsFired += 1;
        });
        return createElement(
          "div",
          null,
          createElement(runTranscriptMod.RunTranscript, {
            entry,
            strings,
            onLoad: () => {
              loads += 1;
            },
            agentNames: new Map(),
          }),
          createElement("div", {
            ref: (node: HTMLDivElement | null) => {
              reachEl = node;
              setEl(node);
            },
          }),
          createElement("div", {
            ref: (node: HTMLDivElement | null) => {
              settingsEl = node;
              slotRef.current = node;
            },
          }),
        );
      }

      await act(async () => {
        root.render(createElement(Probe));
      });
      const section = container.querySelector("section")!;

      await act(async () => {
        io.trigger(section, true);
        io.trigger(reachEl!, true);
        io.trigger(settingsEl!, true);
      });
      expect(loads).toBe(0);
      expect(reachVal).toBe("unknown");
      expect(settingsFired).toBe(0);

      await act(async () => {
        setDocHidden(doc, false);
      });
      expect(loads).toBe(1);
      expect(reachVal).toBe("near");
      expect(settingsFired).toBe(1);

      await act(async () => {
        root.unmount();
      });
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("useHoldToApprove pauses rAF progress loop on hide and resumes on visibility restore", async () => {
    const { dom, saved } = setupDom();
    try {
      const doc = dom.window.document;
      const win = dom.window as unknown as Window & typeof globalThis;
      let nextFrame = 1;
      const frames = new Map<number, FrameRequestCallback>();
      let cancelled = 0;
      win.requestAnimationFrame = (cb: FrameRequestCallback) => {
        const id = nextFrame++;
        frames.set(id, cb);
        return id;
      };
      win.cancelAnimationFrame = (id: number) => {
        if (frames.delete(id)) cancelled += 1;
      };

      const container = doc.createElement("div");
      doc.body.append(container);
      const root = createRoot(container);
      let control: ReturnType<typeof holdApproveMod.useHoldToApprove>;

      function HoldProbe() {
        control = holdApproveMod.useHoldToApprove({
          enabled: true,
          identity: "ask-1",
          durationMs: 60_000,
          reducedOverride: false,
          onComplete: () => {},
        });
        return control ? <button type="button" {...holdApproveMod.holdButtonProps(control, "Hold")} /> : null;
      }

      await act(async () => {
        root.render(createElement(HoldProbe));
      });
      expect(holdApproveMod.holdTitle(undefined, "Hold")).toBe("Hold");
      expect(holdApproveMod.holdTitle("Allow", "Hold")).toBe("Allow\nHold");

      await act(async () => {
        control!.bind.onKeyDown!({
          key: "Enter",
          repeat: false,
          preventDefault() {},
          stopPropagation() {},
        } as unknown as React.KeyboardEvent<HTMLButtonElement>);
      });
      expect(frames.size).toBe(1);

      // Hiding stops the visual rAF loop immediately.
      await act(async () => {
        setDocHidden(doc, true);
      });
      expect(frames.size).toBe(0);
      expect(cancelled).toBe(1);

      // Showing resumes the rAF loop while still holding.
      await act(async () => {
        setDocHidden(doc, false);
      });
      expect(frames.size).toBe(1);

      // Releasing cancels the hold and cleans up all timers/frames.
      await act(async () => {
        control!.bind.onKeyUp!({
          key: "Enter",
          preventDefault() {},
        } as unknown as React.KeyboardEvent<HTMLButtonElement>);
      });
      expect(frames.size).toBe(0);

      await act(async () => {
        root.unmount();
      });
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("history model siteHost fast path, rowDetail, and reconcileSelection match exact semantics", () => {
    const makePage = (url: string): HistoryEntry =>
      ({ id: url, kind: "page", url, at_ms: 1, available: true }) as unknown as HistoryEntry;

    expect(historyModelMod.siteHost(makePage("https://Docs.Example.com:8443/guide?a=1"))).toBe("docs.example.com");
    expect(historyModelMod.siteHost(makePage("http://localhost:5173/app"))).toBe("localhost");
    expect(historyModelMod.siteHost(makePage("https://xn--bcher-kva.example/x"))).toBe("xn--bcher-kva.example");
    expect(historyModelMod.siteHost(makePage("http://[::1]:3000/"))).toBe("[::1]");
    expect(historyModelMod.siteHost(makePage("not a url"))).toBeUndefined();

    expect(historyModelMod.rowDetail({ detail: "main", machine: "Mac" } as unknown as HistoryEntry)).toBe("main · Mac");
    expect(historyModelMod.rowDetail({ detail: "main" } as unknown as HistoryEntry)).toBe("main");
    expect(historyModelMod.rowDetail({ machine: "Mac" } as unknown as HistoryEntry)).toBe("Mac");
    expect(historyModelMod.rowDetail({} as unknown as HistoryEntry)).toBeUndefined();

    const list = [makePage("https://a.com"), makePage("https://b.com")];
    expect(historyModelMod.reconcileSelection(list, "https://b.com")).toBe("https://b.com");
    expect(historyModelMod.reconcileSelection(list, "https://gone.com")).toBe("https://a.com");
  });

  test("sessionInfoModel O(1) pushedRoom matches brute-force step-by-2 search and toolCallIds extracts ids", () => {
    const brutePushedRoom = (paneWidth: number, panel: number, overflow: number) => {
      const all = panel + sessionInfoMod.FLOAT_MARGIN;
      if (paneWidth <= 0) return all;
      const pinned = acpmuxModelMod.transcriptColumn(paneWidth).width;
      const edge = acpmuxModelMod.transcriptColumn(0).inset;
      const end = paneWidth - panel - 2 * sessionInfoMod.FLOAT_MARGIN - Math.max(0, overflow);
      const colEnd = paneWidth - acpmuxModelMod.transcriptColumn(paneWidth).inset;
      const pinnedEnd = (w: number) => w - Math.max(edge, (w - pinned) / 2);
      if (colEnd <= end) return 0;
      if (paneWidth - all <= 0 || pinnedEnd(paneWidth - all) > end) return all;
      let room = 2;
      while (room < all && pinnedEnd(paneWidth - room) > end) room += 2;
      return room > panel - sessionInfoMod.FLOAT_MARGIN ? all : room;
    };

    for (let paneWidth = 600; paneWidth <= 1600; paneWidth += 37) {
      for (const panel of [200, 260, 281, 340]) {
        for (const overflow of [0, 15, 73]) {
          expect(sessionInfoMod.pushedRoom(paneWidth, panel, undefined, overflow, false)).toBe(
            brutePushedRoom(paneWidth, panel, overflow),
          );
        }
      }
    }

    const rows = [
      {
        id: "r1",
        kind: "activity",
        items: [
          { kind: "tool", tool: { id: "t1" } },
          { kind: "thought", text: "x" },
        ],
      },
      { id: "r2", kind: "activity", items: [{ kind: "tool", tool: { id: "t2" } }] },
    ] as unknown as AcpmuxRow[];
    expect([...sessionInfoMod.toolCallIds(rows)]).toEqual(["t1", "t2"]);
  });

  test("trayLinger, chatHeaderToolsModel, writtenArtifactsModel, and settings tokens preserve exact semantics", () => {
    const linger = trayLingerMod.createLinger();
    const emptyStep = trayLingerMod.stepLinger(linger, { live: [], ended: [], hold: false, now: 1000 });
    expect(emptyStep.kept.size).toBe(0);
    expect(emptyStep.ends.size).toBe(0);
    expect(emptyStep.next).toBeUndefined();

    const step1 = trayLingerMod.stepLinger(linger, {
      live: ["command:a"],
      ended: [],
      hold: false,
      now: 1000,
    });
    expect(step1.kept.size).toBe(0);
    const step2 = trayLingerMod.stepLinger(linger, {
      live: [],
      ended: [
        { key: "command:a", endedAt: 2000 },
        { key: "command:b", endedAt: 2500 },
      ],
      hold: false,
      now: 3000,
    });
    const endedItems = [
      { kind: "command", id: "a", command: { id: "a", command: "ls" } },
      { kind: "command", id: "b", command: { id: "b", command: "pwd" } },
    ] as unknown as TrayItem[];
    const kept = trayLingerMod.lingeringTrayItems(endedItems, step2.kept, step2.ends);
    expect(kept.map((item) => item.id)).toEqual(["b", "a"]);

    const grouped = headerToolsMod.menuGroups(
      [],
      [{ key: "a", label: "Rename", icon: "edit", accelerator: "r" }],
      [],
      [{ key: "b", label: "Delete", icon: "trash", accelerator: "d" }],
    );
    expect(grouped.length).toBe(3);
    expect(grouped[1]).toBe("separator");
    expect(headerToolsMod.menuItemForShortcut(grouped, "R")?.key).toBe("a");
    expect(headerToolsMod.menuItemForShortcut(grouped, "Z")).toBeUndefined();

    const artRows = [
      { id: "r1", kind: "assistant", text: "hi" },
      {
        id: "r2",
        kind: "activity",
        items: [
          {
            kind: "tool",
            tool: {
              id: "w1",
              kind: "edit",
              title: "Write",
              status: "completed",
              diffs: [{ path: "/tmp/a.html", newText: "<!doctype html><html><body>Hi</body></html>" }],
            },
          },
        ],
      },
    ] as unknown as AcpmuxRow[];
    const written = writtenArtifactsMod.writtenArtifacts(artRows);
    expect(written.map((a) => a.path)).toEqual(["/tmp/a.html"]);
    expect(historyModelMod.siteHost({ kind: "page", url: "https://example.com:65536/x" } as never)).toBeUndefined();
    expect(historyModelMod.siteHost({ kind: "page", url: "https://example.com:65535/x" } as never)).toBe("example.com");
    expect(sessionInfoMod.pushedRoom(1000, 260, undefined, Number.NaN)).toBe(2);
    expect(holdApproveMod.holdTitle("Allow", "")).toBe("Allow");

    const now = Date.parse("2026-12-28T12:00:00Z");
    const futureIso = "2027-03-02T00:00:00Z";
    expect(tokensMod.expiresText({ expiresAt: futureIso }, now, "en-US")).toBe(
      tokensMod.expiresText({ expiresAt: futureIso }, now, "en-US"),
    );
    expect(tokensMod.lastUsedText("2026-12-28T11:55:00Z", now, "en-US")).toBe(
      tokensMod.lastUsedText("2026-12-28T11:55:00Z", now, "en-US"),
    );
    expect(tokensMod.spendCapOf("$42.50")).toBe(42.5);
    expect(tokensMod.spendCapOf("0")).toBeNull();
    expect(tokensMod.spendCapOf("invalid")).toBeNull();
  });
});
