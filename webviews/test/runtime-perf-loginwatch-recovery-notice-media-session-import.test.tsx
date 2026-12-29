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

describe("Wave 4J runtime perf regressions", () => {
  test("watchLogin hibernates polling while hidden, resumes on reveal, and detaches on stop", async () => {
    const { dom, saved } = setupDom("<!doctype html><html><body></body></html>");
    const vis = installVisibilityStub(dom.window.document);
    const timers: TimerRecord[] = [];
    let nextId = 1;
    let fakeNow = 10_000;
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

    try {
      const { watchLogin } = await importWithDom(() => import("../src/agent-session/acpmux/loginWatch"));
      let checks = 0;
      let signedInCalls = 0;
      const stop = watchLogin("copilot", {
        pollMs: 1000,
        waitMs: 5000,
        check: async () => {
          checks += 1;
          return checks >= 1 ? ({ id: "copilot", auth: "signedIn", verdict: "ready" } as never) : undefined;
        },
        signedIn: () => {
          signedInCalls += 1;
        },
      });
      expect(timers.length).toBe(1);
      expect(vis.counts().added).toBe(1);

      // Hide tab -> cancels pending poll timer
      vis.setHidden(true, dom.window);
      expect(timers[0]!.cleared).toBe(true);
      expect(checks).toBe(0);

      // Reveal -> immediately triggers poll and signs in, detaching visibility listener
      vis.setHidden(false, dom.window);
      await Promise.resolve();
      await Promise.resolve();
      expect(checks).toBe(1);
      expect(signedInCalls).toBe(1);
      expect(vis.counts().removed).toBe(1);
      stop();

      // Start while already hidden, then stop while hidden -> zero timers armed and listener removed
      vis.setHidden(true, dom.window);
      const stopHidden = watchLogin("codex", {
        pollMs: 1000,
        waitMs: 5000,
        check: async () => undefined,
        signedIn: () => {},
      });
      expect(timers.length).toBe(1);
      expect(vis.counts().added).toBe(2);
      stopHidden();
      expect(vis.counts().removed).toBe(2);
    } finally {
      globalThis.setTimeout = origSetTimeout;
      globalThis.clearTimeout = origClearTimeout;
      Date.now = origDateNow;
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("draftMediaShape hibernates image frame countdown while hidden and cleans up visibility listener", async () => {
    const { dom, saved } = setupDom("<!doctype html><html><body></body></html>");
    const vis = installVisibilityStub(dom.window.document);
    const rafQueue = new Map<number, FrameRequestCallback>();
    let rafId = 1;
    let cancelled = 0;
    const origRaf = globalThis.requestAnimationFrame;
    const origCaf = globalThis.cancelAnimationFrame;
    globalThis.requestAnimationFrame = ((cb: FrameRequestCallback) => {
      const id = rafId++;
      rafQueue.set(id, cb);
      return id;
    }) as typeof requestAnimationFrame;
    globalThis.cancelAnimationFrame = ((id: number) => {
      if (rafQueue.delete(id)) cancelled += 1;
    }) as typeof cancelAnimationFrame;

    try {
      const { draftShapeOf } = await importWithDom(
        () => import("../src/agent-session/acpmux/composer/draftMediaShape"),
      );
      const file = new dom.window.File([new Uint8Array([1, 2, 3])], "photo.png", { type: "image/png" });
      const shape = draftShapeOf(file, false);
      let paints = 0;
      const unsub = shape.subscribe(() => {
        paints += 1;
      });
      expect(rafQueue.size).toBe(1);
      expect(vis.counts().added).toBe(1);

      // Hide cancels pending rAF without settling
      vis.setHidden(true, dom.window);
      expect(rafQueue.size).toBe(0);
      expect(cancelled).toBe(1);
      expect(shape.read()).toBe(0);

      // Reveal restarts rAF countdown; 3 ticks settle ratio to 1 and remove visibility listener
      vis.setHidden(false, dom.window);
      expect(rafQueue.size).toBe(1);
      for (let i = 0; i < 3; i += 1) {
        const entry = [...rafQueue.entries()][0];
        if (!entry) break;
        rafQueue.delete(entry[0]);
        entry[1](i * 16);
      }
      expect(shape.read()).toBe(1);
      expect(paints).toBe(1);
      expect(vis.counts().removed).toBe(1);
      unsub();
    } finally {
      globalThis.requestAnimationFrame = origRaf;
      globalThis.cancelAnimationFrame = origCaf;
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("useBackgroundNotice hibernates auto-dismiss timer while hidden and clears immediately on reveal past deadline", async () => {
    const { dom, saved } = setupDom("<!doctype html><html><body><div id='root'></div></body></html>");
    const vis = installVisibilityStub(dom.window.document);
    const timers: TimerRecord[] = [];
    let nextId = 1;
    let fakeNow = 50_000;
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
      const { BACKGROUND_NOTICE_MS, useBackgroundNotice } = await importWithDom(
        () => import("../src/agent-session/acpmux/conversation/backgroundNotice"),
      );
      let api: ReturnType<typeof useBackgroundNotice> | undefined;
      function Harness() {
        api = useBackgroundNotice("s1");
        return <div data-notice={api.notice ?? "none"} />;
      }
      const host = dom.window.document.getElementById("root")!;
      root = createRoot(host);
      await act(async () => {
        root!.render(<Harness />);
      });
      await act(async () => {
        api!.track(Promise.resolve({ backgrounded: true }));
      });
      expect(api!.notice).toBe("moved");
      expect(timers.length).toBe(1);
      expect(vis.counts().added).toBe(1);

      // Hide cancels dismiss timer
      vis.setHidden(true, dom.window);
      expect(timers[0]!.cleared).toBe(true);
      expect(api!.notice).toBe("moved");

      // Advance past deadline while hidden, then reveal -> clears notice immediately and detaches listener
      fakeNow += BACKGROUND_NOTICE_MS + 100;
      await act(async () => {
        vis.setHidden(false, dom.window);
      });
      expect(api!.notice).toBeUndefined();
      expect(vis.counts().removed).toBe(1);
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

  test("timeBreakdownModel validates with Set, skips sort when sorted, and detects unknown category tokens", async () => {
    const { hasUnknownCategoryTokens, normalizedTimeBreakdown } = await importWithDom(
      () => import("../src/agent-session/acpmux/session-info/timeBreakdownModel"),
    );

    const unsorted = normalizedTimeBreakdown({
      totalMs: 300,
      tokensComplete: true,
      spans: [
        { startAt: 200, endAt: 260, turnSeq: 2, category: "run", tokens: 10 },
        { startAt: 100, endAt: 180, turnSeq: 1, category: "read", tokens: -5 },
        { startAt: 50, endAt: 60, turnSeq: 0, category: "invalid" },
      ],
      categories: [
        { id: "read", wallMs: 75, tokens: 12 },
        { id: "run", wallMs: 65 },
        { id: "bogus", wallMs: 15 },
      ],
    });
    expect(unsorted.spans.map((s) => s.turnSeq)).toEqual([1, 2]);
    expect(unsorted.spans[0]!.tokens).toBeUndefined();
    expect(unsorted.categories.map((c) => c.id)).toEqual(["read", "run"]);
    expect(hasUnknownCategoryTokens(unsorted)).toBe(true);

    const complete = normalizedTimeBreakdown({
      totalMs: 105,
      tokensComplete: true,
      spans: [
        { startAt: 0, endAt: 55, turnSeq: 0, category: "think", tokens: 5 },
        { startAt: 55, endAt: 105, turnSeq: 1, category: "edit", tokens: 8 },
      ],
      categories: [{ id: "think", wallMs: 55, tokens: 5 }],
    });
    expect(complete.spans.map((s) => s.turnSeq)).toEqual([0, 1]);
    expect(hasUnknownCategoryTokens(complete)).toBe(false);
  });

  test("shortcutKeycaps parses modifiers, chords, and aria-keyshortcuts without split/Array.from", async () => {
    const { ariaKeyshortcuts, splitShortcutKeycaps } = await importWithDom(
      () => import("../src/agent-session/acpmux/shortcutKeycaps"),
    );
    expect(splitShortcutKeycaps(undefined)).toEqual([]);
    expect(splitShortcutKeycaps("   ")).toEqual([]);
    expect(splitShortcutKeycaps("⇧⌘P")).toEqual([["⇧", "⌘", "P"]]);
    expect(splitShortcutKeycaps("⌘K\u00a0 ⌃⌥↩")).toEqual([
      ["⌘", "K"],
      ["⌃", "⌥", "↩"],
    ]);
    expect(splitShortcutKeycaps("⇧⌘F12")).toEqual([["⇧", "⌘", "F12"]]);
    expect(ariaKeyshortcuts("⌘K ⌃⌥↩")).toBe("Meta+K Control+Alt+Enter");
    expect(ariaKeyshortcuts("  ")).toBeUndefined();
  });

  test("sourcePickerModel matches queries without split and flattens cloudSourceFolders directly", async () => {
    const { cloudSourceFolders, matchesSourceQuery } = await importWithDom(
      () => import("../src/agent-session/acpmux/sourcePickerModel"),
    );
    expect(matchesSourceQuery("manaflow/cmux-next", "")).toBe(true);
    expect(matchesSourceQuery("manaflow/cmux-next", "   ")).toBe(true);
    expect(matchesSourceQuery("manaflow/cmux-next", "MANA  NEXT")).toBe(true);
    expect(matchesSourceQuery("manaflow/cmux-next", "mana missing")).toBe(false);
    expect(matchesSourceQuery("manaflow/cmux-next", "mana\u00a0next")).toBe(true);
    expect(matchesSourceQuery("manaflow/cmux-next", "mana\u3000next")).toBe(true);

    const folders = cloudSourceFolders(
      [
        { peer: "m1", cwd: "/work/app///", activityAt: 100 },
        { peer: "m1", cwd: "/work/app", activityAt: 250 },
        { peer: "m1", cwd: "/work/failed", lane: "failed", turnCount: 1 },
        { peer: "m2", cwd: "/srv/api/", activityAt: 50 },
      ],
      [
        { id: "m1", label: "Box One", kind: "cloud" },
        { id: "m2", label: "Box Two", kind: "cloud", disabled: true },
      ],
      { m1: "cloud", m2: "cloud" },
    );
    expect(folders.map((f) => [f.peer, f.id, f.at, f.disabled ?? false])).toEqual([
      ["m1", "/work/app", 250, false],
      ["m2", "/srv/api", 50, true],
    ]);
  });

  test("usageLimits enforces exact Date range bound without Date allocation and formats plans/rows", async () => {
    const { planLimitRows, planName, usageLimitsOf } = await importWithDom(
      () => import("../src/agent-session/acpmux/usageLimits"),
    );
    const parsed = usageLimitsOf({
      plan: "max_team-pro",
      windows: [
        { id: "session", usedPercent: 42, resetsAt: 8.64e12 },
        { id: "weekly", usedPercent: 10, resetsAt: 8.65e12 },
      ],
      credits: { balance: "1234.5" },
    });
    expect(parsed?.windows[0]?.resetsAt).toBe(8.64e12);
    expect(parsed?.windows[1]?.resetsAt).toBeUndefined();
    expect(planName(parsed?.plan)).toBe("Max Team Pro");
    const t = ((key: string, values?: Record<string, unknown>) =>
      values ? `${key}:${JSON.stringify(values)}` : key) as never;
    const rows = planLimitRows(parsed, t, 0, "en-US");
    expect(rows.map((row) => row.id)).toEqual(["session", "weekly", "credits"]);
  });

  test("importSession streams JSONL without splitting past MAX_MESSAGES and preserves surrogate-pair fingerprint", async () => {
    const { importedPrompt, parseImportedSession } = await importWithDom(
      () => import("../src/agent-session/acpmux/importSession"),
    );
    const lines: string[] = [];
    for (let i = 0; i < 150; i += 1) {
      lines.push(
        JSON.stringify({
          type: i % 2 === 0 ? "user" : "assistant",
          cwd: "/repo",
          message: {
            content: i === 0 ? [{ text: "<user_query>hello 🚀</user_query>" }] : [{ text: `msg-${i}` }],
          },
        }),
      );
    }
    const parsed = parseImportedSession(lines.join("\r\n"), "chat.jsonl");
    expect(parsed.source).toBe("claude");
    expect(parsed.cwd).toBe("/repo");
    expect(parsed.messages.length).toBe(120);
    expect(parsed.messages[0]).toEqual({ role: "user", text: "hello 🚀" });

    // Verify fingerprint parity with for..of codePointAt FNV-1a
    const expectedRaw = parsed.messages.map((m) => `${m.role}:${m.text}`).join("\n");
    let hash = 2166136261;
    for (const ch of expectedRaw) {
      hash ^= ch.codePointAt(0) ?? 0;
      hash = Math.imul(hash, 16777619);
    }
    expect(parsed.fingerprint).toBe((hash >>> 0).toString(16).padStart(8, "0"));
    expect(importedPrompt(parsed)).toContain("USER: hello 🚀");
  });

  test("producedLinks avoids duplicate object churn and upgrades opened PR to merged", async () => {
    const { producedLinks } = await importWithDom(
      () => import("../src/agent-session/acpmux/session-info/producedLinks"),
    );
    const rows: AcpmuxRow[] = [
      { id: "r1", kind: "assistant", streaming: true, text: "opened https://github.com/acme/repo/pull/7" } as never,
      { id: "r2", kind: "assistant", streaming: false, text: "opened https://github.com/acme/repo/pull/7" } as never,
      { id: "r3", kind: "assistant", streaming: false, text: "opened https://github.com/acme/repo/pull/7" } as never,
      { id: "r4", kind: "assistant", streaming: false, text: "merged https://github.com/acme/repo/pull/7" } as never,
    ];
    const links = producedLinks(rows, "acme/repo");
    expect(links.length).toBe(1);
    expect(links[0]).toMatchObject({
      kind: "pullRequest",
      repo: "acme/repo",
      number: 7,
      merged: true,
    });
  });

  test("nextStepAsk scans quotes without split and preserves ask extraction and rest trimming", async () => {
    const { answerOf, pickedAnswer, answerPreview, nextStepAsk } = await importWithDom(
      () => import("../src/agent-session/acpmux/conversation/nextStepAsk"),
    );
    const ask = nextStepAsk("Intro paragraph.\n\n[taste] Pick a theme?\n- Light\n- Dark\n\nOutro paragraph.");
    expect(ask?.question).toBe("Pick a theme?");
    expect(ask?.options.map((o) => o.label)).toEqual(["Light", "Dark"]);
    expect(ask?.rest).toBe("Intro paragraph.\n\nOutro paragraph.");

    expect(answerOf("Pick a theme?", "> Claude: Pick a theme?\n\nDark\nPlease")).toBe("Dark\nPlease");
    expect(answerOf("Pick a theme?", "> Other question?\n\nDark")).toBe("> Other question?\n\nDark");
    expect(answerOf("Pick a theme?", "> Pick a theme?\n")).toBe("");
    expect(answerOf("   ", "\n> Foo")).toBe("\n> Foo");
    expect(
      pickedAnswer({ tag: "", question: "Q?", options: [{ label: "Bar" }], rest: "" }, "\n> Foo\n\nBar"),
    ).toBeUndefined();
    expect(answerPreview("> Claude: Pick a theme?\n> Line two\n\nDark")).toEqual({
      question: "Claude: Pick a theme? Line two",
      answer: "Dark",
    });
    expect(answerPreview("> Only quote")).toBeUndefined();
  });
});
