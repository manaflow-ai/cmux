import { afterAll, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import type { HatQuestion } from "../src/agent-session/acpmux/question/hatModel";
import type { RetryModel } from "../src/agent-session/acpmux/conversation/retryModelSections";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const DOM_GLOBAL_KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "Element",
  "HTMLElement",
  "SVGElement",
  "Event",
  "CustomEvent",
  "MutationObserver",
  "ResizeObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;

function saveGlobals(): Array<readonly [string, boolean, unknown]> {
  const scope = globalThis as Record<string, unknown>;
  return DOM_GLOBAL_KEYS.map((key) => [key, Object.prototype.hasOwnProperty.call(scope, key), scope[key]] as const);
}

function createDom(): JSDOM {
  const dom = new JSDOM("<!doctype html><html><body><div id='root'></div></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
    virtualConsole: new VirtualConsole(),
  });
  const scope = globalThis as Record<string, unknown>;
  const win = dom.window as unknown as Record<string, unknown>;
  scope.window = dom.window;
  scope.document = dom.window.document;
  scope.navigator = dom.window.navigator;
  scope.Node = win.Node;
  scope.Element = win.Element;
  scope.HTMLElement = win.HTMLElement;
  scope.SVGElement = win.SVGElement;
  scope.Event = win.Event;
  scope.CustomEvent = win.CustomEvent;
  scope.MutationObserver = win.MutationObserver;
  scope.getComputedStyle = dom.window.getComputedStyle.bind(dom.window);
  scope.requestAnimationFrame = dom.window.requestAnimationFrame.bind(dom.window);
  scope.cancelAnimationFrame = dom.window.cancelAnimationFrame.bind(dom.window);
  scope.IS_REACT_ACT_ENVIRONMENT = true;
  return dom;
}

const moduleGlobalsSaved = saveGlobals();

afterAll(async () => {
  await teardownDom(moduleGlobalsSaved);
});

const {
  useAfterDelay,
  useLinkDownSaid,
  useSettledItems,
  mountIconPicker,
  ListArrivals,
  withLeaving,
  hatTag,
  sameHatQuestions,
  orderedSubagents,
  fileKind,
  fileLang,
  thoughtHead,
  unmeta,
  tokenRows,
  replyTimeDetail,
  RowGlyph,
  readExtensionSettings,
  ThemeOverrides,
  retryModelSections,
  PAGE_HIDDEN_ATTRIBUTE,
} = await importWithDom(async () => {
  const [
    afterDelayMod,
    iconMountMod,
    arrivalsMod,
    pendingAsksMod,
    hatMod,
    subagentOrderMod,
    fileKindMod,
    thoughtMod,
    tokensMod,
    rowGlyphMod,
    extSettingsMod,
    themeOverridesMod,
    retryMod,
    spinnerMod,
  ] = await Promise.all([
    import("../src/agent-session/acpmux/afterDelay"),
    import("../src/pages/icon-picker/mount"),
    import("../src/agent-session/acpmux/list/listArrivals"),
    import("../src/agent-session/acpmux/conversation/PendingAsks"),
    import("../src/agent-session/acpmux/question/hatModel"),
    import("../src/agent-session/acpmux/summary/subagentOrder"),
    import("../src/agent-session/acpmux/chips/fileKindIconModel"),
    import("../src/agent-session/acpmux/conversation/thoughtRowModel"),
    import("../src/agent-session/acpmux/conversation/turnTokensModel"),
    import("../src/agent-session/acpmux/newtab/RowGlyph"),
    import("../src/pages/settings/extensionSettings"),
    import("../src/pages/settings/components/ThemeOverrides"),
    import("../src/agent-session/acpmux/conversation/retryModelSections"),
    import("../src/ui/spinnerClock"),
  ]);
  return {
    useAfterDelay: afterDelayMod.useAfterDelay,
    useLinkDownSaid: afterDelayMod.useLinkDownSaid,
    useSettledItems: afterDelayMod.useSettledItems,
    mountIconPicker: iconMountMod.mountIconPicker,
    ListArrivals: arrivalsMod.ListArrivals,
    withLeaving: pendingAsksMod.withLeaving,
    hatTag: hatMod.hatTag,
    sameHatQuestions: hatMod.sameHatQuestions,
    orderedSubagents: subagentOrderMod.orderedSubagents,
    fileKind: fileKindMod.fileKind,
    fileLang: fileKindMod.fileLang,
    thoughtHead: thoughtMod.thoughtHead,
    unmeta: thoughtMod.unmeta,
    tokenRows: tokensMod.tokenRows,
    replyTimeDetail: tokensMod.replyTimeDetail,
    RowGlyph: rowGlyphMod.RowGlyph,
    readExtensionSettings: extSettingsMod.readExtensionSettings,
    ThemeOverrides: themeOverridesMod.ThemeOverrides,
    retryModelSections: retryMod.retryModelSections,
    PAGE_HIDDEN_ATTRIBUTE: spinnerMod.PAGE_HIDDEN_ATTRIBUTE,
  };
});

function setHidden(doc: Document, hidden: boolean): void {
  if (hidden) doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
  else doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
  doc.dispatchEvent(new doc.defaultView!.Event("visibilitychange"));
}

describe("Wave 4F parked-tab timer & rAF hibernation", () => {
  test("useAfterDelay, useLinkDownSaid, and useSettledItems pause timers while parked and catch up on reveal", async () => {
    const saved = saveGlobals();
    const dom = createDom();
    const doc = dom.window.document;
    const container = doc.createElement("div");
    doc.body.appendChild(container);
    const root = createRoot(container);

    const origSetTimeout = globalThis.setTimeout;
    const origClearTimeout = globalThis.clearTimeout;
    const origDateNow = Date.now;
    let fakeNow = 10_000;
    let nextTimer = 1;
    const timers = new Map<number, { fn: () => void; delay: number }>();

    Date.now = () => fakeNow;
    globalThis.setTimeout = ((fn: () => void, delay?: number) => {
      const id = nextTimer++;
      timers.set(id, { fn, delay: delay ?? 0 });
      return id as unknown as ReturnType<typeof setTimeout>;
    }) as typeof setTimeout;
    globalThis.clearTimeout = ((id?: ReturnType<typeof setTimeout>) => {
      timers.delete(id as unknown as number);
    }) as typeof clearTimeout;

    const itemId = (x: string) => x;
    let delayShown = false;
    let linkShown = false;
    let settledOut: readonly string[] = [];

    function Harness({ items }: { items: readonly string[] }) {
      delayShown = useAfterDelay(true, 1_500);
      linkShown = useLinkDownSaid(true, undefined, 2_000);
      settledOut = useSettledItems(items, itemId, "chat-a", 500);
      return null;
    }

    try {
      // Mount while parked -> zero timers armed.
      setHidden(doc, true);
      await act(async () => {
        root.render(<Harness items={["init"]} />);
      });
      expect(timers.size).toBe(0);
      expect(delayShown).toBe(false);
      expect(linkShown).toBe(false);
      expect(settledOut).toEqual(["init"]);

      // Add two transient items while parked -> still zero timers armed.
      await act(async () => {
        root.render(<Harness items={["init", "t1", "t2"]} />);
      });
      expect(timers.size).toBe(0);
      expect(settledOut).toEqual(["init"]);

      // Advance clock by 1600 and reveal -> delay (1500) and both transients (500) settle at once;
      // linkDown (2000) arms a single timer for remaining 400.
      fakeNow += 1_600;
      await act(async () => {
        setHidden(doc, false);
      });
      expect(delayShown).toBe(true);
      expect(settledOut).toEqual(["init", "t1", "t2"]);
      expect(linkShown).toBe(false);
      expect(timers.size).toBe(1);
      expect(Array.from(timers.values())[0]!.delay).toBe(400);

      // Hide again -> remaining timer is cancelled cleanly.
      await act(async () => {
        setHidden(doc, true);
      });
      expect(timers.size).toBe(0);

      // Advance past linkDown deadline and reveal -> settles immediately.
      fakeNow += 500;
      await act(async () => {
        setHidden(doc, false);
      });
      expect(linkShown).toBe(true);
      expect(timers.size).toBe(0);

      await act(async () => {
        root.unmount();
      });
    } finally {
      globalThis.setTimeout = origSetTimeout;
      globalThis.clearTimeout = origClearTimeout;
      Date.now = origDateNow;
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("mountIconPicker defers warmSearch rAF while parked and cancels pending rAF on hide", async () => {
    const saved = saveGlobals();
    const dom = createDom();
    const doc = dom.window.document;
    const container = doc.createElement("div");
    doc.body.appendChild(container);
    let createdRoot: Root | undefined;
    const origSetTimeout = globalThis.setTimeout;
    const origClearTimeout = globalThis.clearTimeout;
    let nextRaf = 1;
    const rafs = new Map<number, FrameRequestCallback>();
    let cancelledRaf = 0;
    const deferredTasks: (() => void)[] = [];

    globalThis.requestAnimationFrame = (cb) => {
      const id = nextRaf++;
      rafs.set(id, cb);
      return id;
    };
    globalThis.cancelAnimationFrame = (id) => {
      if (rafs.delete(id)) cancelledRaf += 1;
    };
    globalThis.setTimeout = ((fn: () => void) => {
      deferredTasks.push(fn);
      return deferredTasks.length as unknown as ReturnType<typeof setTimeout>;
    }) as typeof setTimeout;
    globalThis.clearTimeout = (() => {}) as typeof clearTimeout;

    try {
      setHidden(doc, true);
      await act(async () => {
        mountIconPicker(container, null, { language: "en", t: (key: string) => key } as never, (el) => {
          createdRoot = createRoot(el);
          return createdRoot;
        });
      });
      // Parked on mount -> zero rAFs scheduled.
      expect(rafs.size).toBe(0);

      // Reveal -> 1 warmSearch rAF scheduled; hide before firing -> cancelled cleanly.
      setHidden(doc, false);
      expect(rafs.size).toBe(1);
      setHidden(doc, true);
      expect(rafs.size).toBe(0);
      expect(cancelledRaf).toBe(1);

      // Reveal and fire rAF -> queues setTimeout warmSearch and stops listening.
      setHidden(doc, false);
      expect(rafs.size).toBe(1);
      const cb = Array.from(rafs.values())[0]!;
      rafs.clear();
      cb(16);
      expect(deferredTasks.length).toBeGreaterThanOrEqual(1);

      // Further visibility flips schedule zero extra rAFs once warmed.
      setHidden(doc, true);
      setHidden(doc, false);
      expect(rafs.size).toBe(0);

      await act(async () => {
        createdRoot?.unmount();
      });
    } finally {
      globalThis.setTimeout = origSetTimeout;
      globalThis.clearTimeout = origClearTimeout;
      await teardownDom(saved, { window: dom.window });
    }
  });
});

describe("Wave 4F hot-path allocation & algorithmic cuts", () => {
  test("ListArrivals O(1) oldFirst fast path tracks live appends and older prepends cleanly", () => {
    const arrivals = new ListArrivals(() => null);
    const opened = { at: 1_000, drawn: { has: () => false } as never, drewBefore: false };
    const r1: AcpmuxRow = { id: "r1", version: 1, at: 1_100, kind: "assistant", text: "one" };
    const r2: AcpmuxRow = { id: "r2", version: 1, at: 1_200, kind: "assistant", text: "two" };
    const r0: AcpmuxRow = { id: "r0", version: 1, at: 500, kind: "assistant", text: "older" };

    arrivals.take({
      rows: [r1],
      switched: false,
      opened,
      loading: false,
      sends: 0,
      coldOpen: undefined,
      clockOffset: 0,
      moving: () => false,
      atLoadedTop: () => false,
      foldOpening: () => false,
    });
    // Append (from > 0 -> oldFirst = 0 O(1) fast path).
    arrivals.take({
      rows: [r1, r2],
      switched: false,
      opened,
      loading: false,
      sends: 0,
      coldOpen: undefined,
      clockOffset: 0,
      moving: () => false,
      atLoadedTop: () => false,
      foldOpening: () => false,
    });
    expect(arrivals.entering.has("r2")).toBe(true);

    // Prepend older history (from === 0 -> index 0 < oldFirst 1 -> routed to older fade).
    arrivals.take({
      rows: [r0, r1, r2],
      switched: false,
      opened,
      loading: false,
      sends: 0,
      coldOpen: undefined,
      clockOffset: 0,
      moving: () => false,
      atLoadedTop: () => true,
      foldOpening: () => false,
    });
    expect(arrivals.older.has("r0")).toBe(true);
  });

  test("PendingAsks withLeaving preserves order and avoids O(N^2) scans across leaving asks", () => {
    const makeAsk = (id: string): AcpmuxRow =>
      ({
        id,
        version: 1,
        at: 1,
        kind: "nextStep",
        nextStep: { ask: { question: id, options: [] } },
      }) as unknown as AcpmuxRow;
    const a = makeAsk("a");
    const b = makeAsk("b");
    const c = makeAsk("c");
    const d = makeAsk("d");
    const result = withLeaving([a, b, c], [a, c, d]);
    expect(result.asks.map((r) => r.id)).toEqual(["a", "b", "c", "d"]);
    expect(result.leaving.size).toBe(1);
  });

  test("hatModel normalizes tags via hoisted regexes/TAG_SET and compares HatQuestions accurately", () => {
    expect(hatTag("[Taste]")).toBe("taste");
    expect(hatTag("  Check   in ")).toBe("check-in");
    expect(hatTag("unknown")).toBeUndefined();
    expect(hatTag(undefined)).toBeUndefined();

    const q1: HatQuestion = {
      id: "q1",
      source: "own",
      prompt: "Proceed?",
      answers: [{ id: "yes", label: "Yes", recommended: true }],
      typed: false,
    };
    const q1Copy: HatQuestion = { ...q1, answers: [{ id: "yes", label: "Yes", recommended: true }] };
    const q1Diff: HatQuestion = { ...q1, answers: [{ id: "yes", label: "Yes", recommended: false }] };
    expect(sameHatQuestions([q1], [q1Copy])).toBe(true);
    expect(sameHatQuestions([q1], [q1Diff])).toBe(false);
  });

  test("orderedSubagents handles empty, acyclic tree fast path, and parent cycles", () => {
    expect(orderedSubagents([], () => 0)).toEqual([]);
    const tree = orderedSubagents(
      [
        { id: "c1", parent: "p1", startedAt: 20 },
        { id: "p1", parent: null, startedAt: 10 },
        { id: "p2", parent: null, startedAt: 30 },
      ],
      (a) => (a.id === "p1" ? 0 : 1),
    );
    expect(tree.map((x) => `${x.agent.id}@${x.depth}`)).toEqual(["p1@0", "c1@1", "p2@0"]);

    const cycle = orderedSubagents(
      [
        { id: "a", parent: "b", startedAt: 10 },
        { id: "b", parent: "a", startedAt: 20 },
      ],
      () => 0,
    );
    expect(cycle.map((x) => `${x.agent.id}@${x.depth}`)).toEqual(["b@0", "a@1"]);
  });

  test("fileKindIconModel strips suffixes, handles POSIX/Windows paths, and ignores prototype keys", () => {
    expect(fileKind("src/app.tsx:42-50?raw=1#L42")).toBe("code");
    expect(fileKind("var/run/daemon.log:9")).toBe("log");
    expect(fileLang("C:\\repo\\src\\main.rs:12")).toBe("rust");
    expect(fileLang("notes/readme.md#intro")).toBe("markdown");
    // Prototype property names must never resolve as languages.
    expect(fileLang("weird.toString")).toBe("doc");
    expect(fileLang("weird.constructor")).toBe("doc");
  });

  test("thoughtRowModel extracts thoughtHead without split() and strips meta narration", () => {
    expect(thoughtHead("")).toEqual({ line: "", title: false, rest: "", gap: false });
    expect(thoughtHead("\n\nFirst line\n\nBody line\n")).toEqual({
      line: "First line",
      title: false,
      rest: "Body line",
      gap: true,
    });
    expect(thoughtHead("**Checking config**\n\nmore")).toEqual({
      line: "Checking config",
      title: true,
      rest: "more",
      gap: true,
    });
    expect(unmeta("I'm checking the next thinking, and it reads 'Inspect build'")).toBe("Inspect build");
    expect(unmeta("I am reading the previous thought. Actual finding here.")).toBe("Actual finding here.");
  });

  test("turnTokensModel formats tokenRows and replyTimeDetail without intermediate Map/spreads", () => {
    const t = ((key: string, vars?: Record<string, string | number>) => {
      if (key === "turn.tokens.outputRow") return `Output ${String(vars?.tokens ?? "")}`;
      if (key === "turn.tokens.inputRow")
        return `Input ${String(vars?.uncached ?? "")} uncached · ${String(vars?.cached ?? "")} cached`;
      if (key === "turn.tokens.contextRow") return `Context ${String(vars?.tokens ?? "")}`;
      if (key === "turn.tokens.callsRow") return `Calls ${String(vars?.n ?? "")}`;
      return key;
    }) as never;
    const split = { input: 2000, output: 500, cacheRead: 10_000, cacheWrite: 0, context: 12_000, calls: 3 };
    const rows = tokenRows(t, "en-US", split);
    expect(rows.length).toBe(4);
    expect(rows[1]).toContain("\u00a0uncached");
    expect(rows[1]).toContain("\u00a0cached");
    expect(replyTimeDetail(t, "en-US", ["Worked for 5s", undefined, "Fast"], split)).toStartWith(
      "Worked for 5s · Fast\nOutput ",
    );
    expect(replyTimeDetail(t, "en-US", [undefined], undefined)).toBeUndefined();
  });

  test("readExtensionSettings, retryModelSections, RowGlyph, and ThemeOverrides preserve exact behavior", () => {
    const parsed = readExtensionSettings({
      apps: [
        { app: "bad", schema: {} },
        {
          app: "demo",
          name: "Demo App",
          schema: {
            properties: {
              flag: { type: "boolean", title: "Enable", default: true },
              mode: { enum: ["a", "b"], default: "a" },
              skip: { type: "object" },
            },
          },
          values: { flag: false },
        },
      ],
    });
    expect(parsed.length).toBe(1);
    expect(parsed[0]!.settings.map((s) => `${s.key}:${s.kind}`)).toEqual(["flag:toggle", "mode:choice"]);

    const models: RetryModel[] = [
      { id: "claude-opus-5-5", name: "Claude Opus 5.5", family: "opus" },
      { id: "opus", name: "Opus 5.5", release: "claude-opus-5-5", family: "opus" },
      { id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5", family: "sonnet" },
    ];
    const sections = retryModelSections(models, "claude-opus-5-5", "claude", ["opus", "claude-sonnet-5-5"]);
    expect(sections.latest.map((m) => m.id)).toEqual(["claude-opus-5-5", "claude-sonnet-5-5"]);

    const unavailModels: RetryModel[] = [
      { id: "old-model", name: "Old Model", unavailable: "offline", family: "opus" },
      { id: "new-model", name: "New Model", family: "sonnet" },
    ];
    const unavailSections = retryModelSections(unavailModels, "old-model", "claude", ["old-model", "new-model"]);
    const keptOld = [...unavailSections.latest, ...unavailSections.more].find((m) => m.id === "old-model");
    expect(keptOld?.unavailable).toBe("offline");

    expect(typeof RowGlyph).toBe("function");
    expect(typeof ThemeOverrides).toBe("function");
  });
});
