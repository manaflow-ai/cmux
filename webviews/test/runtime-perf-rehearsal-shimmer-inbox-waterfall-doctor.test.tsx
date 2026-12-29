// l10n-allow-file: test fixtures and behavioral assertions, not shipped UI.
import { afterAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement } from "react";
import { createRoot } from "react-dom/client";
import type { HeaderPullRequest } from "../src/agent-session/acpmux/header/headerState";
import type { AcpmuxActivity, AcpmuxRow } from "../src/agent-session/acpmux/model";
import type { NeedsYouItem } from "../src/agent-session/acpmux/needsYou/model";
import type { AcpmuxSessionEntry } from "../src/agent-session/acpmux/sessionList";
import type { Subagent } from "../src/agent-session/acpmux/subagents/subagentFold";
import type { SummaryPullRequest } from "../src/agent-session/acpmux/summary/sessionSummary";
import type { HomeChiefWork } from "../src/pages/home-channels/chiefWorkTypes";
import type { DoctorReport } from "../src/pages/settings/ops";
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
    "HTMLInputElement",
    "MutationObserver",
    "IntersectionObserver",
    "Event",
    "KeyboardEvent",
    "InputEvent",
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
  g.HTMLInputElement = dom.window.HTMLInputElement;
  g.MutationObserver = dom.window.MutationObserver;
  g.Event = dom.window.Event;
  g.KeyboardEvent = dom.window.KeyboardEvent;
  g.InputEvent = dom.window.InputEvent;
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
  shimmerMod,
  unsettledMod,
  homeInboxMod,
  subagentsTabMod,
  chiefWorkMod,
  waterfallMod,
  changesSectionMod,
  homeListsMod,
  fontPickerMod,
  customizeDoctorMod,
  commandFolderMod,
] = await importWithDom(async () =>
  Promise.all([
    import("../src/agent-session/acpmux/conversation/shimmerCadence"),
    import("../src/agent-session/acpmux/conversation/unsettledHeights"),
    import("../src/agent-session/acpmux/HomeInbox"),
    import("../src/agent-session/acpmux/summary/SubagentsTab"),
    import("../src/pages/home-channels/ChiefWorkPanel"),
    import("../src/agent-session/acpmux/conversation/waterfallSpans"),
    import("../src/agent-session/acpmux/session-info/changesSectionModel"),
    import("../src/agent-session/acpmux/homeListsModel"),
    import("../src/pages/settings/fontPickerModel"),
    import("../src/pages/settings/customizeDoctor"),
    import("../src/agent-session/acpmux/conversation/commandFolder"),
  ]),
);

afterAll(async () => {
  await teardownDom(moduleGlobalsSaved);
});

describe("Wave 4C runtime perf — parked-tab hibernation & hot-path allocation cuts", () => {
  test("unsettledHeights.holdUntilSettled skips rAF when hidden and cancels rAF when hiding mid-release", async () => {
    const { dom, saved } = setupDom();
    try {
      const doc = dom.window.document;
      const g = globalThis as Record<string, unknown>;
      let nextId = 1;
      const frames = new Map<number, FrameRequestCallback>();
      let cancelled = 0;
      g.requestAnimationFrame = (cb: FrameRequestCallback) => {
        const id = nextId++;
        frames.set(id, cb);
        return id;
      };
      g.cancelAnimationFrame = (id: number) => {
        if (frames.delete(id)) cancelled += 1;
      };

      const container = doc.createElement("div");
      doc.body.append(container);
      const root = createRoot(container);
      function Hold({ pending }: { pending: boolean }) {
        unsettledMod.useUnsettledHeight(pending);
        return createElement("div");
      }

      // Case 1: Page is already hidden when unsettled drops to 0 -> finishes immediately with 0 rAFs.
      setDocHidden(doc, true);
      await act(async () => {
        root.render(createElement(Hold, { pending: true }));
      });
      const node1 = doc.createElement("div");
      doc.body.append(node1);
      let shown1 = 0;
      const stop1 = unsettledMod.holdUntilSettled(node1, () => {
        shown1 += 1;
      });
      expect(node1.style.opacity).toBe("0");
      await act(async () => {
        root.render(createElement(Hold, { pending: false }));
      });
      expect(shown1).toBe(1);
      expect(node1.style.opacity).toBe("");
      expect(frames.size).toBe(0);
      stop1?.();

      // Case 2: Page is visible at release -> schedules rAF, then hides -> cancels rAF & finishes cleanly.
      setDocHidden(doc, false);
      await act(async () => {
        root.render(createElement(Hold, { pending: true }));
      });
      const node2 = doc.createElement("div");
      doc.body.append(node2);
      let shown2 = 0;
      const stop2 = unsettledMod.holdUntilSettled(node2, () => {
        shown2 += 1;
      });
      await act(async () => {
        root.render(createElement(Hold, { pending: false }));
      });
      expect(frames.size).toBe(1);
      expect(shown2).toBe(0);
      setDocHidden(doc, true);
      expect(frames.size).toBe(0);
      expect(cancelled).toBe(1);
      expect(shown2).toBe(1);
      expect(node2.style.opacity).toBe("");
      stop2?.();

      await act(async () => {
        root.unmount();
      });
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("shimmerCadence short-circuits hidden-tab IntersectionObserver updates without reading period styles", async () => {
    const { dom, saved } = setupDom();
    try {
      const doc = dom.window.document;
      const win = dom.window as unknown as Window & typeof globalThis;
      const ioCallbacks = new Map<Element, (entries: IntersectionObserverEntry[]) => void>();
      win.IntersectionObserver = class FakeIO {
        private cb: (entries: IntersectionObserverEntry[]) => void;
        constructor(cb: (entries: IntersectionObserverEntry[]) => void) {
          this.cb = cb;
        }
        observe(el: Element) {
          ioCallbacks.set(el, this.cb);
        }
        unobserve(el: Element) {
          ioCallbacks.delete(el);
        }
        disconnect() {
          ioCallbacks.clear();
        }
      } as unknown as typeof IntersectionObserver;

      let periodReads = 0;
      const origGetProp = doc.documentElement.style.getPropertyValue.bind(doc.documentElement.style);
      doc.documentElement.dataset.thinkingShimmer = "continuous";
      doc.documentElement.style.getPropertyValue = (prop: string) => {
        if (prop === "--cv-shimmer-period") periodReads += 1;
        return origGetProp(prop);
      };

      setDocHidden(doc, true);
      const label = doc.createElement("span");
      doc.body.append(label);
      const stop = shimmerMod.startShimmerCadence(label);
      ioCallbacks.get(label)?.([{ target: label, isIntersecting: true } as unknown as IntersectionObserverEntry]);
      expect(periodReads).toBe(0);
      expect(label.classList.contains("is-shimmer-continuous")).toBe(false);

      setDocHidden(doc, false);
      expect(periodReads).toBe(1);
      expect(label.classList.contains("is-shimmer-continuous")).toBe(true);

      setDocHidden(doc, true);
      expect(label.classList.contains("is-shimmer-continuous")).toBe(false);
      stop();
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("HomeInbox grouped layout, SubagentsTab, and ChiefWorkPanel partition and render accurately", async () => {
    const { dom, saved } = setupDom();
    try {
      const doc = dom.window.document;
      const container = doc.createElement("div");
      doc.body.append(container);
      const root = createRoot(container);

      const items: NeedsYouItem[] = [
        {
          id: "ask-1",
          kind: "approval",
          sessionId: "s1",
          who: { name: "Chat A" },
          prompt: "Run tests",
          answers: [
            { id: "a", label: "Allow", tone: "allow" },
            { id: "d", label: "Deny", tone: "deny" },
          ],
        } as unknown as NeedsYouItem,
        {
          id: "ask-2",
          kind: "decision",
          sessionId: "s1",
          who: { name: "Chat A" },
          prompt: "Pick one",
          answers: [{ id: "c1", label: "Option 1", tone: "choice" }],
        } as unknown as NeedsYouItem,
      ];
      const sessions = [{ sessionId: "s1", cwd: "/tmp/proj-a" }] as unknown as AcpmuxSessionEntry[];
      await act(async () => {
        root.render(
          createElement(homeInboxMod.HomeInbox, {
            items,
            sessions,
            look: "grouped",
            actions: { answer: async () => "answered" as const, open: () => {} },
          }),
        );
      });
      expect(container.querySelectorAll(".acpmux-home-inbox-group").length).toBe(1);
      expect(container.querySelectorAll(".acpmux-home-inbox-row").length).toBe(2);

      const agents: Subagent[] = [
        { id: "a1", name: "Older", state: "running", startedAt: 10 } as unknown as Subagent,
        { id: "a2", name: "Newer", state: "completed", startedAt: 30, endedAt: 40 } as unknown as Subagent,
        { id: "a3", name: "NewestRun", state: "running", startedAt: 50 } as unknown as Subagent,
      ];
      await act(async () => {
        root.render(
          createElement(subagentsTabMod.SubagentsTab, {
            agents,
            waiting: new Set<string>(),
            onOpen: () => {},
          }),
        );
      });
      expect(container.querySelectorAll(".acpmux-summary-section").length).toBe(2);

      const strings = { language: "en-US", t: (k: string) => k, format: (k: string) => k } as unknown as Strings;
      const snapshot: HomeChiefWork = {
        truncated: false,
        agents: [
          { id: "ag1", name: "IdleOne", state: "idle", startedAt: 10 },
          {
            id: "ag2",
            name: "WaitOne",
            state: "waiting",
            startedAt: 20,
            plan: {
              done: 1,
              total: 3,
              current: "Step 2",
              source: "agent",
            } as unknown as HomeChiefWork["agents"][number]["plan"],
          },
        ],
        tasks: [
          { id: "t1", sessionId: "s1", title: "DoneOld", status: "done", endedAt: 100 },
          { id: "t2", sessionId: "s1", title: "RunNow", status: "running", startedAt: 50 },
          { id: "t3", sessionId: "s1", title: "DoneNew", status: "done", endedAt: 200 },
        ],
      };
      await act(async () => {
        root.render(
          createElement(chiefWorkMod.ChiefWorkPanel, {
            snapshot,
            loading: false,
            onRefresh: () => {},
            onClose: () => {},
            strings,
            plans: "section",
          }),
        );
      });
      expect(container.querySelectorAll(".hc-chief-work__plans li").length).toBe(1);
      const finishedNames = [...container.querySelectorAll(".hc-chief-work__finished .hc-chief-work__name")].map(
        (el) => el.textContent,
      );
      expect(finishedNames).toEqual(["DoneNew", "DoneOld"]);

      await act(async () => {
        root.unmount();
      });
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("waterfallSpans, changesSectionModel, homeListsModel, fontPickerModel, customizeDoctor, and commandFolder preserve exact semantics", () => {
    const toolA: AcpmuxActivity = {
      kind: "tool",
      tool: {
        id: "t1",
        kind: "execute",
        title: "Run",
        command: "ls",
        status: "completed",
        startedAt: 100,
        endedAt: 300,
      },
    } as unknown as AcpmuxActivity;
    const toolB: AcpmuxActivity = {
      kind: "tool",
      tool: {
        id: "t2",
        kind: "read",
        title: "Read",
        status: "completed",
        startedAt: 400,
        endedAt: 900,
        background: { endedAt: 900, state: "done" },
      },
    } as unknown as AcpmuxActivity;
    const rows = [{ kind: "activity", items: [toolA, toolB] }] as unknown as AcpmuxRow[];
    const work = waterfallMod.turnWork(rows)!;
    expect(waterfallMod.workEnds(work)).toBe(",900:done");
    const chart = waterfallMod.waterfall({ at: 1000, durationMs: 900 }, work);
    expect(chart.slowest).toBe(1);
    expect(chart.gaps).toEqual([
      { from: 200, to: 300 },
      { from: 800, to: 900 },
    ]);
    expect(chart.gapTotal).toBe(200);
    expect(waterfallMod.waterfallLines(chart).length).toBe(3);

    const prs: SummaryPullRequest[] = [
      {
        url: "https://github.com/a/b/pull/1",
        state: "merged",
        opened: true,
        touched: 100,
      } as unknown as SummaryPullRequest,
      {
        url: "https://github.com/a/b/pull/2",
        state: "open",
        opened: true,
        touched: 50,
      } as unknown as SummaryPullRequest,
      {
        url: "https://github.com/a/b/pull/3",
        state: "open",
        opened: true,
        touched: 200,
      } as unknown as SummaryPullRequest,
    ];
    expect(changesSectionMod.changesOrder(prs, {}).map((p) => p.url)).toEqual([
      "https://github.com/a/b/pull/3",
      "https://github.com/a/b/pull/2",
      "https://github.com/a/b/pull/1",
    ]);
    expect(changesSectionMod.formatCount(12_000)).toBe("12K");
    expect(changesSectionMod.formatCount(12_500)).toBe("12.5K");
    const hs = changesSectionMod.headerStatus({
      url: "https://github.com/a/b/pull/2",
      title: "Fix",
      state: "open",
      checks: { state: "failing" },
      checkList: [{ state: "passed" }, { state: "failed" }, { state: "failed" }],
    } as unknown as HeaderPullRequest);
    expect(hs["https://github.com/a/b/pull/2"]?.failing).toBe(2);

    const reviewSessions = [
      { sessionId: "s1", updatedAt: 100, pullRequest: { state: "open", reviewReady: true } },
      { sessionId: "s2", updatedAt: 300, pullRequest: { state: "open", reviewReady: true } },
      { sessionId: "s3", updatedAt: 300, pullRequest: { state: "open", reviewReady: true } },
      { sessionId: "s4", updatedAt: 200, pullRequest: { state: "open", reviewReady: true } },
    ] as unknown as AcpmuxSessionEntry[];
    const hl = homeListsMod.homeLists(reviewSessions);
    expect(hl.review.map((s) => s.sessionId)).toEqual(["s2", "s3", "s4"]);
    const baseAt = 1_700_000_000_000;
    expect(homeListsMod.age(baseAt, baseAt + 5 * 60_000)).toContain("5");

    const fr = fontPickerMod.fontRows({
      names: ["Inter", "JetBrains Mono", "SF Mono"],
      recent: ["MissingFont", "SF Mono"],
      query: "",
    });
    expect(fr.rows).toEqual([fontPickerMod.DEFAULT_FONT_ROW, "SF Mono", "Inter", "JetBrains Mono"]);
    expect(fontPickerMod.recentAfterPick(["A", "B", "C"], "B")).toEqual(["B", "A", "C"]);
    expect(fontPickerMod.fontFace('Bad"Font\\Name')).toBe('"BadFontName", monospace');
    expect(fontPickerMod.uiFontFace("Inter")).toContain('"Inter"');

    const report: DoctorReport = {
      findings: [
        { id: "1", level: "info", dismissed: false, place: "a.json:12", fixes: [] },
        { id: "2", level: "warning", dismissed: true, place: "b.json:5", fixes: [] },
        { id: "3", level: "warning", dismissed: false, place: "c.json:99", fixes: [{ kind: "open", confirm: false }] },
      ],
    } as unknown as DoctorReport;
    expect(customizeDoctorMod.doctorShown(report)).toBe(true);
    expect(customizeDoctorMod.orderedFindings(report).map((f) => f.id)).toEqual(["3", "1", "2"]);
    expect(customizeDoctorMod.removeName(report.findings[2]!)).toBe("c.json");

    expect(commandFolderMod.commandFolder('cd "/tmp/my-app///" && bun test')).toEqual({
      folder: "my-app",
      rest: "bun test",
    });
    expect(commandFolderMod.commandFolder("cd / && ls")).toEqual({ rest: "cd / && ls" });
    expect(commandFolderMod.commandFolder("cd .. && ls")).toEqual({ rest: "cd .. && ls" });
  });
});
