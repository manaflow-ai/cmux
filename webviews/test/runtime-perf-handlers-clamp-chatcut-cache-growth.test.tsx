import { afterEach, describe, expect, test } from "bun:test";
import type { AnyRouter } from "@tanstack/react-router";
import { JSDOM } from "jsdom";
import { act, useRef } from "react";
import { createRoot } from "react-dom/client";
import { renderToStaticMarkup } from "react-dom/server";
import type { SchemaRow } from "../src/pages/settings/schema";
import type { SettingsStore } from "../src/pages/settings/store";
import { importWithDom } from "./support/importWithDom";

const [
  { useStableHandlers, usePropChurn },
  { chatCut, useChatCut, CHAT_CUT },
  { applyPaneThemeCSS },
  { readBootChromeCache, writeBootChromeCache, NEW_TAB_BOOT_CHROME_KEY },
  { rememberRecentFolders, rememberedRecentFolders, resetRecentProjectForTests },
  { readCachedMachines, writeCachedMachines },
  { SettingsContext },
  { ChoiceOrNumberEditor },
  { defineTunable, readTunes, tunableValue, validateTunables, writeTunes },
  { growthTranslate, shiftTranslate },
] = await importWithDom(() =>
  Promise.all([
    import("../src/agent-session/acpmux/stableHandlers"),
    import("../src/agent-session/acpmux/session-info/chatCut"),
    import("../src/agent-session/acpmux/paneTheme"),
    import("../src/agent-session/acpmux/newtab/bootChromeCache"),
    import("../src/agent-session/acpmux/newtab/recentProject"),
    import("../src/pages/cloud/machineCache"),
    import("../src/pages/settings/context"),
    import("../src/pages/settings/editors/ChoiceOrNumberEditor"),
    import("../src/experiments/tunable"),
    import("../src/agent-session/acpmux/composer/fieldGrowthEvent"),
  ]),
);

function withGlobals(overrides: Record<string, unknown>, run: () => Promise<void> | void): Promise<void> {
  const scope = globalThis as Record<string, unknown>;
  const prior = new Map<string, { existed: boolean; value: unknown }>();
  for (const key of Object.keys(overrides)) {
    prior.set(key, { existed: key in scope, value: scope[key] });
    scope[key] = overrides[key];
  }
  const restore = () => {
    for (const [key, entry] of prior) {
      if (entry.existed) scope[key] = entry.value;
      else delete scope[key];
    }
  };
  return Promise.resolve().then(run).finally(restore);
}

let activeDom: JSDOM | null = null;
afterEach(() => {
  resetRecentProjectForTests();
  activeDom?.window.close();
  activeDom = null;
});

function makeDom() {
  const dom = new JSDOM("<!doctype html><html><body><div id='root'></div></body></html>", { url: "http://localhost/" });
  activeDom = dom;
  return dom;
}

describe("stableHandlers, chatCut, and paneTheme runtime perf", () => {
  test("useStableHandlers stabilizes on* handlers and usePropChurn counts nested member changes without Set/Object.keys", async () => {
    const dom = makeDom();
    await withGlobals({ window: dom.window, document: dom.window.document }, async () => {
      const counts: string[] = [];
      const seenHandlers: Array<() => string> = [];

      function Harness({ value, fn }: { value: { a: number; b?: number }; fn: () => string }) {
        const stable = useStableHandlers({ onClick: fn, value });
        usePropChurn("box", { value }, true, (key) => counts.push(key));
        seenHandlers.push(stable.onClick);
        return <div />;
      }

      const container = dom.window.document.getElementById("root")!;
      const root = createRoot(container);
      await act(async () => {
        root.render(<Harness value={{ a: 1 }} fn={() => "first"} />);
      });
      await act(async () => {
        root.render(<Harness value={{ a: 2, b: 3 }} fn={() => "second"} />);
      });
      expect(seenHandlers[0]).toBe(seenHandlers[1]);
      expect(seenHandlers[0]!()).toBe("second");
      expect(counts).toEqual(["box.prop:value", "box.prop:value.a", "box.prop:value.b"]);
      await act(async () => {
        root.unmount();
      });
    });
  });

  test("useChatCut parks MutationObserver and defers measurement while page is hidden, catching up on reveal", async () => {
    const dom = makeDom();
    const doc = dom.window.document;
    let hidden = true;
    Object.defineProperty(doc, "visibilityState", { configurable: true, get: () => (hidden ? "hidden" : "visible") });
    Object.defineProperty(doc, "hidden", { configurable: true, get: () => hidden });

    let observeCalls = 0;
    let disconnectCalls = 0;
    class StubMutationObserver {
      observe() {
        observeCalls += 1;
      }
      disconnect() {
        disconnectCalls += 1;
      }
    }

    await withGlobals({ window: dom.window, document: doc, MutationObserver: StubMutationObserver }, async () => {
      expect(
        chatCut({ left: 0, top: 0, right: 500, bottom: 400 }, { left: 300, top: 20, right: 480, bottom: 200 }),
      ).toContain("polygon(evenodd");

      let rectReads = 0;
      function Harness() {
        const panelRef = useRef<HTMLDivElement>(null);
        useChatCut(panelRef, true, "v1");
        return (
          <div className="acpmux-shell">
            <div className="acpmux-main">
              <div className="acpmux-scroll" />
            </div>
            <div ref={panelRef} className="panel" />
          </div>
        );
      }

      const container = doc.getElementById("root")!;
      const root = createRoot(container);
      await act(async () => {
        root.render(<Harness />);
      });
      const shell = container.querySelector<HTMLElement>(".acpmux-shell")!;
      const scroller = container.querySelector<HTMLElement>(".acpmux-scroll")!;
      const panel = container.querySelector<HTMLElement>(".panel")!;
      scroller.getBoundingClientRect = () => {
        rectReads += 1;
        return { left: 0, top: 0, right: 500, bottom: 400, width: 500, height: 400, x: 0, y: 0, toJSON: () => ({}) };
      };
      panel.getBoundingClientRect = () => ({
        left: 300,
        top: 20,
        right: 480,
        bottom: 200,
        width: 180,
        height: 180,
        x: 300,
        y: 20,
        toJSON: () => ({}),
      });

      // Hidden on mount -> observer not attached and no cut written yet
      expect(observeCalls).toBe(0);
      expect(shell.style.getPropertyValue(CHAT_CUT)).toBe("");

      // Reveal -> attaches observer and catches up with one measure
      await act(async () => {
        hidden = false;
        doc.dispatchEvent(new dom.window.Event("visibilitychange"));
      });
      expect(observeCalls).toBe(1);
      expect(rectReads).toBe(1);
      expect(shell.style.getPropertyValue(CHAT_CUT)).toContain("polygon(evenodd");

      // Hide -> disconnects observer
      await act(async () => {
        hidden = true;
        doc.dispatchEvent(new dom.window.Event("visibilitychange"));
      });
      expect(disconnectCalls).toBeGreaterThanOrEqual(1);

      await act(async () => {
        root.unmount();
      });
    });
  });

  test("applyPaneThemeCSS skips redundant style textContent writes when stylesheet is unchanged", async () => {
    const dom = makeDom();
    await withGlobals({ window: dom.window, document: dom.window.document }, () => {
      applyPaneThemeCSS(":root { --x: 1; }");
      const style = dom.window.document.getElementById("acpmux-user-theme")!;
      let writes = 0;
      const desc = Object.getOwnPropertyDescriptor(dom.window.Node.prototype, "textContent")!;
      Object.defineProperty(style, "textContent", {
        configurable: true,
        get: () => desc.get!.call(style),
        set: (val: string) => {
          writes += 1;
          desc.set!.call(style, val);
        },
      });
      applyPaneThemeCSS(":root { --x: 1; }");
      expect(writes).toBe(0);
      applyPaneThemeCSS(":root { --x: 2; }");
      expect(writes).toBe(1);
    });
  });
});

describe("storage caches, ChoiceOrNumberEditor, tunable, and fieldGrowthEvent", () => {
  test("bootChromeCache caches parsed JSON per Storage and reads getItem once on write", () => {
    const map = new Map<string, string>();
    let gets = 0;
    let sets = 0;
    const storage: Storage = {
      get length() {
        return map.size;
      },
      clear: () => map.clear(),
      key: (i) => [...map.keys()][i] ?? null,
      removeItem: (k) => void map.delete(k),
      getItem: (k) => {
        gets += 1;
        return map.get(k) ?? null;
      },
      setItem: (k, v) => {
        sets += 1;
        map.set(k, v);
      },
    };
    const fakeWin = { localStorage: storage } as unknown as Window;

    writeBootChromeCache({ placeholder: "Ask...", modelLabels: { m1: "Model 1" } }, fakeWin);
    expect(gets).toBe(1);
    expect(sets).toBe(1);
    expect(map.has(NEW_TAB_BOOT_CHROME_KEY)).toBe(true);

    // Identical write skips setItem and only reads getItem once
    writeBootChromeCache({ placeholder: "Ask..." }, fakeWin);
    expect(gets).toBe(2);
    expect(sets).toBe(1);

    const read1 = readBootChromeCache(fakeWin);
    read1.modelLabels!.m1 = "mutated";
    const read2 = readBootChromeCache(fakeWin);
    expect(read2.modelLabels?.m1).toBe("Model 1");
  });

  test("recentProject skips redundant serialization and setItem when top folders stay identical", async () => {
    const map = new Map<string, string>();
    let sets = 0;
    const storage: Storage = {
      get length() {
        return map.size;
      },
      clear: () => map.clear(),
      key: (i) => [...map.keys()][i] ?? null,
      removeItem: (k) => void map.delete(k),
      getItem: (k) => map.get(k) ?? null,
      setItem: (k, v) => {
        sets += 1;
        map.set(k, v);
      },
    };
    await withGlobals({ localStorage: storage }, () => {
      const s1 = [{ id: "a", cwd: "/Users/me/proj", updatedAt: 100 }] as never;
      const s2 = [{ id: "a", cwd: "/Users/me/proj", updatedAt: 200 }] as never;
      rememberRecentFolders({ origin: "local", sessions: s1 });
      expect(sets).toBe(1);
      rememberRecentFolders({ origin: "local", sessions: s2 });
      expect(sets).toBe(1);
      expect(rememberedRecentFolders()).toEqual(["/Users/me/proj"]);
    });
  });

  test("machineCache caches parsed machines and returns fresh array slices", () => {
    const map = new Map<string, string>();
    const storage = {
      getItem: (k: string) => map.get(k) ?? null,
      setItem: (k: string, v: string) => void map.set(k, v),
      removeItem: (k: string) => void map.delete(k),
    };
    writeCachedMachines(storage, {
      team: "team-1",
      machines: [{ id: "vm-1" } as never],
      revision: 3,
    });
    const first = readCachedMachines(storage)!;
    first.machines.push({ id: "mutated" } as never);
    const second = readCachedMachines(storage)!;
    expect(second.machines.length).toBe(1);
    expect(second.revision).toBe(3);
  });

  test("ChoiceOrNumberEditor builds sorted presets without extra sorts and ignores prototype units", () => {
    const row: SchemaRow = {
      key: "browser.freezeHiddenTabs",
      path: ["browser", "freezeHiddenTabs"],
      section: "browser",
      group: { text: "Tabs", key: null },
      title: { text: "Freeze", key: null },
      help: null,
      summary: null,
      kind: "choice_or_number",
      default: 45,
      default_label: null,
      range: { min: 10, max: 300, step: 1, unit: "seconds", placeholder: 30 },
      choices: [{ value: "off", title: { text: "Off", key: null } }],
      keywords: [],
      agent_settable: false,
      kept_on_reset_all: false,
      consumers: ["cmux-next"],
      page_hidden: false,
      validation: "",
      accepts: [],
      refuses: [],
    };
    const html = renderToStaticMarkup(
      <SettingsContext.Provider value={{ store: {} as SettingsStore, router: {} as AnyRouter }}>
        <ChoiceOrNumberEditor row={row} value={45} disabled={false} labelId="lbl" />
      </SettingsContext.Provider>,
    );
    expect(html.indexOf("__num__:30")).toBeGreaterThan(-1);
    expect(html.indexOf("__num__:45")).toBeGreaterThan(html.indexOf("__num__:30"));
    expect(html.indexOf("__num__:60")).toBeGreaterThan(html.indexOf("__num__:45"));
  });

  test("tunableValue guards prototype lookups and readTunes/writeTunes round-trip cleanly", () => {
    const curve = defineTunable({
      id: "demo-curve",
      title: "Demo",
      description: "Test curve",
      kind: "cubic-bezier",
      defaultValue: [0.2, 0, 0, 1],
      presets: { smooth: [0.4, 0, 0.2, 1] },
    });
    expect(validateTunables([curve])).toEqual([]);
    expect(tunableValue(curve, { overrides: {}, stored: {} })).toEqual([0.2, 0, 0, 1]);
    expect(tunableValue({ ...curve, id: "toString" }, { overrides: {}, stored: {} })).toEqual([0.2, 0, 0, 1]);
    const parsed = readTunes("demo-curve=0.4,0,0.2,1;__proto__=0.1,0.1,0.1,0.1");
    expect(writeTunes(parsed)).toBe("demo-curve=0.4,0,0.2,1");
    expect(readTunes("")).toEqual({});
  });

  test("fieldGrowthEvent builds and shifts translate keyframes without string splits", () => {
    const frames = growthTranslate(
      { to: 80, progress: [0, 0.5, 1], easing: "linear", duration: 100, animation: {} as Animation },
      20,
    );
    expect(frames).toEqual([{ translate: "0 20px" }, { translate: "0 10px" }, { translate: "0 0px" }]);
    expect(shiftTranslate(frames, -5)).toEqual([
      { translate: "0 15px" },
      { translate: "0 5px" },
      { translate: "0 -5px" },
    ]);
  });
});
