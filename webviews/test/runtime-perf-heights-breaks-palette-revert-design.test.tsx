import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import type { ComposerAttachment } from "../src/agent-session/acpmux/attachments";
import type { HeaderQuickTool } from "../src/agent-session/acpmux/header/headerQuickTools";
import type { PaletteSection } from "../src/agent-session/acpmux/paletteMenuModel";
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
  { hasPromptTops, keepPromptTops, knownPromptTop, resetPromptTops },
  { codeBreaks, softBreakNodes, softBreaks },
  { descriptionRestatesName, filterPaletteSections, paletteSections },
  { keptRows, shownRows },
  { permissionModes, reportsNoModes },
  { dockSections, morphFace, notePaneOpened, openTools, recentPanes, resetRecentPanes },
  { allPaths, diffRevertSource, hunkAnchorRow, hunkLines, renameSources },
  { keepSetup, revertSetup, rivals, SHELF_SETUPS, trySetup },
  { annotationShots, releasedPicks },
  { parseVideoTranscript, promptContext },
] = await importWithDom(() =>
  Promise.all([
    import("../src/agent-session/acpmux/conversation/transcriptHeights"),
    import("../src/agent-session/acpmux/conversation/softBreaksModel"),
    import("../src/agent-session/acpmux/paletteMenuModel"),
    import("../src/agent-session/acpmux/folderRows"),
    import("../src/agent-session/acpmux/permissionModes"),
    import("../src/agent-session/acpmux/header/topRightLayout"),
    import("../src/diff-viewer/revert"),
    import("../src/pages/onboarding/setupShelf"),
    import("../src/agent-session/acpmux/designSelection"),
    import("../src/agent-session/acpmux/composer/videoTranscript"),
  ]),
);

let activeTeardown: (() => Promise<void>) | null = null;
afterEach(async () => {
  resetPromptTops();
  resetRecentPanes([]);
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
  const dom = new JSDOM("<!doctype html><html><body><div id='root'></div></body></html>", {
    url: "http://localhost/",
  });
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

describe("transcriptHeights, softBreaksModel, paletteMenuModel, folderRows, permissionModes", () => {
  test("transcriptHeights stores and reloads rounded prompt tops without spread churn", async () => {
    const map = new Map<string, string>();
    const store = {
      getItem: (k: string) => map.get(k) ?? null,
      setItem: (k: string, v: string) => void map.set(k, v),
      removeItem: (k: string) => void map.delete(k),
    } as unknown as Storage;

    await withDomGlobals({ localStorage: store }, () => {
      keepPromptTops("s1", 800, [
        { id: "p1", top: 10.4 },
        { id: "p2", top: 240.6 },
      ]);
      expect(hasPromptTops("s1", 800)).toBe(true);
      expect(knownPromptTop("s1", 800, "p2")).toBe(240.6);
      const raw = JSON.parse(map.values().next().value!);
      expect(raw[0].tops).toEqual([10, 241]);
    });
  });

  test("softBreaksModel resets regex lastIndex cleanly and avoids flatMap wrappers", () => {
    const longPath = "packages/very/deep/nested/directory/componentName.tsx";
    const first = softBreaks(longPath, "a");
    const second = softBreaks(longPath, "b");
    expect(first.length).toBe(second.length);
    expect(first.length).toBeGreaterThan(1);

    const code = codeBreaks("use cloud-chats-7/packages/very/deep/nested/file.ts now", "c");
    expect(code.length).toBeGreaterThan(2);

    const shortNodes = ["hello", 42];
    expect(softBreakNodes(shortNodes, "n")).toBe(shortNodes);
    const mixed = softBreakNodes(["short", longPath], "m");
    expect(mixed[0]).toBe("short");
    expect(mixed.length).toBeGreaterThan(2);
  });

  test("paletteMenuModel avoids section cloning on empty query and filters without per-choice arrays", () => {
    expect(descriptionRestatesName("New Browser Tab", "Open a browser tab")).toBe(true);
    expect(descriptionRestatesName("New Browser Tab", "Inspect active cookies")).toBe(false);

    const picked: string[] = [];
    const built = paletteSections((id) => void picked.push(id), ((key: string) => key) as never, [
      {
        id: "ext-1",
        section: "tools",
        name: "Terminal",
        description: "Run shell commands",
        keywords: ["zsh"],
        icon: "terminal",
        action: { kind: "command", id: "cmd.term" },
      } as never,
    ]);
    expect(built.length).toBe(1);
    void built[0]!.onPick?.("ext-1");
    expect(picked).toEqual(["cmd.term"]);

    const sections: PaletteSection[] = [
      { title: "A", choices: [{ id: "1", name: "Alpha", description: "First", keywords: ["beta"] }] },
      { title: "Empty", choices: [] },
    ];
    const unfiltered = filterPaletteSections(sections, "  ");
    expect(unfiltered.length).toBe(1);
    expect(unfiltered[0]).toBe(sections[0]);
    expect(filterPaletteSections(sections, "beta")[0]!.choices.length).toBe(1);
    expect(filterPaletteSections(sections, "alpha first")[0]!.choices.length).toBe(1);
  });

  test("folderRows keptRows preserves lead row and kept order without intermediate tuple arrays", () => {
    const initial = [
      { key: "r1", ids: ["repo1", "wt1"], rows: ["repo1", "wt1", "wt2"] },
      { key: "r2", ids: ["repo2"], rows: ["repo2"] },
    ];
    const snap = shownRows(initial, {});
    expect(keptRows(snap, initial, undefined)).toBe(snap.ordered!);

    const updated = [
      { key: "r2", ids: ["repo2"], rows: ["repo2"] },
      { key: "r1", ids: ["repo1", "wt1"], rows: ["main1", "wt2", "wt1"] },
      { key: "r3", ids: ["late"], rows: ["late"] },
    ];
    expect(keptRows(snap, updated, "late")).toEqual(["main1", "wt1", "wt2", "repo2", "late"]);
  });

  test("permissionModes detects copied config options in one Set pass", () => {
    const modes = { availableModes: [{ id: "low" }, { id: "high" }] };
    expect(
      permissionModes(modes, [{ id: "thought_level", options: [{ value: "low" }, { value: "high" }] }]),
    ).toBeUndefined();
    expect(permissionModes(modes, [{ id: "mode", options: [{ value: "low" }, { value: "high" }] }])).toBe(modes);
    expect(
      reportsNoModes({ modes: [{ id: "low" }], configOptions: [{ id: "effort", options: [{ value: "low" }] }] }),
    ).toBe(true);
  });
});

describe("topRightLayout, diff-viewer/revert, setupShelf, designSelection, videoTranscript", () => {
  test("topRightLayout uses precomputed rank Maps and zero-sort morphFace", () => {
    const tools: HeaderQuickTool[] = [
      { id: "terminal", pressed: true } as never,
      { id: "browser", pressed: true } as never,
      { id: "changes", pressed: false } as never,
    ];
    notePaneOpened("browser");
    notePaneOpened("browser");
    expect(recentPanes()).toEqual(["browser"]);
    expect(openTools(tools, ["browser"]).map((t) => t.id)).toEqual(["browser", "terminal"]);
    expect(morphFace(tools, ["browser"])?.id).toBe("browser");
    const sections = dockSections(tools, ["changes", "browser"]);
    expect(sections.open.map((t) => t.id)).toEqual(["browser", "terminal"]);
    expect(sections.recent.map((t) => t.id)).toEqual(["changes"]);
  });

  test("diff-viewer/revert handles op checks, single-side hunkAnchorRow, bare line endings, and paths", async () => {
    const src = diffRevertSource({ call: async () => ({}) } as never, [
      "cmux.diff.git.discard",
      "cmux.diff.git.discardHunk",
      "cmux.diff.git.undoDiscard",
    ]);
    expect(src?.revert).toBeDefined();
    expect(src?.stageHunk).toBeUndefined();

    const lines = hunkLines(
      {
        hunks: [
          {
            additionStart: 1,
            additionCount: 2,
            deletionStart: 1,
            deletionCount: 1,
            hunkContent: [
              { type: "context", lines: 1, additionLineIndex: 0, deletionLineIndex: 0 },
              { type: "change", additions: 1, deletions: 1, additionLineIndex: 1, deletionLineIndex: 1 },
            ],
          } as never,
        ],
        additionLines: ["ctx\r\n", "added\n"],
        deletionLines: ["ctx\r\n", "removed\r\n"],
      },
      0,
    );
    expect(lines).toEqual([" ctx", "-removed", "+added"]);

    expect(allPaths([{ key: "a", fileDiff: { prevName: "old.ts" } } as never], () => "new.ts", true)).toEqual([
      "new.ts",
      "old.ts",
    ]);
    expect(renameSources([{ key: "a", fileDiff: { prevName: "old.ts" } } as never], () => "new.ts")).toEqual([
      "old.ts",
    ]);

    await withDomGlobals({}, (dom) => {
      const pre = dom.window.document.createElement("pre");
      const add = dom.window.document.createElement("div");
      add.setAttribute("data-line-type", "change-addition");
      add.setAttribute("data-line", "2");
      let rectReads = 0;
      add.getBoundingClientRect = () => {
        rectReads += 1;
        return { top: 10 } as DOMRect;
      };
      pre.append(add);
      const anchor = hunkAnchorRow(
        add,
        {
          hunks: [
            {
              additionStart: 2,
              deletionStart: 2,
              hunkContent: [{ type: "change", additions: 1, deletions: 0, additionLineIndex: 0, deletionLineIndex: 0 }],
            } as never,
          ],
        },
        0,
      );
      expect(anchor).toBe(add);
      expect(rectReads).toBe(0);
    });
  });

  test("setupShelf handles rivals, trySetup, keepSetup, and revertSetup with prototype-safe lookups", () => {
    const calm = SHELF_SETUPS.find((s) => s.id === "calm")!;
    const chatFirst = SHELF_SETUPS.find((s) => s.id === "chatFirst")!;
    const terminalFirst = SHELF_SETUPS.find((s) => s.id === "terminalFirst")!;
    expect(rivals(chatFirst, terminalFirst)).toBe(true);
    expect(rivals(calm, calm)).toBe(false);

    const tried = trySetup({}, "chatFirst", {});
    expect(tried.shelf.chatFirst?.status).toBe("trying");
    const kept = keepSetup(tried.shelf, "chatFirst");
    expect(kept.chatFirst?.status).toBe("kept");

    const tried2 = trySetup({}, "calm", {});
    const afterValues: Record<string, unknown> = {};
    for (const w of tried2.writes) afterValues[w.path] = w.value;
    const reverted = revertSetup(tried2.shelf, "calm", afterValues as never);
    expect(reverted.shelf.calm).toBeUndefined();
  });

  test("designSelection fast-paths releasedPicks and flattens annotationShots directly", () => {
    const plain: ComposerAttachment[] = [{ id: "file-1", kind: "text", name: "a", mimeType: "text/plain", size: 1 }];
    expect(releasedPicks(plain, [])).toEqual([]);
    const withDesign: ComposerAttachment[] = [
      ...plain,
      { id: "design-abc", kind: "text", name: "d", mimeType: "text/plain", size: 1 },
    ];
    expect(releasedPicks(withDesign, plain)).toEqual(["design-abc"]);
    expect(annotationShots([])).toEqual([]);
  });

  test("videoTranscript parses capped segments and tracks promptContext byte budget incrementally", () => {
    const parsed = parseVideoTranscript({
      heardMs: 4000,
      durationMs: 4000,
      segments: [
        { startMs: 0, endMs: 1500, text: "  hello  " },
        { startMs: 2000, endMs: 1000, text: "invalid" },
        { startMs: 2000, endMs: 3500, text: "   " },
      ],
    });
    expect(parsed?.segments).toEqual([{ startMs: 0, endMs: 1500, text: "hello" }]);
    const ctx = promptContext("base", [
      { id: "v1", kind: "video", name: "demo.mp4", mimeType: "video/mp4", size: 10, transcript: parsed } as never,
    ]);
    expect(ctx).toContain("base");
    expect(ctx).toContain("[0:00-0:01] hello");
  });
});
