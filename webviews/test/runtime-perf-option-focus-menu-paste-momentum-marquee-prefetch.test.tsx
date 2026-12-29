import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import type { ToolGroup } from "../src/agent-session/acpmux/conversation/toolGroups";
import type { TrayItem } from "../src/agent-session/acpmux/subagents/runningTray";
import type { Plugin } from "@milkdown/kit/prose/state";
import type { SettingsState } from "../src/pages/settings/store";

const scope = globalThis as Record<string, unknown>;

function setupDom() {
  const dom = new JSDOM("<!doctype html><html><body><div id='root'></div></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  const win = dom.window;
  let hidden = false;
  Object.defineProperty(win.document, "hidden", {
    configurable: true,
    get: () => hidden,
  });
  Object.defineProperty(win.document, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });
  Object.defineProperty(win, "matchMedia", {
    configurable: true,
    value: () => ({
      matches: false,
      media: "",
      addEventListener() {},
      removeEventListener() {},
      addListener() {},
      removeListener() {},
    }),
  });
  const pendingRafs = new Set<number>();
  let rafId = 1;
  const fakeRaf = (cb: FrameRequestCallback) => {
    const id = rafId++;
    pendingRafs.add(id);
    void Promise.resolve().then(() => {
      if (pendingRafs.delete(id)) cb(0);
    });
    return id;
  };
  const fakeCancelRaf = (id: number) => {
    pendingRafs.delete(id);
  };
  win.requestAnimationFrame = fakeRaf;
  win.cancelAnimationFrame = fakeCancelRaf;

  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    MouseEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    PointerEvent: win.MouseEvent,
    WheelEvent: win.WheelEvent,
    FocusEvent: win.FocusEvent,
    MutationObserver: win.MutationObserver,
    customElements: win.customElements,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: fakeRaf,
    cancelAnimationFrame: fakeCancelRaf,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as [string, boolean, unknown]);
  Object.assign(scope, replacements);

  const setHidden = (next: boolean) => {
    hidden = next;
    win.document.dispatchEvent(new win.Event("visibilitychange"));
  };
  return { dom, saved, setHidden };
}

describe("Wave 4S parked-tab hibernation", () => {
  test("useOptionHeld detaches window key/pointer listeners and resets held state while hidden", async () => {
    const { dom, saved, setHidden } = setupDom();
    let root: Root | null = null;
    try {
      const { useOptionHeld } = await importWithDom(() => import("../src/agent-session/acpmux/useOptionHeld"));
      root = createRoot(dom.window.document.getElementById("root")!);
      let held = false;
      function Harness() {
        held = useOptionHeld();
        return null;
      }
      await act(async () => {
        root!.render(createElement(Harness));
      });
      expect(held).toBe(false);

      await act(async () => {
        dom.window.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Alt", altKey: true }));
      });
      expect(held).toBe(true);

      // Hide page: listeners detach and held resets to false.
      await act(async () => {
        setHidden(true);
      });
      expect(held).toBe(false);

      // Keydown while hidden is ignored because window listeners are detached.
      await act(async () => {
        dom.window.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Alt", altKey: true }));
      });
      expect(held).toBe(false);

      // Reveal page: listeners re-attach and keydown updates held again.
      await act(async () => {
        setHidden(false);
      });
      await act(async () => {
        dom.window.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Alt", altKey: true }));
      });
      expect(held).toBe(true);
    } finally {
      if (root) {
        await act(async () => {
          root!.unmount();
        });
      }
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("watchFocusVisible detaches focus/modality listeners while hidden and resyncs on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    try {
      const { watchFocusVisible } = await importWithDom(() => import("../src/agent-session/acpmux/focusVisibleMark"));
      dom.window.document.documentElement.setAttribute("data-focus-modality", "keyboard");
      const box = dom.window.document.createElement("div");
      const btn = dom.window.document.createElement("button");
      btn.matches = ((sel: string) => sel.includes("focus")) as typeof btn.matches;
      box.append(btn);
      dom.window.document.body.append(box);
      const seen: boolean[] = [];
      const stop = watchFocusVisible(box, (focused) => seen.push(focused));
      try {
        expect(seen).toEqual([false]);
        setHidden(true);
        btn.focus();
        box.dispatchEvent(new dom.window.FocusEvent("focusin", { bubbles: true }));
        // No change notification while hidden (listeners detached).
        expect(seen).toEqual([false]);

        // Reveal re-attaches listeners and immediately checks focus state.
        setHidden(false);
        expect(seen.at(-1)).toBe(true);
      } finally {
        stop();
      }
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("installMenuPressGuard detaches press listeners and clears swallowing state while hidden", async () => {
    const { dom, saved, setHidden } = setupDom();
    try {
      const { installMenuPressGuard, swallowsPress } = await importWithDom(
        () => import("../src/agent-session/acpmux/menuPressGuard"),
      );
      const doc = dom.window.document;
      doc.body.innerHTML =
        '<div class="acpmux-composer"><button aria-haspopup="menu" aria-expanded="true" aria-controls="m1"></button></div><div id="m1"></div><div id="outside"></div>';
      const outside = doc.getElementById("outside")!;
      const remove = installMenuPressGuard(doc);
      try {
        const down = new dom.window.MouseEvent("pointerdown", { bubbles: true, button: 0 });
        Object.defineProperty(down, "isPrimary", { value: true });
        Object.defineProperty(down, "pointerId", { value: 7 });
        outside.dispatchEvent(down);
        expect(swallowsPress(doc)).toBe(true);

        // Hide clears active swallow state and detaches listeners.
        setHidden(true);
        expect(swallowsPress(doc)).toBe(false);

        const hiddenDown = new dom.window.MouseEvent("pointerdown", { bubbles: true, button: 0 });
        Object.defineProperty(hiddenDown, "isPrimary", { value: true });
        Object.defineProperty(hiddenDown, "pointerId", { value: 8 });
        outside.dispatchEvent(hiddenDown);
        expect(swallowsPress(doc)).toBe(false);

        // Reveal re-attaches listeners.
        setHidden(false);
        const visibleDown = new dom.window.MouseEvent("pointerdown", { bubbles: true, button: 0 });
        Object.defineProperty(visibleDown, "isPrimary", { value: true });
        Object.defineProperty(visibleDown, "pointerId", { value: 9 });
        outside.dispatchEvent(visibleDown);
        expect(swallowsPress(doc)).toBe(true);
      } finally {
        remove();
      }
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("installPasteAnywhere detaches document paste/keydown listeners while hidden and re-attaches on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    try {
      const { installPasteAnywhere } = await importWithDom(
        () => import("../src/agent-session/acpmux/composer/pasteAnywhere"),
      );
      let taken = 0;
      const dispose = installPasteAnywhere(
        () => () => {
          taken += 1;
          return true;
        },
        dom.window.document,
      );
      try {
        setHidden(true);
        dom.window.document.dispatchEvent(
          new dom.window.KeyboardEvent("keydown", { key: "v", code: "KeyV", metaKey: true, bubbles: true }),
        );
        expect(taken).toBe(0);

        setHidden(false);
        dom.window.document.dispatchEvent(
          new dom.window.KeyboardEvent("keydown", { key: "v", code: "KeyV", metaKey: true, bubbles: true }),
        );
        expect(taken).toBe(1);
      } finally {
        dispose();
      }
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("installMomentumHold detaches wheel/scroll listeners and drops hold while hidden", async () => {
    const { dom, saved, setHidden } = setupDom();
    try {
      const { installMomentumHold, holdMomentum } = await importWithDom(
        () => import("../src/agent-session/acpmux/threadMinimap/momentumHold"),
      );
      const scroller = dom.window.document.createElement("div");
      dom.window.document.body.append(scroller);
      let restores = 0;
      const dispose = installMomentumHold(
        scroller,
        () => false,
        () => {
          restores += 1;
        },
      );
      try {
        // Seed wheel activity while visible, then hold momentum.
        scroller.dispatchEvent(new dom.window.WheelEvent("wheel", { bubbles: true, deltaY: 20 }));
        holdMomentum(scroller, () => 0, true);

        // Hide page: clears active hold and detaches listeners.
        setHidden(true);
        scroller.dispatchEvent(new dom.window.Event("scroll"));
        expect(restores).toBe(0);

        // Reveal page: wheel + hold + scroll triggers restore cleanly.
        setHidden(false);
        scroller.dispatchEvent(new dom.window.WheelEvent("wheel", { bubbles: true, deltaY: 20 }));
        holdMomentum(scroller, () => 0, true);
        scroller.dispatchEvent(new dom.window.Event("scroll"));
        expect(restores).toBe(1);
      } finally {
        dispose();
      }
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("attachHoverMarquee cancels animations and detaches listeners while hidden, then re-attaches on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    try {
      const { attachHoverMarquee } = await importWithDom(() => import("../src/ui/hoverMarquee"));
      const target = dom.window.document.createElement("div");
      const label = dom.window.document.createElement("span");
      target.append(label);
      dom.window.document.body.append(target);
      Object.defineProperty(label, "scrollWidth", { configurable: true, value: 300 });
      Object.defineProperty(label, "clientWidth", { configurable: true, value: 100 });
      let started = 0;
      let cancelled = 0;
      label.animate = (() => {
        started += 1;
        return {
          cancel() {
            cancelled += 1;
          },
          onfinish: null,
        } as unknown as Animation;
      }) as typeof label.animate;

      const dispose = attachHoverMarquee(target, () => [label]);
      try {
        target.dispatchEvent(new dom.window.MouseEvent("pointerenter"));
        expect(started).toBe(1);
        expect(label.dataset.marquee).toBe("");

        // Hide page: cancels running marquee animation and detaches listeners.
        setHidden(true);
        expect(cancelled).toBe(1);
        expect(label.dataset.marquee).toBeUndefined();

        // Hover while hidden starts nothing.
        target.dispatchEvent(new dom.window.MouseEvent("pointerenter"));
        expect(started).toBe(1);

        // Reveal re-attaches listeners and hover starts marquee again.
        setHidden(false);
        target.dispatchEvent(new dom.window.MouseEvent("pointerenter"));
        expect(started).toBe(2);
      } finally {
        dispose();
      }
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("pointerSelectPlugin detaches window mouseup/blur listeners and releases selection on hide", async () => {
    const { dom, saved, setHidden } = setupDom();
    try {
      const { isPointerSelecting, markPointerDown, pointerSelectPlugin } = await importWithDom(
        () => import("../src/pages/markdown/pointerSelect"),
      );
      const { EditorState } = await import("@milkdown/kit/prose/state");
      const { Schema } = await import("@milkdown/kit/prose/model");
      const schema = new Schema({
        nodes: { doc: { content: "text*" }, text: {} },
      });
      let plugins: Plugin[] = [];
      const mockCtx = {
        wait: () => Promise.resolve(),
        update: (_key: unknown, fn: (prev: Plugin[]) => Plugin[]) => {
          plugins = fn(plugins);
        },
      };
      const unregister = await pointerSelectPlugin(mockCtx as never)();
      const plugin = plugins[0]!;
      let state = EditorState.create({ schema, plugins: [plugin] });
      const fakeView = {
        dom: dom.window.document.createElement("div"),
        isDestroyed: false,
        get state() {
          return state;
        },
        dispatch(tr: Parameters<typeof state.apply>[0]) {
          state = state.apply(tr);
        },
      };
      dom.window.document.body.append(fakeView.dom);
      const pluginView = plugin.spec.view!(fakeView as never);
      try {
        markPointerDown(fakeView as never);
        expect(isPointerSelecting(state)).toBe(true);

        // Hide page: releases pointer-selecting state and detaches window listeners.
        setHidden(true);
        expect(isPointerSelecting(state)).toBe(false);

        // Mark down while hidden, mouseup on window is ignored because listener detached.
        markPointerDown(fakeView as never);
        dom.window.dispatchEvent(new dom.window.MouseEvent("mouseup"));
        expect(isPointerSelecting(state)).toBe(true);

        // Reveal re-attaches window mouseup listener.
        setHidden(false);
        dom.window.dispatchEvent(new dom.window.MouseEvent("mouseup"));
        expect(isPointerSelecting(state)).toBe(false);
      } finally {
        pluginView.destroy?.();
        if (typeof unregister === "function") await unregister();
      }
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("HoverPrefetch skips arming while hidden, cancels on hide, guards early wake, and unsubscribes on fire", async () => {
    const { dom, saved, setHidden } = setupDom();
    try {
      const { HoverPrefetch } = await importWithDom(() => import("../src/agent-session/acpmux/hoverPrefetch"));
      let now = 1000;
      let nextId = 1;
      const timers = new Map<number, { cb: () => void; ms: number }>();
      const reads: string[] = [];
      const clock = {
        now: () => now,
        setTimeout: (cb: () => void, ms: number) => {
          const id = nextId++;
          timers.set(id, { cb, ms });
          return id;
        },
        clearTimeout: (id: unknown) => {
          timers.delete(id as number);
        },
      };
      const prefetch = new HoverPrefetch((id) => reads.push(id), clock, 100);
      try {
        // Hidden tab never arms a timer.
        setHidden(true);
        prefetch.hover("chat-1");
        expect(timers.size).toBe(0);
        expect(prefetch.waiting).toBeUndefined();

        // Visible tab arms dwell timer, hiding mid-dwell cancels it immediately.
        setHidden(false);
        prefetch.hover("chat-1");
        expect(timers.size).toBe(1);
        expect(prefetch.waiting).toBe("chat-1");

        setHidden(true);
        expect(timers.size).toBe(0);
        expect(prefetch.waiting).toBeUndefined();

        // Visible tab with early timer wake re-arms for remaining delay, then fires and unsubscribes.
        setHidden(false);
        prefetch.hover("chat-2");
        expect(timers.size).toBe(1);
        const [firstId, firstTimer] = [...timers.entries()][0]!;
        timers.delete(firstId);
        now += 40;
        firstTimer.cb();
        expect(reads).toEqual([]);
        expect(timers.size).toBe(1);
        const [secondId, secondTimer] = [...timers.entries()][0]!;
        expect(secondTimer.ms).toBe(60);
        timers.delete(secondId);
        now += 60;
        secondTimer.cb();
        expect(reads).toEqual(["chat-2"]);
        expect(timers.size).toBe(0);
      } finally {
        prefetch.stop();
      }
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);
});

describe("Wave 4S hot-path allocation & ??= equivalence", () => {
  test("turnRowsModel counts thoughts, finds keyCallId, and builds runLinks without intermediate arrays", async () => {
    const { thoughtIds, keyCallId, runLinks } = await import("../src/agent-session/acpmux/conversation/turnRowsModel");
    const groups: ToolGroup[] = [
      {
        type: "item",
        item: { kind: "thought", text: "hmm" },
      },
      {
        type: "group",
        kind: "reads",
        items: [
          { kind: "thought", text: "t2" },
          { kind: "note", text: "n1" },
          { kind: "tool", text: "", tool: { id: "c1", kind: "read", title: "Read", status: "completed" } },
        ],
      },
      {
        type: "group",
        kind: "edits",
        items: [{ kind: "tool", text: "", tool: { id: "c2", kind: "edit", title: "Edit", status: "completed" } }],
      },
    ];
    expect(thoughtIds(groups)).toEqual([0, 1, 2]);
    expect(keyCallId(groups[1]!.type === "group" ? groups[1]!.items : [])).toBe("c1");
    expect(runLinks({ fold: true, from: 0, groups, items: [] }, "row-1")).toEqual({
      inherits: ["group:reads:c1", "group:edits:c2"],
      passesDown: ["group:reads:c1"],
      closedBy: ["group:reads:c1"],
    });
  });

  test("filterPermissionRows returns rows verbatim when nothing drops and filters grouped/individual permissions", async () => {
    const { filterPermissionRows } = await import("../src/agent-session/acpmux/conversation/filterPermissionRows");
    const rows: AcpmuxRow[] = [
      { id: "r1", version: 1, at: 1, kind: "user", text: "hi" },
      { id: "r2", version: 1, at: 2, kind: "permission", permission: { permissionId: "p1", title: "Run" } as never },
      { id: "r3", version: 1, at: 3, kind: "permission", permission: { permissionId: "p2", title: "Edit" } as never },
    ];
    expect(filterPermissionRows(rows, { supported: true, groups: [] }, undefined)).toBe(rows);
    const filtered = filterPermissionRows(
      rows,
      { supported: true, groups: [{ items: [{ permissionId: "p1" }] }] },
      "p2",
    );
    expect(filtered.map((r) => r.id)).toEqual(["r1"]);
  });

  test("hatFacesModel builds running and finished faces in one pass without tuple spreads", async () => {
    const { hatFaces } = await import("../src/agent-session/acpmux/subagents/hatFacesModel");
    const items: TrayItem[] = [
      {
        kind: "session",
        id: "s1",
        session: { sessionId: "s1", title: "Worker A", state: "running", harness: "claude" } as never,
      },
    ];
    const finished: TrayItem[] = [
      {
        kind: "session",
        id: "s1",
        session: { sessionId: "s1", title: "Worker A", state: "completed", harness: "claude" } as never,
      },
      {
        kind: "session",
        id: "s2",
        session: { sessionId: "s2", title: "Worker B", state: "completed", harness: "codex" } as never,
      },
    ];
    const result = hatFaces(((key: string) => key) as never, items, finished, "claude");
    expect(result.map((f) => [f.key, f.state])).toEqual([
      ["s1", "running"],
      ["s2", "done"],
    ]);
  });

  test("agentTones prioritizes pinned then assigned then unassigned in single sorted pass", async () => {
    const { agentTones, pinAgentTone, resetAgentTones } =
      await import("../src/agent-session/acpmux/subagents/agentTones");
    resetAgentTones();
    try {
      pinAgentTone("p-agent", 3);
      const tones = agentTones([
        { id: "new-2", startedAt: 20 },
        { id: "new-1", startedAt: 10 },
        { id: "p-agent", startedAt: 30 },
      ]);
      expect(tones.get("p-agent")).toBe(3);
      expect(new Set(tones.values()).size).toBe(3);
    } finally {
      resetAgentTones();
    }
  });

  test("appearancePresets resolves surface keys, targets, and active preset without flatMap/??=", async () => {
    const { APPEARANCE_PRESETS, activePreset, MATERIAL_KEY, OPACITY_KEY, presetTargets, surfaceOpacityKeys } =
      await import("../src/pages/settings/appearancePresets");
    const keys = surfaceOpacityKeys();
    const rows = new Map<string, { value: unknown; default: unknown; customized: boolean }>();
    rows.set(MATERIAL_KEY, { value: "glass", default: "none", customized: true });
    rows.set(OPACITY_KEY, { value: 0.6, default: 1, customized: true });
    for (const k of keys) rows.set(k, { value: 1, default: 1, customized: false });
    const state = { rows } as unknown as SettingsState;
    expect(activePreset(state)).toBe("glass");
    const targets = presetTargets(state, APPEARANCE_PRESETS[0]!);
    expect(targets.slice(0, 2)).toEqual([
      { kind: "setting", key: MATERIAL_KEY, value: "none", customized: true },
      { kind: "setting", key: OPACITY_KEY, value: 1, customized: true },
    ]);
  });

  test("RailRows resolves pending, held, and indexed keys without intermediate map array", async () => {
    const { tickRows } = await import("../src/agent-session/acpmux/threadMinimap/railRows");
    const { PromptHeads } = await import("../src/agent-session/acpmux/promptHeads");
    const earlier = PromptHeads.of([{ seq: 1, at: 1, text: "first" }]);
    const rows = tickRows([{ id: "user-2", key: "sess#user-2", prompt: "second" }], 2, "sess", earlier);
    expect(rows.keyIndex("sess#pending:1")).toBe(1);
    expect(rows.keyIndex("sess#user-1")).toBe(2);
    expect(rows.keyIndex("sess#user-2")).toBe(3);
    expect(rows.keyIndex("other#user-1")).toBeUndefined();
  });
});
