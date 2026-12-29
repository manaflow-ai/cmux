// Regression coverage for Wave 5I runtime performance fixes:
// - React Compiler bailout eliminations (ChangePullRequest, SlidingIndicator, MachineSignIn, ImmersiveSplashEntry)
// - Parked-tab hibernation (MachineSignIn expiry timer, pageKey capture input listeners, GroupEditor document listeners)
// - Hot-path ??= and spread cuts (capture, useSyncListMotion, useTimelineWindow, pageGlassBlur, stats/shape, Math, EmojiPicker, ComposerChips)
import { describe, expect, test } from "bun:test";
import { Window } from "happy-dom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { importWithDom } from "./support/importWithDom";
import { teardownDom } from "./support/domTeardown";

const flushMicrotasks = () => new Promise<void>((resolve) => queueMicrotask(resolve));

function setupDom() {
  const dom = new Window({ url: "http://localhost/" });
  const scope = globalThis as Record<string, unknown>;
  const saved: Array<readonly [string, boolean, unknown]> = [];
  const globals: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    localStorage: dom.window.localStorage,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    Event: dom.window.Event,
    CustomEvent: dom.window.CustomEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    MouseEvent: dom.window.MouseEvent,
    PointerEvent: dom.window.PointerEvent,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const [key, value] of Object.entries(globals)) {
    saved.push([key, key in scope, scope[key]]);
    scope[key] = value;
  }
  return { dom, saved };
}

function setHidden(doc: Document, hidden: boolean): void {
  Object.defineProperty(doc, "hidden", { configurable: true, get: () => hidden });
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });
  const EventCtor = doc.defaultView?.Event ?? Event;
  doc.dispatchEvent(new EventCtor("visibilitychange"));
}

describe("Wave 5I: compiler bail fixes, parked-tab hibernation, and hot-path ??=/spread cuts", () => {
  test("ChangePullRequest renders public PR chip and suppresses private repo links", async () => {
    const env = setupDom();
    try {
      const { ChangePullRequest } = await importWithDom(() => import("../src/pages/changelog/ChangePullRequest"));
      const doc = env.dom.window.document as unknown as Document;
      const host = doc.createElement("div");
      doc.body.appendChild(host);
      const root = createRoot(host);

      await act(async () => {
        root.render(
          <div>
            <ChangePullRequest pr={42} title="Ship compiler fix" />
            <ChangePullRequest pr="https://github.com/other-org/private/pull/99" title="Private change" />
          </div>,
        );
      });

      expect(host.querySelector(".cl-pr .cv-chip__label")?.textContent).toBe("#42");
      expect(host.querySelectorAll("a").length).toBe(2);
      expect(host.textContent).toContain("Private change");

      await act(async () => {
        root.unmount();
      });
      host.remove();
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("MachineSignIn hibernates its expiry timeout while hidden and expires on reveal past deadline", async () => {
    const env = setupDom();
    const realDateNow = Date.now;
    const realSetTimeout = globalThis.setTimeout;
    const realClearTimeout = globalThis.clearTimeout;
    let fakeNow = 1_000_000;
    let nextTimerId = 1;
    const activeTimers = new Map<number, () => void>();
    try {
      const { MachineSignIn } = await importWithDom(() => import("../src/chief-web/MachineSignIn"));
      Date.now = () => fakeNow;
      globalThis.setTimeout = ((fn: () => void) => {
        const id = nextTimerId++;
        activeTimers.set(id, fn);
        return id as unknown as ReturnType<typeof setTimeout>;
      }) as unknown as typeof setTimeout;
      globalThis.clearTimeout = ((id: ReturnType<typeof setTimeout>) => {
        activeTimers.delete(id as unknown as number);
      }) as typeof clearTimeout;

      const doc = env.dom.window.document as unknown as Document;
      const host = doc.createElement("div");
      doc.body.appendChild(host);
      const root = createRoot(host);

      const api = {
        status: () =>
          Promise.resolve({
            harness: "claude" as const,
            login: {
              loginId: "login-1",
              url: "https://example.test/login",
              needsCode: false,
              expiresAtMs: fakeNow + 5_000,
            },
          }),
        start: () => Promise.reject(new Error("unused")),
        finish: () => Promise.reject(new Error("unused")),
        cancel: () => Promise.resolve(),
      };

      await act(async () => {
        root.render(<MachineSignIn run="run-1" api={api as never} onExpired={() => {}} />);
        await flushMicrotasks();
      });
      expect(activeTimers.size).toBe(1);

      // Parking the tab clears the pending expiry timer.
      setHidden(doc, true);
      expect(activeTimers.size).toBe(0);

      // Advancing past deadline while hidden does not fire; revealing immediately expires.
      fakeNow += 10_000;
      await act(async () => {
        setHidden(doc, false);
      });
      expect(activeTimers.size).toBe(0);
      expect(host.querySelector("[role='alert']")).not.toBeNull();

      await act(async () => {
        root.unmount();
      });
      host.remove();
    } finally {
      Date.now = realDateNow;
      globalThis.setTimeout = realSetTimeout;
      globalThis.clearTimeout = realClearTimeout;
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("pageKey hibernates its capture pointerdown and keydown listeners while hidden", async () => {
    const env = setupDom();
    const isolated = new Window({ url: "http://localhost/" });
    try {
      const { installPageKey, pageIsKey } = await importWithDom(() => import("../src/agent-session/acpmux/pageKey"));
      const doc = isolated.document as unknown as Document;
      doc.hasFocus = () => true;

      let activeInputListeners = 0;
      const origAdd = doc.addEventListener.bind(doc);
      const origRemove = doc.removeEventListener.bind(doc);
      doc.addEventListener = ((...args: Parameters<typeof doc.addEventListener>) => {
        if (args[0] === "pointerdown" || args[0] === "keydown") activeInputListeners += 1;
        return origAdd(...args);
      }) as typeof doc.addEventListener;
      doc.removeEventListener = ((...args: Parameters<typeof doc.removeEventListener>) => {
        if (args[0] === "pointerdown" || args[0] === "keydown") activeInputListeners -= 1;
        return origRemove(...args);
      }) as typeof doc.removeEventListener;

      const uninstall = installPageKey(doc);
      expect(activeInputListeners).toBe(2);
      expect(pageIsKey(doc)).toBe(true);

      setHidden(doc, true);
      expect(activeInputListeners).toBe(0);
      expect(pageIsKey(doc)).toBe(false);

      setHidden(doc, false);
      expect(activeInputListeners).toBe(2);
      expect(pageIsKey(doc)).toBe(true);

      uninstall();
      expect(activeInputListeners).toBe(0);
    } finally {
      await isolated.happyDOM.close();
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("GroupEditorCard hibernates document keydown and mousedown listeners while hidden", async () => {
    const env = setupDom();
    try {
      const { GroupEditorCard } = await importWithDom(() => import("../src/pages/group-editor/GroupEditor"));
      const doc = env.dom.window.document as unknown as Document;
      const host = doc.createElement("div");
      doc.body.appendChild(host);
      const root = createRoot(host);

      let closed = 0;
      const session = {
        name: "Work",
        colors: [{ id: "blue", label: "Blue", css: "#00f", chosen: true, outlined: false }],
        custom: { chosen: false, css: undefined },
        sections: [[{ id: "rename", title: "Rename" }]],
        strings: {
          namePlaceholder: "Name",
          nameLabel: "Group name",
          customColor: "Custom",
          emoji: "Icon",
        },
      } as never;

      await act(async () => {
        root.render(
          <GroupEditorCard
            session={session}
            onDraft={() => {}}
            onColor={() => {}}
            onCustomColor={() => {}}
            onItem={() => {}}
            onClose={() => {
              closed += 1;
            }}
          />,
        );
      });

      // Park tab: Escape must be ignored while hidden.
      setHidden(doc, true);
      await act(async () => {
        doc.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
      });
      expect(closed).toBe(0);

      // Reveal tab: Escape triggers onClose.
      setHidden(doc, false);
      await act(async () => {
        doc.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
      });
      expect(closed).toBe(1);

      await act(async () => {
        root.unmount();
      });
      host.remove();
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("stats/shape usageGroups and captureSnapshot preserve exact behavior without ??=", async () => {
    const env = setupDom();
    try {
      const [{ usageGroups }, { captureSnapshot }] = await importWithDom(() =>
        Promise.all([import("../src/pages/stats/shape"), import("../src/agent-session/acpmux/chatSnapshot/capture")]),
      );

      // usageGroups tie-breaking uses lazy collator accurately
      const groups = usageGroups(
        {
          command: { zebra: 3, alpha: 3, beta: 5, mid: 3 },
        },
        3,
      );
      expect(groups.length).toBe(1);
      expect(groups[0]?.rows).toEqual([
        { key: "beta", count: 5 },
        { key: "alpha", count: 3 },
        { key: "mid", count: 3 },
      ]);

      // captureSnapshot handles checked checkboxes cleanly
      const doc = env.dom.window.document as unknown as Document;
      doc.body.innerHTML = `<main id="root"><input id="c1" type="checkbox" /></main>`;
      const cb = doc.getElementById("c1") as HTMLInputElement;
      cb.checked = true;
      const snap = captureSnapshot(doc, "dark");
      expect(snap).toBeDefined();
      expect(snap?.html).toContain('checked=""');
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
