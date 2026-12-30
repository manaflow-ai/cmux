import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import type { Artifact } from "../src/agent-session/acpmux/conversation/artifactPreview";
import type { UsageWindow } from "../src/pages/shared/accountUsage";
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

function makeArtifact(code: string, extra?: Partial<Artifact>): Artifact {
  return {
    kind: "markdown",
    lang: "md",
    code,
    ...extra,
  };
}

describe("Wave 4I runtime perf regressions", () => {
  test("userScrollIntent hibernates quietTimer while page is hidden, flushes elapsed deadline on reveal, and detaches on reset/unsub", async () => {
    const { dom, saved } = setupDom("<!doctype html><html><body><div id='scroller'></div></body></html>");
    let hidden = false;
    Object.defineProperty(dom.window.document, "hidden", {
      configurable: true,
      get: () => hidden,
    });
    const timers: TimerRecord[] = [];
    let nextId = 1;
    let fakeNow = 1000;
    const origSetTimeout = globalThis.setTimeout;
    const origClearTimeout = globalThis.clearTimeout;
    const origPerfNow = performance.now.bind(performance);
    let addedVis = 0;
    let removedVis = 0;
    const origAdd = dom.window.document.addEventListener.bind(dom.window.document);
    const origRemove = dom.window.document.removeEventListener.bind(dom.window.document);
    dom.window.document.addEventListener = ((
      type: string,
      listener: EventListenerOrEventListenerObject,
      opts?: unknown,
    ) => {
      if (type === "visibilitychange") addedVis += 1;
      return origAdd(type, listener, opts as AddEventListenerOptions);
    }) as typeof dom.window.document.addEventListener;
    dom.window.document.removeEventListener = ((
      type: string,
      listener: EventListenerOrEventListenerObject,
      opts?: unknown,
    ) => {
      if (type === "visibilitychange") removedVis += 1;
      return origRemove(type, listener, opts as AddEventListenerOptions);
    }) as typeof dom.window.document.removeEventListener;

    globalThis.setTimeout = ((fn: () => void, delay?: number) => {
      const rec: TimerRecord = { id: nextId++, delay: Number(delay ?? 0), cleared: false, fn };
      timers.push(rec);
      return rec.id as unknown as ReturnType<typeof setTimeout>;
    }) as typeof setTimeout;
    globalThis.clearTimeout = ((id?: ReturnType<typeof setTimeout>) => {
      const rec = timers.find((entry) => entry.id === Number(id));
      if (rec) rec.cleared = true;
    }) as typeof clearTimeout;
    performance.now = () => fakeNow;

    try {
      const { userScrollIntent, USER_SCROLL_INTENT_MS } = await importWithDom(
        () => import("../src/agent-session/acpmux/conversation/userScroll"),
      );
      const scroller = dom.window.document.getElementById("scroller") as HTMLElement;
      const intent = userScrollIntent(scroller);
      let quietCount = 0;
      const unsub = intent.subscribeQuiet(() => {
        quietCount += 1;
      });

      intent.mark();
      expect(timers.length).toBe(1);
      expect(timers[0]!.cleared).toBe(false);
      expect(addedVis).toBe(1);

      // Hide tab before quiet expires -> clears timer, does not fire quiet
      hidden = true;
      dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
      expect(timers[0]!.cleared).toBe(true);
      expect(quietCount).toBe(0);

      // Advance past deadline while hidden and reveal -> flushes immediately without arming another timer
      fakeNow += USER_SCROLL_INTENT_MS + 50;
      hidden = false;
      dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
      expect(quietCount).toBe(1);
      expect(timers.length).toBe(1);
      expect(removedVis).toBe(1);

      // Re-arm, hide, then reset() while hidden -> detaches visibility listener cleanly
      intent.mark();
      expect(addedVis).toBe(2);
      hidden = true;
      dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
      intent.reset();
      expect(removedVis).toBe(2);

      // Re-arm, hide, then unsubscribe while hidden -> detaches cleanly
      intent.mark();
      expect(addedVis).toBe(3);
      unsub();
      expect(removedVis).toBe(3);
    } finally {
      globalThis.setTimeout = origSetTimeout;
      globalThis.clearTimeout = origClearTimeout;
      performance.now = origPerfNow;
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("VirtualList keeps out-of-range activeIndex rendered and uses shared overflow style", async () => {
    const { dom, saved } = setupDom("<!doctype html><html><body><div id='root'></div></body></html>");
    let root: ReturnType<typeof createRoot> | null = null;
    try {
      const { VirtualList } = await importWithDom(() => import("../src/ui/VirtualList"));
      const host = dom.window.document.getElementById("root")!;
      root = createRoot(host);
      await act(async () => {
        root!.render(
          <VirtualList
            count={100}
            estimateSize={() => 24}
            activeIndex={75}
            renderRow={(index, style) => (
              <div key={index} data-row-index={index} style={style}>
                row-{index}
              </div>
            )}
          />,
        );
      });
      const scroller = host.firstElementChild as HTMLElement;
      expect(scroller.style.overflow).toBe("auto");
      const activeRow = host.querySelector("[data-row-index='75']");
      expect(activeRow?.textContent).toBe("row-75");
    } finally {
      if (root) {
        await act(async () => {
          root!.unmount();
        });
      }
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("diff-languages registry installs grammars and flattens embedded loaders without flatMap", async () => {
    const scope = globalThis as Record<string, unknown>;
    const hadGlobal = "__cmuxDiffLanguages" in scope;
    const prevGlobal = scope.__cmuxDiffLanguages;
    try {
      const { createDiffLanguageRegistry } = await importWithDom(() => import("../src/diff-languages/registry"));
      const loaders = new Map<string, () => Promise<{ default: unknown }>>();
      const warnings: string[] = [];
      const registry = createDiffLanguageRegistry({
        isBundled: (lang) => lang === "json",
        extensionMap: {},
        register: (id, loader) => loaders.set(id, loader),
        isRegistered: (id) => loaders.has(id),
        resolveEmbedded: async (langs) => langs.map((lang) => ({ data: [{ embedded: lang }] })),
        warn: (msg) => warnings.push(msg),
      });

      const report = registry.install({
        files: [
          {
            path: "foolang.language.json",
            text: JSON.stringify({
              id: "FooLang",
              aliases: ["foo"],
              extensions: [".foo"],
              embeddedLanguages: ["json", "missingLang"],
              grammar: {
                scopeName: "source.foo",
                patterns: [],
              },
            }),
          },
        ],
      });

      expect(report.languages).toEqual(["FooLang"]);
      expect(warnings.length).toBe(1);
      expect(loaders.size).toBe(1);
      const loader = [...loaders.values()][0]!;
      const loaded = (await loader()) as { default: Array<Record<string, unknown>> };
      expect(loaded.default.length).toBe(2);
      expect(loaded.default[0]).toEqual({ embedded: "json" });
      expect(loaded.default[1]?.scopeName).toBe("source.foo");
    } finally {
      if (hadGlobal) scope.__cmuxDiffLanguages = prevGlobal;
      else delete scope.__cmuxDiffLanguages;
    }
  });

  test("environmentDirectories normalizes segments, formats dotenv, writes and renames without intermediate arrays", async () => {
    const {
      formatDotenv,
      nestedEnvDirectoriesFromFiles,
      normalizeDirectory,
      renameDirectoryEnvFile,
      ROOT_DIRECTORY,
      writeDirectoryEnvVars,
    } = await importWithDom(() => import("../src/pages/cloud/environmentDirectories"));

    expect(normalizeDirectory("")).toBe(ROOT_DIRECTORY);
    expect(normalizeDirectory(".")).toBe(ROOT_DIRECTORY);
    expect(normalizeDirectory("/apps/web/")).toBe("apps/web");
    expect(normalizeDirectory("apps//web")).toBe("apps/web");
    expect(normalizeDirectory("apps/./web")).toBeNull();
    expect(normalizeDirectory("apps/../web")).toBeNull();

    expect(nestedEnvDirectoriesFromFiles([{ path: "b/.env", content: "A=1\n" }])).toEqual(["b"]);
    expect(
      nestedEnvDirectoriesFromFiles([
        { path: "z/.env", content: "A=1\n" },
        { path: "a/.env", content: "B=2\n" },
      ]),
    ).toEqual(["a", "z"]);

    expect(
      formatDotenv([
        { name: "PLAIN", value: "ok" },
        { name: "QUOTED", value: 'a "b"\nc' },
        { name: "EMPTY", value: "" },
      ]),
    ).toBe('PLAIN=ok\nQUOTED="a \\"b\\"\\nc"\nEMPTY=""\n');

    const written = writeDirectoryEnvVars(
      [
        { path: "README.md", content: "hi" },
        { path: "api/.env", content: "OLD=1\n" },
      ],
      "api",
      [{ name: "NEW", value: "2" }],
    );
    expect(written).toEqual([
      { path: "README.md", content: "hi" },
      { path: "api/.env", content: "NEW=2\n" },
    ]);

    const renamed = renameDirectoryEnvFile(
      [
        { path: "a/.env", content: "X=1\nSHARED=fromA\n" },
        { path: "b/.env", content: "Y=2\nSHARED=fromB\n" },
        { path: "keep.txt" },
      ],
      "a",
      "b",
    );
    expect(renamed).toEqual([{ path: "keep.txt" }, { path: "b/.env", content: "Y=2\nX=1\nSHARED=fromA\n" }]);
  });

  test("chartSpec compiles data and labels/series forms and infers quantitative/temporal/nominal xType", async () => {
    const { chartSpec } = await importWithDom(() => import("../src/agent-session/acpmux/conversation/chartSpec"));

    const quantSpec = chartSpec(
      JSON.stringify({
        type: "scatter",
        data: [
          { x: 1, y: 10 },
          { x: 2, y: 20 },
        ],
      }),
    );
    expect(quantSpec).toBeDefined();
    expect(JSON.parse(quantSpec!).encoding.x.type).toBe("quantitative");

    const temporalSpec = chartSpec(
      JSON.stringify({
        type: "line",
        labels: ["2026-01-01", "2026-01-02"],
        series: [
          { name: "cpu", values: [12, 18] },
          { name: "mem", values: [40, 42] },
        ],
      }),
    );
    expect(temporalSpec).toBeDefined();
    const parsedTemporal = JSON.parse(temporalSpec!);
    expect(parsedTemporal.encoding.x.type).toBe("temporal");
    expect(parsedTemporal.transform).toEqual([{ fold: ["cpu", "mem"], as: ["series", "value"] }]);

    const badY = chartSpec(
      JSON.stringify({
        type: "bar",
        x: "k",
        y: "v",
        data: [{ k: "a", v: "not-a-number" }],
      }),
    );
    expect(badY).toBeUndefined();
  });

  test("composerRestore merges prompts and attachments in single pass", async () => {
    const { restoreComposerPrompts } = await importWithDom(() => import("../src/agent-session/acpmux/composerRestore"));

    let restoredText = "";
    let restoredCount = 0;
    const composer = {
      current: {
        restore: (text: string, attachments: readonly unknown[]) => {
          restoredText = text;
          restoredCount = attachments.length;
        },
      },
    };
    const heldBack: { current: undefined } = { current: undefined };
    restoreComposerPrompts(composer as never, heldBack as never, [
      { text: "first", attachments: [{ id: "1" } as never] },
      { text: "   ", attachments: [{ id: "2" } as never] },
      { text: "second", attachments: [{ id: "3" } as never] },
    ]);
    expect(restoredText).toBe("first\n\nsecond");
    expect(restoredCount).toBe(3);
  });

  test("queuedImagesModel parses frame timestamps without split and lazily skips video tiles for non-video files", async () => {
    const { queuedFileAttachments, queuedTiles } = await importWithDom(
      () => import("../src/agent-session/acpmux/queuedImagesModel"),
    );

    const tiles = queuedTiles(
      [
        { id: "f1", mimeType: "image/jpeg", src: "data:image/jpeg;base64,a", name: "demo.mp4 frame at 0:05.0" },
        { id: "f2", mimeType: "image/jpeg", src: "data:image/jpeg;base64,b", name: "demo.mp4 frame at 1:02:03.5" },
        { id: "f3", mimeType: "image/jpeg", src: "data:image/jpeg;base64,c", name: "demo.mp4 frame at 0:02.0" },
      ],
      [{ name: "demo.mp4" }, { name: "demo.mp4" }],
    );
    expect(tiles.length).toBe(2);
    expect(tiles[0]?.kind).toBe("video");
    expect(tiles[1]?.kind).toBe("video");
    if (tiles[0]?.kind === "video" && tiles[1]?.kind === "video") {
      expect(tiles[0].ids).toEqual(["f1", "f2"]);
      expect(tiles[1].ids).toEqual(["f3"]);
    }

    const files = queuedFileAttachments(
      [
        { kind: "file", name: "notes.txt", uri: "file:///tmp/notes.txt" },
        { kind: "file", name: "demo.mp4", uri: "file:///tmp/demo.mp4", video: true } as never,
      ],
      [{ name: "demo.mp4" }],
      [{ id: "f1", mimeType: "image/jpeg", src: "data:image/jpeg;base64,a", name: "demo.mp4 frame at 0:01.0" }],
    );
    expect(files.map((file) => file.name)).toEqual(["notes.txt"]);
  });

  test("quickActions and extensionCommands preserve referential identity when unchanged", async () => {
    const { readQuickActions, withMode, withShown } = await importWithDom(
      () => import("../src/agent-session/acpmux/header/quickActions"),
    );
    const { withExtensionCommands } = await importWithDom(
      () => import("../src/agent-session/acpmux/composer/extensionCommands"),
    );

    const read = readQuickActions({
      quickActions: ["terminal", { id: "terminal", mode: "open" }, { id: "browser", mode: "open" }, "unknown"],
    });
    expect(read).toEqual([
      { id: "terminal", mode: "toggle" },
      { id: "browser", mode: "open" },
    ]);
    expect(withMode(read, "browser", "open")).toBe(read);
    expect(withMode(read, "browser", "toggle")).toEqual([
      { id: "terminal", mode: "toggle" },
      { id: "browser", mode: "toggle" },
    ]);
    const withPreview = withShown(read, "preview", true);
    expect(withPreview.map((action) => action.id)).toEqual(["preview", "terminal", "browser"]);
    expect(withShown(withPreview, "preview", true)).toBe(withPreview);

    const base = [{ name: "Review", description: "built-in" }];
    expect(withExtensionCommands(base, [{ name: "review", description: "dup" }])).toBe(base);
    expect(
      withExtensionCommands(base, [
        { name: "review", description: "dup" },
        { name: "ship", description: "ext" },
      ]).map((cmd) => cmd.name),
    ).toEqual(["Review", "ship"]);
  });

  test("accountUsage rowWindows handles duplicate ranks and usageCells builds both bars in one pass", async () => {
    const { rowWindows, usageCells } = await importWithDom(() => import("../src/pages/shared/accountUsage"));

    const windows: UsageWindow[] = [
      { id: "model_opus", usedPercent: 50 },
      { id: "other1", usedPercent: 10 },
      { id: "weekly", usedPercent: 40, resetsAt: 500 },
      { id: "session", usedPercent: 85, resetsAt: 200 },
      { id: "session", usedPercent: 92, resetsAt: 300 },
    ];
    expect(rowWindows(windows).map((w) => w.usedPercent)).toEqual([85, 92]);

    const cells = usageCells([{ id: "weekly", usedPercent: 95, resetsAt: 500 }], 100);
    expect(cells).toEqual([
      { id: "session", used: 0, tone: "normal", out: false },
      { id: "weekly", used: 95, tone: "critical", resetsAt: 500, out: false },
    ]);
    expect(usageCells([{ id: "other", usedPercent: 10 }], 100)).toEqual([]);
  });

  test("artifactLive shares empty versions and mergeArtifactVersions returns live when unchanged", async () => {
    const { mergeArtifactVersions, WrittenArtifactLive } = await importWithDom(
      () => import("../src/agent-session/acpmux/conversation/artifactLive"),
    );

    const opened = makeArtifact("v1", { path: "/tmp/a.ts" });
    const liveSource = new WrittenArtifactLive(opened, []);
    const firstRead = liveSource.read([]);
    const secondRead = liveSource.read([]);
    expect(firstRead.versions).toBe(secondRead.versions);
    expect(firstRead.versions).toEqual([]);

    const live = [makeArtifact("b")];
    expect(mergeArtifactVersions(live, [makeArtifact("b")])).toBe(live);

    const merged = mergeArtifactVersions(live, [makeArtifact("a"), makeArtifact("b"), makeArtifact("c")]);
    expect(merged.map((artifact) => artifact.code)).toEqual(["a", "b", "c"]);
  });
});
