import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import type { NativeInfoSection } from "../src/agent-session/acpmux/session-info/native/model";
import type { AppState } from "../src/diff-viewer/state";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

function saveGlobals(keys: readonly string[], scope: Record<string, unknown> = globalThis as Record<string, unknown>) {
  return keys.map((key) => [key, key in scope, scope[key]] as const);
}

const moduleGlobalsSaved = saveGlobals(["__cmuxDiffLanguages"]);
afterAll(async () => {
  await teardownDom(moduleGlobalsSaved);
});

const [
  { observeRootAttributes },
  { autoCloudCapLabels, environmentStateLabel, groupUnavailableRows },
  { HarnessProfiles },
  { storedProjectList, storeProjectList },
  { rememberChats, resetSettledChatsForTests, settledChats },
  { loadRecentCommandNames, recentCommands, rememberRecentCommand },
  { composerReadback, externalFiles, startRefusalText },
  { panelAction },
  { lineCuts, parseName, segments, topTools },
  { usePageDataAttributes },
] = await importWithDom(() =>
  Promise.all([
    import("../src/ui/rootAttributeObserver"),
    import("../src/agent-session/acpmux/environmentPickerModel"),
    import("../src/agent-session/acpmux/harnessProfiles"),
    import("../src/agent-session/acpmux/newtab/projectListStore"),
    import("../src/agent-session/acpmux/newtab/settledCache"),
    import("../src/agent-session/acpmux/recentCommands"),
    import("../src/agent-session/acpmux/composer/externalAttach"),
    import("../src/agent-session/acpmux/session-info/native/panelActions"),
    import("../src/optchat-inspector/model"),
    import("../src/diff-viewer/page-effects"),
  ]),
);

let activeTeardown: (() => Promise<void>) | null = null;
afterEach(async () => {
  if (activeTeardown) {
    const fn = activeTeardown;
    activeTeardown = null;
    await fn();
  }
});

async function withDomGlobals(
  overrides: Record<string, unknown>,
  run: (dom: JSDOM) => Promise<void> | void,
): Promise<void> {
  const dom = new JSDOM(
    "<!doctype html><html><body><div id='root'></div><div id='files-sidebar'></div></body></html>",
    {
      url: "http://localhost/",
    },
  );
  const scope = globalThis as Record<string, unknown>;
  const full: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    ...overrides,
  };
  const saved = saveGlobals(Object.keys(full), scope);
  for (const key of Object.keys(full)) scope[key] = full[key];
  activeTeardown = () => teardownDom(saved, { window: dom.window, scope });
  try {
    await run(dom);
  } finally {
    if (activeTeardown) {
      const fn = activeTeardown;
      activeTeardown = null;
      await fn();
    }
  }
}

describe("rootAttributeObserver, diff-viewer page-effects rAF cancel, and environmentPickerModel", () => {
  test("observeRootAttributes dispatches single-record single-subscriber mutations cleanly", () => {
    const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
    const doc = dom.window.document;
    let cb: MutationCallback | undefined;
    class StubObserver {
      constructor(callback: MutationCallback) {
        cb = callback;
      }
      observe() {}
      disconnect() {}
    }
    (dom.window as unknown as Record<string, unknown>).MutationObserver = StubObserver;

    let calls = 0;
    const stop = observeRootAttributes(doc, ["data-theme"], () => {
      calls += 1;
    });
    cb!([{ attributeName: "data-theme" } as MutationRecord], {} as MutationObserver);
    expect(calls).toBe(1);
    stop();
    dom.window.close();
  });

  test("usePageDataAttributes cancels pending filesPanelMotion rAF on unmount", async () => {
    let nextId = 1;
    const queued = new Map<number, FrameRequestCallback>();
    const cancelled: number[] = [];
    const req = (cb: FrameRequestCallback) => {
      const id = nextId++;
      queued.set(id, cb);
      return id;
    };
    const cancel = (id: number) => {
      cancelled.push(id);
      queued.delete(id);
    };

    await withDomGlobals({ requestAnimationFrame: req, cancelAnimationFrame: cancel }, async (dom) => {
      const baseState = {
        filesVisible: true,
        status: { loading: false, text: "", error: null },
        options: { layout: "unified", wordWrap: false, diffIndicators: "bars" },
        generatedPaths: [],
        items: [],
        metrics: null,
      } as unknown as AppState;

      function Harness({ visible }: { visible: boolean }) {
        usePageDataAttributes({ ...baseState, filesVisible: visible });
        return <div />;
      }

      const container = dom.window.document.getElementById("root")!;
      const root = createRoot(container);
      await act(async () => {
        root.render(<Harness visible={true} />);
      });
      await act(async () => {
        root.render(<Harness visible={false} />);
      });
      const pendingBeforeUnmount = queued.size;
      await act(async () => {
        root.unmount();
      });
      expect(queued.size).toBe(0);
      expect(cancelled.length).toBe(pendingBeforeUnmount);
    });
  });

  test("environmentPickerModel skips unavailable scan when searching/inline and guards Map lookups", () => {
    let calls = 0;
    const res = groupUnavailableRows({
      rows: ["a", "b", "c"],
      actions: ["add"],
      unavailable: (v) => {
        calls += 1;
        return v === "b";
      },
      searching: true,
      group: "collapsed",
      toggle: "toggle",
      expanded: false,
    });
    expect(calls).toBe(0);
    expect(res).toEqual({ rows: ["a", "b", "c", "add"], count: 0 });

    const collapsed = groupUnavailableRows({
      rows: ["a", "b", "c"],
      actions: ["add"],
      unavailable: (v) => v === "b",
      searching: false,
      group: "collapsed",
      toggle: "toggle",
      expanded: true,
    });
    expect(collapsed).toEqual({ rows: ["a", "c", "toggle", "b", "add"], count: 1 });

    expect(autoCloudCapLabels({ id: "e1", autoCloud: { caps: ["xcode", "linux"] } } as never).length).toBe(2);
    expect(autoCloudCapLabels({ id: "e2" } as never)).toEqual([]);
    expect(environmentStateLabel({ id: "e3", state: "toString" } as never)).toBeTruthy();
  });
});

describe("storage caches, recentCommands, externalAttach, panelActions, and optchat-inspector", () => {
  test("HarnessProfiles skips empty storage JSON.parse and persists observed profiles", () => {
    const map = new Map<string, string>();
    const store = {
      getItem: (k: string) => map.get(k) ?? null,
      setItem: (k: string, v: string) => void map.set(k, v),
    } as Storage;
    const profiles = new HarnessProfiles(() => store);
    expect(profiles.get("claude")).toBeUndefined();
    const summary: AcpmuxSnapshot["summary"] = {
      harness: "claude",
      sessionId: "s1",
      model: "claude-sonnet",
    } as never;
    profiles.observe(summary, true);
    expect(profiles.get("claude")?.startModel).toBe("claude-sonnet");
  });

  test("projectListStore and settledCache handle prototype-safe cloning and unchanged writes", async () => {
    const map = new Map<string, string>();
    let sets = 0;
    const store = {
      getItem: (k: string) => map.get(k) ?? null,
      setItem: (k: string, v: string) => {
        sets += 1;
        map.set(k, v);
      },
      removeItem: (k: string) => void map.delete(k),
    } as unknown as Storage;

    await withDomGlobals({ localStorage: store }, () => {
      const repos = JSON.parse('{"/p1":{"ok":true},"__proto__":{"polluted":true}}');
      storeProjectList({ projects: ["/p1", "__proto__"], repos });
      expect(sets).toBe(1);
      storeProjectList({ projects: ["/p1", "__proto__"], repos });
      expect(sets).toBe(1);
      expect(storedProjectList()?.repos).toEqual({ "/p1": { ok: true } });
      expect(({} as Record<string, unknown>).polluted).toBeUndefined();

      const chats = { rows: [{ id: "c1" } as never], ready: true };
      rememberChats(chats, 1);
      expect(sets).toBe(2);
      rememberChats(chats, 2);
      expect(sets).toBe(2);
      expect(settledChats()?.rows.length).toBe(1);
      resetSettledChatsForTests();
    });
  });

  test("recentCommands skips JSON.stringify/setItem when command is already first", async () => {
    const map = new Map<string, string>();
    let sets = 0;
    const store = {
      getItem: (k: string) => map.get(k) ?? null,
      setItem: (k: string, v: string) => {
        sets += 1;
        map.set(k, v);
      },
      removeItem: (k: string) => void map.delete(k),
    } as unknown as Storage;

    await withDomGlobals({ localStorage: store }, () => {
      expect(rememberRecentCommand("review")).toEqual(["review"]);
      expect(sets).toBe(1);
      expect(rememberRecentCommand("review")).toEqual(["review"]);
      expect(sets).toBe(1);
      expect(loadRecentCommandNames()).toEqual(["review"]);
      expect(recentCommands([], [{ name: "review" } as never])).toEqual([]);
    });
  });

  test("externalAttach decodes files without flatMap wrappers and handles circular refusal errors safely", () => {
    const files = externalFiles({
      files: [
        { name: "a.txt", type: "text/plain", data: btoa("hi") },
        { name: "", data: "!" },
      ],
    });
    expect(files.length).toBe(1);
    expect(files[0]!.name).toBe("a.txt");

    const circular: Record<string, unknown> = { code: "E_FAIL", reason: "bad_dir" };
    circular.self = circular;
    expect(startRefusalText(circular)).toContain("E_FAIL");
    expect(startRefusalText(circular)).toContain("(bad_dir)");

    const readback = composerReadback({
      text: "hello",
      attachments: [{ id: "1", kind: "text", name: "n", mimeType: "text/plain", size: 5 } as never],
    });
    expect(readback.attachments).toEqual([{ name: "n", mimeType: "text/plain", bytes: 5, source: "" }]);
  });

  test("panelActions parses actions with hoisted regexes and single-pass move", () => {
    const sections: NativeInfoSection[] = [
      { id: "environment", group: "about", title: "Env", open: true, foldable: false, reorderable: false, rows: [] },
      { id: "context", group: "about", title: "Context", open: true, foldable: true, reorderable: true, rows: [] },
      { id: "sources", group: "made", title: "Sources", open: true, foldable: true, reorderable: true, rows: [] },
    ];
    expect(panelAction("move:sources:context", sections)).toBe(true);
    expect(panelAction("move:sources:sources", sections)).toBe(true);
    expect(panelAction("move:sources:missing", sections)).toBe(false);
  });

  test("optchat-inspector model handles hoisted parseName, lineCuts, segments, and prototype-safe topTools", () => {
    expect(parseName("4+4")).toEqual({ start: 4, n: 4, level: 2 });
    expect(parseName("3+4")).toBeNull();
    expect(lineCuts([{ offset: 0, bytes: 10 } as never], [10], [], undefined, 10)).toEqual([
      { mark: true, grid: false, marker: false, systemEnd: false, unchanged: true },
    ]);
    expect(segments(undefined)).toEqual([]);
    expect(topTools({ read: 3, write: 1, bash: 5, edit: 2 }, 2)).toBe("bash ×5, read ×3 +2");
    expect(topTools(undefined)).toBe("none");
  });
});
