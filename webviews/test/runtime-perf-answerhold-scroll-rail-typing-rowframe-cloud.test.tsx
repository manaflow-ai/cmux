import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

type TimerRecord = { id: number; delay: number; cleared: boolean; fn: () => void };

function setupDom(html: string) {
  const dom = new JSDOM(html, { url: "https://cmux.test/" });
  const { window } = dom;
  const raf = ((cb: FrameRequestCallback) => {
    void cb;
    return 1;
  }) as typeof window.requestAnimationFrame;
  const caf = ((id: number) => {
    void id;
  }) as typeof window.cancelAnimationFrame;
  (window as unknown as Record<string, unknown>).requestAnimationFrame = raf;
  (window as unknown as Record<string, unknown>).cancelAnimationFrame = caf;
  const scope = globalThis as Record<string, unknown>;
  const globals: Record<string, unknown> = {
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    HTMLDivElement: window.HTMLDivElement,
    Element: window.Element,
    Node: window.Node,
    Event: window.Event,
    CustomEvent: window.CustomEvent,
    KeyboardEvent: window.KeyboardEvent,
    MutationObserver: window.MutationObserver,
    requestAnimationFrame: raf,
    cancelAnimationFrame: caf,
    getComputedStyle: window.getComputedStyle.bind(window),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  const saved = Object.keys(globals).map((key) => [key, key in scope, scope[key]] as const);
  Object.assign(scope, globals);
  return { dom, saved };
}

function installVisibilityStub(doc: Document) {
  let hidden = false;
  let added = 0;
  let removed = 0;
  Object.defineProperty(doc, "hidden", {
    configurable: true,
    get: () => hidden,
  });
  const origAdd = doc.addEventListener.bind(doc);
  const origRemove = doc.removeEventListener.bind(doc);
  doc.addEventListener = ((type: string, listener: EventListenerOrEventListenerObject, opts?: unknown) => {
    if (type === "visibilitychange") added += 1;
    return origAdd(type, listener, opts as AddEventListenerOptions);
  }) as typeof doc.addEventListener;
  doc.removeEventListener = ((type: string, listener: EventListenerOrEventListenerObject, opts?: unknown) => {
    if (type === "visibilitychange") removed += 1;
    return origRemove(type, listener, opts as AddEventListenerOptions);
  }) as typeof doc.removeEventListener;
  return {
    setHidden(next: boolean, win: { Event: typeof Event }) {
      hidden = next;
      doc.dispatchEvent(new win.Event("visibilitychange"));
    },
    counts: () => ({ added, removed }),
  };
}

describe("Wave 4L runtime perf regressions", () => {
  test("useAnswerHold and useAnswerHoldSet coalesce timers and hibernate while page is hidden", async () => {
    const { dom, saved } = setupDom("<!doctype html><html><body><div id='root'></div></body></html>");
    const vis = installVisibilityStub(dom.window.document);
    const timers: TimerRecord[] = [];
    let nextId = 1;
    let fakeNow = 100_000;
    const origSetTimeout = globalThis.setTimeout;
    const origClearTimeout = globalThis.clearTimeout;
    const origDateNow = Date.now;
    globalThis.setTimeout = ((fn: () => void, delay?: number) => {
      const rec: TimerRecord = { id: nextId++, delay: Number(delay ?? 0), cleared: false, fn };
      timers.push(rec);
      return rec.id as unknown as ReturnType<typeof setTimeout>;
    }) as typeof setTimeout;
    globalThis.clearTimeout = ((id?: ReturnType<typeof setTimeout>) => {
      const rec = timers.find((entry) => entry.id === Number(id));
      if (rec) rec.cleared = true;
    }) as typeof clearTimeout;
    Date.now = () => fakeNow;

    let root: ReturnType<typeof createRoot> | null = null;
    try {
      const { useAnswerHold, useAnswerHoldSet } = await importWithDom(
        () => import("../src/agent-session/acpmux/answerHold"),
      );
      let singleVal: string | undefined;
      let setSingle!: (next: string | undefined) => void;
      let released: string[] = [];
      let setApi!: ReturnType<typeof useAnswerHoldSet>;

      function Harness() {
        const [v, setV] = useAnswerHold<string>(1000, (old) => released.push(old));
        singleVal = v;
        setSingle = setV;
        setApi = useAnswerHoldSet(1000);
        return <div />;
      }

      const host = dom.window.document.getElementById("root")!;
      root = createRoot(host);
      await act(async () => {
        root!.render(<Harness />);
      });

      await act(async () => {
        setSingle("ask-1");
        setApi.add("a");
        setApi.add("b");
        setApi.add("c");
      });
      // 1 timer for useAnswerHold + 1 coalesced timer for all 3 entries in useAnswerHoldSet
      const activeBeforeHide = timers.filter((entry) => !entry.cleared);
      expect(activeBeforeHide.length).toBe(2);
      expect(singleVal).toBe("ask-1");
      expect([...setApi.held]).toEqual(["a", "b", "c"]);

      // Hide cancels both timers
      vis.setHidden(true, dom.window);
      expect(timers.filter((entry) => !entry.cleared).length).toBe(0);

      // Advance past deadline while hidden, then reveal -> expires single + all 3 set ids in one sweep
      fakeNow += 1200;
      await act(async () => {
        vis.setHidden(false, dom.window);
      });
      expect(singleVal).toBeUndefined();
      expect(released).toEqual(["ask-1"]);
      expect(setApi.held.size).toBe(0);
      expect(vis.counts().removed).toBe(vis.counts().added);
    } finally {
      if (root) {
        await act(async () => {
          root!.unmount();
        });
      }
      globalThis.setTimeout = origSetTimeout;
      globalThis.clearTimeout = origClearTimeout;
      Date.now = origDateNow;
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("ReaderScroll, RailRevealIntent, and TypingSignal hibernate/cancel timers on page hide and detach cleanly", async () => {
    const { dom, saved } = setupDom("<!doctype html><html><body></body></html>");
    const vis = installVisibilityStub(dom.window.document);
    const timers: TimerRecord[] = [];
    let nextId = 1;
    let fakeNow = 5_000;
    const fakeSet = (fn: () => void, ms: number) => {
      const rec: TimerRecord = { id: nextId++, delay: ms, cleared: false, fn };
      timers.push(rec);
      return rec.id;
    };
    const fakeClear = (id: unknown) => {
      const rec = timers.find((entry) => entry.id === Number(id));
      if (rec) rec.cleared = true;
    };

    try {
      const { ReaderScroll } = await importWithDom(
        () => import("../src/agent-session/acpmux/summary/heldWhileScrolling"),
      );
      const { RailRevealIntent } = await importWithDom(
        () => import("../src/agent-session/acpmux/threadMinimap/railIntent"),
      );
      const { TypingSignal } = await importWithDom(() => import("../src/agent-session/guest/typingSignal"));

      const scroll = new ReaderScroll({ setTimer: fakeSet, clearTimer: fakeClear }, 250);
      scroll.scrolled();
      expect(scroll.read()).toBe(true);

      let revealed = 0;
      const rail = new RailRevealIntent(
        () => {
          revealed += 1;
        },
        () => {},
        { set: fakeSet, clear: fakeClear },
        140,
      );
      rail.enter(0);

      const sent: boolean[] = [];
      const typing = new TypingSignal(
        (on) => {
          sent.push(on);
          return true;
        },
        { set: fakeSet, clear: fakeClear, now: () => fakeNow },
      );
      typing.input("hello");
      expect(sent).toEqual([true]);

      // Hide tab -> releases scroll, cancels rail dwell, stops typing (defers rate-limited off until reveal)
      vis.setHidden(true, dom.window);
      expect(scroll.read()).toBe(false);
      expect(revealed).toBe(0);
      expect(timers.filter((entry) => !entry.cleared).length).toBe(0);

      // Advance past rate-limit gap and reveal -> flushes pending typing=false and detaches all listeners
      fakeNow += 600;
      vis.setHidden(false, dom.window);
      expect(sent).toEqual([true, false]);
      typing.dispose();
      expect(vis.counts().removed).toBe(vis.counts().added);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("virtualTranscriptModel compares rows and frames accurately with zero Object.keys allocations", async () => {
    const { isRowClone, sameRowFrame } = await importWithDom(
      () => import("../src/agent-session/acpmux/virtualTranscriptModel"),
    );
    const rowA = {
      id: "r1",
      kind: "assistant",
      at: 10,
      version: 2,
      text: "hi",
      below: false,
      ended: true,
    } as AcpmuxRow;
    const rowB = {
      id: "r1",
      kind: "assistant",
      at: 10,
      version: 2,
      text: "hi",
      below: false,
      ended: true,
    } as AcpmuxRow;
    const rowC = {
      id: "r1",
      kind: "assistant",
      at: 10,
      version: 3,
      text: "hi",
      below: false,
      ended: true,
    } as AcpmuxRow;
    expect(isRowClone(rowA, rowB)).toBe(true);
    expect(isRowClone(rowA, rowC)).toBe(false);

    expect(
      sameRowFrame(
        { row: rowA, offscreen: false, children: "a", flag: 1 },
        { row: rowB, offscreen: true, children: "b", flag: 1 },
      ),
    ).toBe(true);
    expect(sameRowFrame({ row: rowA, flag: 1 }, { row: rowC, flag: 1 })).toBe(false);
    expect(sameRowFrame({ row: rowA, flag: 1 }, { row: rowB, flag: 1, extra: 2 })).toBe(false);
  });

  test("toolInputFields handles empty JSON fast paths, exactPretty indentation, and fieldsText", async () => {
    const { exactPretty, fieldsText, inputFields } = await importWithDom(
      () => import("../src/agent-session/acpmux/conversation/toolInputFields"),
    );
    const fields = inputFields({ a: null, b: "", c: [], d: {}, e: "hello\n" });
    expect(fields).toEqual([
      { key: "a", text: "null", look: "value" },
      { key: "b", text: '""', look: "value" },
      { key: "c", text: "[]", look: "value" },
      { key: "d", text: "{}", look: "value" },
      { key: "e", text: "hello", look: "prose" },
    ]);
    expect(fieldsText(fields!, (s) => s)).toBe('null\n""\n[]\n{}\nhello');

    const pretty = exactPretty('{"id":9007199254740993,"nested":{"msg":"hi\\n"},"empty":[]}');
    expect(pretty).toContain("9007199254740993");
    expect(pretty).toContain('"msg": "hi"');
    expect(pretty).toContain('"empty": []');
  });

  test("cloudV2Moves, chatCloudOptions, webSourceList, and ModelHarnessSettings preserve exact semantics", async () => {
    const { dom, saved } = setupDom("<!doctype html><html><body></body></html>");
    const store = new Map<string, string>();
    const fakeStorage = {
      getItem: (k: string) => store.get(k) ?? null,
      setItem: (k: string, v: string) => void store.set(k, v),
      removeItem: (k: string) => void store.delete(k),
    };
    const scope = globalThis as Record<string, unknown>;
    const hadLocalStorage = "localStorage" in scope;
    const origLocalStorage = scope.localStorage;
    Object.defineProperty(globalThis, "localStorage", { configurable: true, value: fakeStorage });
    Object.defineProperty(dom.window, "localStorage", { configurable: true, value: fakeStorage });

    try {
      const { CLOUD_V2_OPTION, cloudV2StartOptions, githubURLRepo, splitCloudV2Options } = await importWithDom(
        () => import("../src/agent-session/acpmux/cloudV2Moves"),
      );
      const { mergeCloudOptions, savedProjectCloudOptions, saveProjectCloudOptions } = await importWithDom(
        () => import("../src/agent-session/acpmux/cloudOptions/chatCloudOptions"),
      );
      const { webSources } = await importWithDom(
        () => import("../src/agent-session/acpmux/conversation/webSourceList"),
      );
      const { installedRoute, pickerAgents } = await importWithDom(
        () => import("../src/pages/settings/components/ModelHarnessSettings"),
      );

      expect(githubURLRepo("git:https://github.com/manaflow/cmux.git")).toBe("manaflow/cmux");
      const startOpts = cloudV2StartOptions({
        cwd: "git:https://github.com/manaflow/cmux.git",
        environment: "env-1",
        envVars: [
          { name: "APP_ENV", value: "prod" },
          { name: "API_TOKEN", value: "secret" },
          { name: "LOCAL_REF", secretRef: "folder:.env#LOCAL_REF" },
        ],
      } as never);
      expect(startOpts[CLOUD_V2_OPTION.repo]).toBe("manaflow/cmux");
      expect(startOpts[CLOUD_V2_OPTION.env]).toBe(JSON.stringify({ APP_ENV: "prod" }));
      expect(startOpts[CLOUD_V2_OPTION.envRefs]).toBe(JSON.stringify({ LOCAL_REF: "folder:.env#LOCAL_REF" }));
      const split = splitCloudV2Options({ ...startOpts, effort: "high" });
      expect(split.held).toEqual({ effort: "high" });
      expect(split.direct.length).toBe(4);

      const merged = mergeCloudOptions({ team: "t1", size: "m" }, { size: undefined, snapshot: "snap-1" });
      expect(merged).toEqual({ team: "t1", snapshot: "snap-1" });
      saveProjectCloudOptions("/repo/app///", { team: "t1", mcpServers: ["srv1", ""] });
      expect(savedProjectCloudOptions("/repo/app")).toEqual({ team: "t1", mcpServers: ["srv1"] });

      expect(webSources(undefined)).toBe(
        webSources({ id: "t1", title: "Read", kind: "read", status: "completed" } as never),
      );

      const agents = pickerAgents(
        [
          { id: "custom-a", name: "A", mark: "a", routes: [] },
          { id: "custom-b", name: "B", mark: "b", routes: [] },
        ],
        [{ id: "provider:custom-a" }],
      );
      expect(agents.map((a) => a.id)).toEqual(["custom-b"]);
      expect(
        installedRoute({ id: "c", name: "C", mark: "c", routes: [{ id: "codex", acpmuxHarness: "codex" } as never] }, {
          harnesses: [{ id: "codex", installed: true, kind: "agent" } as never],
        } as never),
      ).toBe("codex");
    } finally {
      if (hadLocalStorage)
        Object.defineProperty(globalThis, "localStorage", { configurable: true, value: origLocalStorage });
      else delete scope.localStorage;
      await teardownDom(saved, { window: dom.window });
    }
  });
});
