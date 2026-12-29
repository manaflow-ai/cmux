import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

type TimerRecord = { id: number; delay: number; cleared: boolean; fn: () => void };

function setupDom(html = '<!doctype html><html><body><div id="root"></div></body></html>') {
  const dom = new JSDOM(html, { url: "https://cmux.test/" });
  const { window } = dom;
  const scope = globalThis as Record<string, unknown>;
  const globals: Record<string, unknown> = {
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    HTMLDivElement: window.HTMLDivElement,
    HTMLButtonElement: window.HTMLButtonElement,
    HTMLInputElement: window.HTMLInputElement,
    HTMLTextAreaElement: window.HTMLTextAreaElement,
    Element: window.Element,
    Node: window.Node,
    Event: window.Event,
    CustomEvent: window.CustomEvent,
    MouseEvent: window.MouseEvent,
    KeyboardEvent: window.KeyboardEvent,
    FocusEvent: window.FocusEvent,
    MutationObserver: window.MutationObserver,
    requestAnimationFrame: (cb: FrameRequestCallback) => {
      void Promise.resolve().then(() => cb(performance.now()));
      return 1;
    },
    cancelAnimationFrame: () => {},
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
  Object.defineProperty(doc, "hidden", { configurable: true, get: () => hidden });
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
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
    setHidden(next: boolean) {
      hidden = next;
      doc.dispatchEvent(new doc.defaultView!.Event("visibilitychange"));
    },
    counts: () => ({ added, removed }),
  };
}

function installFakeTimers(win?: Pick<Window, "setTimeout" | "clearTimeout">) {
  let now = 50_000;
  let nextId = 1;
  const records: TimerRecord[] = [];
  const origSet = globalThis.setTimeout;
  const origClear = globalThis.clearTimeout;
  const origDateNow = Date.now;
  const origWinSet = win?.setTimeout;
  const origWinClear = win?.clearTimeout;

  const setFn = ((fn: (...args: unknown[]) => void, delay = 0) => {
    const rec: TimerRecord = { id: nextId++, delay: Number(delay), cleared: false, fn: () => fn() };
    records.push(rec);
    return rec.id;
  }) as unknown as typeof setTimeout;
  const clearFn = ((id: number) => {
    const rec = records.find((r) => r.id === id);
    if (rec) rec.cleared = true;
  }) as unknown as typeof clearTimeout;

  globalThis.setTimeout = setFn;
  globalThis.clearTimeout = clearFn;
  Date.now = () => now;
  if (win) {
    (win as unknown as Record<string, unknown>).setTimeout = setFn;
    (win as unknown as Record<string, unknown>).clearTimeout = clearFn;
  }

  return {
    records,
    active: () => records.filter((r) => !r.cleared),
    now: () => now,
    advance(ms: number) {
      now += ms;
    },
    fireLast() {
      const active = records.filter((r) => !r.cleared);
      const last = active[active.length - 1];
      if (!last) return;
      last.cleared = true;
      last.fn();
    },
    restore() {
      globalThis.setTimeout = origSet;
      globalThis.clearTimeout = origClear;
      Date.now = origDateNow;
      if (win) {
        (win as unknown as Record<string, unknown>).setTimeout = origWinSet;
        (win as unknown as Record<string, unknown>).clearTimeout = origWinClear;
      }
    },
  };
}

describe("Wave 4Q: parked-tab hibernation & hot-path allocation cuts", () => {
  test("attention hibernates idle timer and detaches all 7 window listeners while hidden", async () => {
    const { dom, saved } = setupDom();
    const vis = installVisibilityStub(dom.window.document);
    let listenerDelta = 0;
    const origWinAdd = dom.window.addEventListener.bind(dom.window);
    const origWinRemove = dom.window.removeEventListener.bind(dom.window);
    dom.window.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      listenerDelta += 1;
      return origWinAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof dom.window.addEventListener;
    dom.window.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      listenerDelta -= 1;
      return origWinRemove(type, fn, opts as AddEventListenerOptions);
    }) as typeof dom.window.removeEventListener;

    const { createAttention } = await importWithDom(() => import("../src/agent-session/acpmux/attention"));
    const timers = installFakeTimers(dom.window);
    try {
      const attention = createAttention(dom.window, 1_000, timers.now);
      let changes = 0;
      const unsub = attention.subscribe(() => {
        changes += 1;
      });
      expect(listenerDelta).toBe(7);
      expect(timers.active().length).toBe(1);
      expect(timers.active()[0]!.delay).toBe(1_000);
      expect(attention.present()).toBe(true);

      // Hide tab: clears idle timer AND detaches all 7 input/focus/blur listeners.
      vis.setHidden(true);
      expect(timers.active().length).toBe(0);
      expect(listenerDelta).toBe(0);

      // Partial elapsed time -> reveal re-attaches listeners and re-arms remaining 600ms.
      timers.advance(400);
      vis.setHidden(false);
      expect(listenerDelta).toBe(7);
      expect(attention.present()).toBe(true);
      expect(timers.active().length).toBe(1);
      expect(timers.active()[0]!.delay).toBe(600);

      // Hide past deadline -> reveal catches up away state immediately with 0 active timers.
      vis.setHidden(true);
      timers.advance(700);
      vis.setHidden(false);
      expect(attention.present()).toBe(false);
      expect(changes).toBe(1);
      expect(timers.active().length).toBe(0);

      unsub();
      expect(listenerDelta).toBe(0);
      expect(vis.counts().added).toBe(vis.counts().removed);
    } finally {
      timers.restore();
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("DropOverlay hibernates landing fallback timer, enforces early-wake guard, and unsubscribes on completion", async () => {
    const { dom, saved } = setupDom();
    const vis = installVisibilityStub(dom.window.document);
    const { DropOverlay } = await importWithDom(() => import("../src/agent-session/acpmux/composer/DropOverlay"));
    const timers = installFakeTimers(dom.window);
    const style = dom.window.document.createElement("style");
    style.textContent =
      ".acpmux-drop-overlay[data-phase=landing] .acpmux-drop-sheet{animation-name:acpmux-drop-land;animation-duration:250ms}";
    dom.window.document.head.appendChild(style);
    const root = createRoot(dom.window.document.getElementById("root")!);
    try {
      let landed = 0;
      await act(async () => {
        root.render(
          <DropOverlay
            state={{ phase: "landing", summary: { count: 1, kind: "files", refused: false } }}
            onLanded={() => {
              landed += 1;
            }}
          />,
        );
      });
      expect(landed).toBe(0);
      expect(timers.active().length).toBe(1);
      const initialDelay = timers.active()[0]!.delay;
      expect(initialDelay).toBeGreaterThan(0);

      // Early timer wake before deadline re-arms remaining delay instead of completing early.
      timers.advance(50);
      await act(async () => {
        timers.fireLast();
      });
      expect(landed).toBe(0);
      expect(timers.active().length).toBe(1);
      expect(timers.active()[0]!.delay).toBe(initialDelay - 50);

      // Hide parks the fallback timer.
      await act(async () => {
        vis.setHidden(true);
      });
      expect(timers.active().length).toBe(0);

      // Advance past deadline and reveal: finishes immediately and unsubscribes visibility listener.
      timers.advance(initialDelay + 100);
      await act(async () => {
        vis.setHidden(false);
      });
      expect(landed).toBe(1);
      expect(timers.active().length).toBe(0);
      expect(vis.counts().added).toBe(vis.counts().removed);
    } finally {
      await act(async () => {
        root.unmount();
      });
      timers.restore();
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("SendMenu cancels active long-press timer immediately when tab hides and cleans up visibility subscription", async () => {
    const { dom, saved } = setupDom();
    const vis = installVisibilityStub(dom.window.document);
    const { LONG_PRESS_MS, SendMenu } = await importWithDom(
      () => import("../src/agent-session/acpmux/composer/SendMenu"),
    );
    const timers = installFakeTimers(dom.window);
    const root = createRoot(dom.window.document.getElementById("root")!);
    try {
      let contextMenus = 0;
      await act(async () => {
        root.render(
          <SendMenu choices={["send"]} onChoose={() => {}}>
            <button
              type="button"
              id="send-btn"
              onContextMenu={() => {
                contextMenus += 1;
              }}
            >
              Send
            </button>
          </SendMenu>,
        );
      });
      const btn = dom.window.document.getElementById("send-btn")!;
      await act(async () => {
        btn.dispatchEvent(new dom.window.MouseEvent("pointerdown", { bubbles: true, button: 0 }));
      });
      expect(timers.active().length).toBe(1);
      expect(timers.active()[0]!.delay).toBe(LONG_PRESS_MS);

      // Hiding mid-press cancels the gesture immediately so no parked contextmenu fires.
      await act(async () => {
        vis.setHidden(true);
      });
      expect(timers.active().length).toBe(0);
      expect(contextMenus).toBe(0);
      expect(vis.counts().added).toBe(vis.counts().removed);

      // Revealing does not resurrect the abandoned long-press.
      timers.advance(LONG_PRESS_MS + 100);
      await act(async () => {
        vis.setHidden(false);
      });
      expect(timers.active().length).toBe(0);
      expect(contextMenus).toBe(0);
    } finally {
      await act(async () => {
        root.unmount();
      });
      timers.restore();
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("useSessionHover hibernates close grace timer, enforces early-wake guard, and unsubscribes on completion", async () => {
    const { dom, saved } = setupDom();
    const vis = installVisibilityStub(dom.window.document);
    const { SessionHoverContext } = await importWithDom(
      () => import("../src/agent-session/acpmux/started/sessionHoverCardModel"),
    );
    const { useSessionHover } = await importWithDom(
      () => import("../src/agent-session/acpmux/started/useSessionHover"),
    );
    const timers = installFakeTimers(dom.window);
    const root = createRoot(dom.window.document.getElementById("root")!);
    try {
      const store = {
        get: (id: string) =>
          id === "s1" ? { sessionId: "s1", title: "Session 1", status: "idle" as const } : undefined,
        subscribe: () => () => {},
      };
      let triggerRef: ReturnType<typeof useSessionHover>["trigger"] | undefined;
      function Probe() {
        const { trigger, card } = useSessionHover("s1");
        triggerRef = trigger;
        return (
          <div>
            <button type="button" id="ref-btn" {...trigger}>
              Ref
            </button>
            {card}
          </div>
        );
      }
      await act(async () => {
        root.render(
          <SessionHoverContext.Provider value={{ store: store as never, open: () => {} }}>
            <Probe />
          </SessionHoverContext.Provider>,
        );
      });

      await act(async () => {
        triggerRef?.onPointerLeave?.();
      });
      expect(timers.active().length).toBe(1);
      const grace = timers.active()[0]!.delay;

      // Early wake re-arms remaining grace.
      timers.advance(20);
      await act(async () => {
        timers.fireLast();
      });
      expect(timers.active().length).toBe(1);
      expect(timers.active()[0]!.delay).toBe(grace - 20);

      // Hide clears the leave timer.
      await act(async () => {
        vis.setHidden(true);
      });
      expect(timers.active().length).toBe(0);

      // Advance past grace and reveal: finishes and unsubscribes immediately.
      timers.advance(grace + 50);
      await act(async () => {
        vis.setHidden(false);
      });
      expect(timers.active().length).toBe(0);
      expect(vis.counts().added).toBe(vis.counts().removed);
    } finally {
      await act(async () => {
        root.unmount();
      });
      timers.restore();
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("paneTheme hibernates head MutationObserver while hidden and restores last-element order on reveal", async () => {
    const { dom, saved } = setupDom();
    const vis = installVisibilityStub(dom.window.document);
    const { applyPaneThemeCSS } = await importWithDom(() => import("../src/agent-session/acpmux/paneTheme"));
    try {
      applyPaneThemeCSS(":root { --accent: red; }");
      const userTheme = dom.window.document.getElementById("acpmux-user-theme")!;
      expect(dom.window.document.head.lastElementChild).toBe(userTheme);

      // Hide tab: MutationObserver disconnects, so a stylesheet appended while hidden does not trigger work.
      vis.setHidden(true);
      const lateSheet = dom.window.document.createElement("style");
      lateSheet.textContent = ".chunk { color: blue; }";
      dom.window.document.head.appendChild(lateSheet);
      await Promise.resolve();
      expect(dom.window.document.head.lastElementChild).toBe(lateSheet);

      // Reveal tab: user theme is immediately restored to last in <head> and observer re-attaches.
      vis.setHidden(false);
      expect(dom.window.document.head.lastElementChild).toBe(userTheme);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("watchEditorKeySequences and settings installKeyboard hibernate listeners and timers while hidden", async () => {
    const { dom, saved } = setupDom();
    const vis = installVisibilityStub(dom.window.document);
    const { watchEditorKeySequences } = await importWithDom(() => import("../src/pages/editor/keySequences"));
    const { installKeyboard } = await importWithDom(() => import("../src/pages/settings/keyboard"));
    const { configureKeyStyle, KEY_STYLE_KEY } = await importWithDom(() => import("../src/ui/keyStyle"));
    const timers = installFakeTimers(dom.window);
    try {
      // 1. Monaco keySequences
      const editorEl = dom.window.document.createElement("div");
      dom.window.document.body.append(editorEl);
      let chord = true;
      const seen: boolean[] = [];
      const watcher = watchEditorKeySequences(
        editorEl,
        () => chord,
        (pending) => seen.push(pending),
      );
      editorEl.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "k", metaKey: true, bubbles: true }));
      expect(timers.active().length).toBe(1);

      // Hide clears pending timer and detaches listeners.
      vis.setHidden(true);
      expect(timers.active().length).toBe(0);
      // Reveal catches up deferred chord check.
      vis.setHidden(false);
      expect(seen).toEqual([true]);
      watcher.dispose();
      expect(seen).toEqual([true, false]);

      // 2. Settings keyboard chord timer + listener hibernation + dispose cleanup
      configureKeyStyle({ [KEY_STYLE_KEY]: "vim" });
      const settingsRoot = dom.window.document.createElement("div");
      settingsRoot.innerHTML = '<div class="content"><div data-row-key="a" tabindex="0"></div></div>';
      dom.window.document.body.append(settingsRoot);
      const row = settingsRoot.querySelector<HTMLElement>("[data-row-key]")!;
      const stopKb = installKeyboard(settingsRoot, {
        back: () => {},
        forward: () => {},
        reveal: () => {},
        reset: () => {},
      });
      row.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "g", bubbles: true }));
      expect(timers.active().length).toBe(1);
      vis.setHidden(true);
      expect(timers.active().length).toBe(0);
      timers.advance(2_000);
      vis.setHidden(false);
      expect(timers.active().length).toBe(0);
      stopKb();
      expect(vis.counts().added).toBe(vis.counts().removed);
    } finally {
      configureKeyStyle({});
      timers.restore();
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("FontPicker hibernates hover preview dwell timer while hidden and catches up on reveal", async () => {
    const { dom, saved } = setupDom();
    const vis = installVisibilityStub(dom.window.document);
    const { FontPicker } = await importWithDom(() => import("../src/pages/settings/components/FontPicker"));
    const { DWELL_MS } = await importWithDom(() => import("../src/pages/settings/components/ThemePicker"));
    const timers = installFakeTimers(dom.window);
    const root = createRoot(dom.window.document.getElementById("root")!);
    try {
      const previews: (string | null)[] = [];
      await act(async () => {
        root.render(
          <FontPicker
            value={null}
            names={["JetBrains Mono", "Fira Code"]}
            recent={[]}
            labelId="font-lbl"
            disabled={false}
            title="Font"
            defaultLabel="Default"
            onPick={() => {}}
            onPreview={(name) => previews.push(name)}
          />,
        );
      });
      const btn = dom.window.document.querySelector<HTMLButtonElement>("[data-font-picker]")!;
      await act(async () => {
        btn.click();
      });
      const option = dom.window.document.querySelector<HTMLElement>('[data-font-option="Fira Code"]');
      expect(option).not.toBeNull();
      const row = option!.closest<HTMLElement>('[role="option"]') ?? option!;
      await act(async () => {
        row.dispatchEvent(new dom.window.MouseEvent("pointermove", { bubbles: true, clientX: 10, clientY: 10 }));
        row.dispatchEvent(new dom.window.MouseEvent("mousemove", { bubbles: true, clientX: 10, clientY: 10 }));
        row.dispatchEvent(new dom.window.MouseEvent("pointermove", { bubbles: true, clientX: 24, clientY: 24 }));
        row.dispatchEvent(new dom.window.MouseEvent("mousemove", { bubbles: true, clientX: 24, clientY: 24 }));
      });
      const dwellTimers = timers.active().filter((t) => t.delay === DWELL_MS);
      expect(dwellTimers.length).toBe(1);
      await act(async () => {
        vis.setHidden(true);
      });
      expect(timers.active().filter((t) => t.delay > 0).length).toBe(0);
      timers.advance(DWELL_MS + 20);
      await act(async () => {
        vis.setHidden(false);
      });
      expect(previews).toContain("Fira Code");
      expect(timers.active().filter((t) => t.delay > 0).length).toBe(0);
      await act(async () => {
        root.unmount();
      });
      expect(vis.counts().added).toBe(vis.counts().removed);
    } finally {
      await act(async () => {
        root.unmount();
      });
      timers.restore();
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("hot-path allocation cuts preserve exact outputs across goal, unsentPrompts, cloudPickerEntries, review, subagentPanes, and actions", async () => {
    const goal = await import("../src/agent-session/acpmux/goal");
    const unsent = await import("../src/agent-session/acpmux/unsentPrompts");
    const cloudPicker = await import("../src/agent-session/acpmux/cloudPickerEntries");
    const review = await import("../src/agent-session/acpmux/handoff/review");
    const subagentPanes = await import("../src/agent-session/acpmux/subagents/subagentPanes");
    const actions = await import("../src/actions");

    // goal.ts
    const parsedGoal = goal.taskGoal({
      kind: "loop",
      objective: "<<autonomous-loop-dynamic>>",
      status: "active",
      provider: "claude",
      createdAt: 1_700_000_000,
      timeUsedSeconds: 12,
      steps: ["step 1", { content: "step 2", status: "done" }, { label: "  " }],
      reason: "poll CI",
      schedule: "every 5m",
      nextRunAt: 1_700_000_300_000,
    });
    expect(parsedGoal).toEqual({
      kind: "loop",
      objective: "",
      status: "active",
      provider: "claude",
      startedAt: 1_700_000_000_000,
      elapsedMs: 12_000,
      steps: [{ label: "step 1" }, { label: "step 2", status: "done" }],
      autonomous: true,
      reason: "poll CI",
      nextRunAt: 1_700_000_300_000,
      schedule: "every 5m",
    });

    // unsentPrompts.ts
    const prompts = unsent.parseUnsentPrompts({
      prompts: [
        {
          promptId: "p1",
          input: "hello",
          at: 123,
          queued: true,
          attachments: [{ id: "a1", kind: "file", name: "x.ts" }, { bad: true }],
          failure: { hop: "connection", code: "native.timed_out", failedAt: 124 },
        },
        { promptId: "", input: "skip", at: 1 },
      ],
    });
    expect(prompts.length).toBe(1);
    expect(prompts[0]!.attachments.length).toBe(1);
    expect(prompts[0]!.queued).toBe(true);
    expect(prompts[0]!.failure).toEqual({ hop: "connection", code: "native.timed_out", failedAt: 124 });

    // cloudPickerEntries.ts
    const catalog = [
      { id: "claude", label: "Claude", notInstalled: true },
      { id: "claude-local", label: "Claude Local", icon: "claude" },
      { id: "folder-a", label: "Folder", folder: true },
      { id: "custom-agent", label: "Custom" },
    ] as unknown as Parameters<typeof cloudPicker.cloudPickerEntries>[0];
    const picked = cloudPicker.cloudPickerEntries(catalog);
    expect(picked.map((e) => e.id)).toEqual(["claude"]);
    expect((picked[0] as { pickable?: boolean; notInstalled?: boolean }).pickable).toBe(true);
    expect((picked[0] as { notInstalled?: boolean }).notInstalled).toBeUndefined();
    const served = cloudPicker.cloudServedEntries(catalog, { servedHarnesses: [], pendingHarnesses: [] } as never);
    expect(served.map((e) => e.id)).toEqual(["claude", "custom-agent"]);

    // handoff/review.ts
    const handoff = review.reviewedContinuation("summary context", "  ckpt-1  ", true, "  mem-a \r\n\n mem-b\nmem-a ");
    expect(handoff.checkpoint.reference).toBe("ckpt-1");
    expect(handoff.approvedMemoryReferences).toEqual(["mem-a", "mem-b"]);

    // subagentPanes.ts
    expect(
      subagentPanes.subagentTabTitle({ id: "sub-1", name: "sub-1", task: "\n  \nFirst task line\nSecond" }, "Subagent"),
    ).toBe("First task line");
    expect(subagentPanes.subagentTabTitle({ id: "sub-1", name: "Scout", task: "Ignored" }, "Subagent")).toBe("Scout");

    // actions.ts
    const cmd = actions.buildGitApplyCommand("diff --git a/x b/x\n+hello", () => "ABC123");
    expect(cmd).toBe("git apply <<'CMUX_DIFF_PATCH_ABC123'\ndiff --git a/x b/x\n+hello\nCMUX_DIFF_PATCH_ABC123");
    expect(() => actions.buildGitApplyCommand("bad\u0007bell")).toThrow("Patch contains control characters");
  });
});
