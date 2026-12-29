import { afterEach, describe, expect, test } from "bun:test";
import type { Node as ProseNode } from "@milkdown/kit/prose/model";
import {
  diffAnnotate,
  diffAnnotations,
  diffAnnotationStoreStats,
  resetDiffAnnotationsForTest,
  sendDiffAnnotations,
  showDiffAnnotations,
  type DiffAnnotation,
} from "../src/diff-viewer/diffAnnotationStore";
import { hunkRefs, SummaryStore, type SummaryFileDiff } from "../src/diff-viewer/hunkSummaries";
import { initialAppState, reducer } from "../src/diff-viewer/state";
import type { DiffCommentRecord } from "../src/comments/types";
import type { DiffItem, FileTreeSource } from "../src/diff-stream";
import { defaultDiffFileFilter } from "../src/file-filter";
import { createDiffViewerStatus } from "../src/status";
import { imageSize, wikilinkHref } from "../src/pages/markdown/obsidian";
import {
  fenceLanguage,
  runAsks,
  runbookPrompt,
  runbookSteps,
  runnableCommand,
  stepRisks,
} from "../src/pages/markdown/runbook";
import {
  alignNodes,
  frontMatterLength,
  serializeWithSourceMap,
  splitFrontMatter,
  type SourceMap,
} from "../src/pages/markdown/sourceMap";
import { nextStep, setupProgress, setupSteps, type SetupState } from "../src/pages/setup-card/setupModel";
import { cardStrings } from "../src/pages/setup-card/strings";

function makeItem(id: string, name: string): DiffItem {
  return {
    id,
    name,
    rawPatch: `--- a/${name}\n+++ b/${name}\n@@ -1,1 +1,1 @@\n-old\n+new\n`,
    stats: { added: 1, removed: 1 },
    fileDiff: {
      name,
      prevName: name,
      type: "change",
      hunks: [],
    },
    annotations: [],
    deferred: false,
    deferredReason: "",
    language: "typescript",
  } as unknown as DiffItem;
}

function makeComment(id: string, filePath: string, message: string): DiffCommentRecord {
  return {
    id,
    filePath,
    startLine: 10,
    endLine: 10,
    side: "additions",
    lineText: "const x = 1;",
    message,
    createdAt: "2026-01-01T00:00:00Z",
    updatedAt: "2026-01-01T00:00:00Z",
  };
}

function fakeNode(typeName: string, text: string): ProseNode {
  const leaf = {
    type: { name: "text" },
    isText: true,
    text,
    childCount: 0,
    marks: [],
    attrs: {},
    child: () => leaf,
  };
  return {
    type: { name: typeName },
    isText: false,
    text: undefined,
    childCount: 1,
    marks: [],
    attrs: {},
    child: () => leaf,
  } as unknown as ProseNode;
}

describe("Wave 100 120Hz perf regressions", () => {
  afterEach(() => {
    resetDiffAnnotationsForTest();
  });

  test("diff-viewer reducer preserves state identity on no-op 120Hz pointer/UI actions", () => {
    const base = initialAppState({}, createDiffViewerStatus("idle"));
    expect(reducer(base, { type: "set-files-width", width: base.filesWidth })).toBe(base);
    expect(reducer(base, { type: "set-viewer-width", width: base.viewerWidth })).toBe(base);
    expect(reducer(base, { type: "set-files-visible", visible: base.filesVisible })).toBe(base);
    expect(reducer(base, { type: "set-active-item", itemId: "", treePath: "" })).toBe(base);
    expect(reducer(base, { type: "set-find-query", query: "" })).toBe(base);
    expect(reducer(base, { type: "set-find-open", open: false })).toBe(base);
    expect(reducer(base, { type: "set-file-search-open", open: false })).toBe(base);
    expect(reducer(base, { type: "set-copy-feedback", message: "" })).toBe(base);
    expect(reducer(base, { type: "set-options-open", open: false })).toBe(base);
    const ws = reducer(base, { type: "set-whitespace-hidden", hidden: false });
    expect(ws.whitespaceHidden).toBe(false);
    expect(reducer(ws, { type: "set-whitespace-hidden", hidden: false })).toBe(ws);
    expect(reducer(base, { type: "end-reconcile" })).toBe(base);
    expect(reducer(base, { type: "append-items", items: [] })).toBe(base);
    expect(reducer(base, { type: "remove-comment", id: "missing" })).toBe(base);
    expect(reducer(base, { type: "remove-comments", ids: ["missing"] })).toBe(base);
    expect(reducer(base, { type: "begin-viewed-load", scopeKey: base.viewedScopeKey })).toBe(base);

    const complete = reducer(base, { type: "set-stream-complete" });
    expect(complete.streamComplete).toBe(true);
    expect(reducer(complete, { type: "set-stream-complete" })).toBe(complete);

    const withItem = reducer(base, { type: "append-items", items: [makeItem("i1", "src/a.ts")] });
    expect(withItem.items).toHaveLength(1);
    expect(withItem.languages).toContain("typescript");

    const c1 = makeComment("c1", "src/a.ts", "first");
    const c1Updated = makeComment("c1", "src/a.ts", "edited");
    const s1 = reducer(withItem, { type: "upsert-comment", comment: c1 });
    expect(s1.comments).toHaveLength(1);
    const s2 = reducer(s1, { type: "upsert-comment", comment: c1Updated });
    expect(s2.comments).toHaveLength(1);
    expect(s2.comments[0]?.message).toBe("edited");
    const s3 = reducer(s2, { type: "remove-comments", ids: ["c1"] });
    expect(s3.comments).toHaveLength(0);
  });

  test("filteredFileTreeSource passes through when inactive and single-pass filters when active", async () => {
    const scope = globalThis as Record<string, unknown>;
    const addedCustomElements = typeof scope.HTMLElement !== "undefined" && typeof scope.customElements === "undefined";
    if (addedCustomElements) {
      scope.customElements = { get: () => undefined, define: () => undefined };
    }
    let filteredFileTreeSource: typeof import("../src/diff-viewer/FilesSidebar").filteredFileTreeSource;
    try {
      ({ filteredFileTreeSource } = await import("../src/diff-viewer/FilesSidebar"));
    } finally {
      if (addedCustomElements) {
        delete scope.customElements;
      }
    }
    const itemA = makeItem("1", "src/a.ts");
    const itemC = makeItem("3", "src/c.ts");
    const source: FileTreeSource = {
      diffStats: { addedLines: 6, deletedLines: 1, fileCount: 3, totalLinesOfCode: 10 },
      gitStatus: [
        { path: "src/a.ts", status: "modified" },
        { path: "src/b.ts", status: "added" },
        { path: "src/c.ts", status: "deleted" },
      ],
      pathCount: 3,
      paths: ["src/a.ts", "src/b.ts", "src/c.ts"],
      pathToItemId: new Map([
        ["src/a.ts", "1"],
        ["src/b.ts", "2"],
        ["src/c.ts", "3"],
      ]),
      revision: 1,
      statsByPath: new Map([
        ["src/a.ts", { added: 1, deleted: 0 }],
        ["src/b.ts", { added: 2, deleted: 1 }],
        ["src/c.ts", { added: 3, deleted: 0 }],
      ]),
      treePathByItemId: new Map([
        ["1", "src/a.ts"],
        ["2", "src/b.ts"],
        ["3", "src/c.ts"],
      ]),
    };

    const inactive = defaultDiffFileFilter();
    expect(filteredFileTreeSource(source, inactive, [itemA])).toBe(source);

    const active = { ...inactive, query: "src/" };
    const filtered = filteredFileTreeSource(source, active, [itemC, itemA]);
    expect(filtered?.paths).toEqual(["src/a.ts", "src/c.ts"]);
    expect(filtered?.pathCount).toBe(2);
    expect(filtered?.gitStatus.map((g) => g.path)).toEqual(["src/a.ts", "src/c.ts"]);
    expect(filtered?.statsByPath.get("src/c.ts")?.added).toBe(3);
  });

  test("diffAnnotationStore manages add/update/remove/send without allocating extra arrays", async () => {
    showDiffAnnotations("/repo");
    const a1: DiffAnnotation = {
      id: "ann-1",
      source: { messageId: "m1", startOffset: 0, endOffset: 11 },
      text: "rename x",
      where: { kind: "diff", root: "/repo", path: "src/a.ts", side: "additions", startLine: 4, endLine: 4 },
    };
    const a2: DiffAnnotation = {
      id: "ann-2",
      source: { messageId: "m2", startOffset: 0, endOffset: 11 },
      text: "inline y",
      where: { kind: "diff", root: "/repo", path: "src/b.ts", side: "additions", startLine: 9, endLine: 9 },
    };
    diffAnnotate({ op: "put", annotation: a1 });
    diffAnnotate({ op: "put", annotation: a2 });
    await Promise.resolve();
    expect(diffAnnotationStoreStats()).toEqual({ roots: 1, annotations: 2 });

    const beforeRemoveMissing = diffAnnotations.now();
    diffAnnotate({ op: "remove", id: "nonexistent" });
    await Promise.resolve();
    expect(diffAnnotations.now()).toEqual(beforeRemoveMissing);

    diffAnnotate({ op: "put", annotation: { ...a1, text: "rename x cleanly" } });
    await Promise.resolve();
    expect(diffAnnotations.now().find((a) => a.id === "ann-1")?.text).toBe("rename x cleanly");

    let sentCount = 0;
    const fakePage = {
      call: async (_op: string, payload: { annotations: readonly DiffAnnotation[] }) => {
        sentCount = payload.annotations.length;
        return { ok: true };
      },
    };
    const ok = await sendDiffAnnotations(fakePage as never, "chat-1", [a1]);
    await Promise.resolve();
    expect(ok).toBe(true);
    expect(sentCount).toBe(1);
    expect(diffAnnotations.now().map((a) => a.id)).toEqual(["ann-2"]);
  });

  test("hunkSummaries builds ordered refs and bounds concurrent summary requests", async () => {
    const fileDiff: SummaryFileDiff = {
      name: "src/app.ts",
      prevName: "src/app.ts",
      additionLines: ["a1\n", "a2\n", "a3\n"],
      deletionLines: ["d1\n", "d2\n", "d3\n"],
      hunks: [
        {
          additionStart: 1,
          additionCount: 1,
          deletionStart: 1,
          deletionCount: 1,
          hunkContent: [{ type: "change", deletions: 1, deletionLineIndex: 0, additions: 1, additionLineIndex: 0 }],
        },
        {
          additionStart: 2,
          additionCount: 1,
          deletionStart: 2,
          deletionCount: 1,
          hunkContent: [{ type: "change", deletions: 1, deletionLineIndex: 1, additions: 1, additionLineIndex: 1 }],
        },
        {
          additionStart: 3,
          additionCount: 1,
          deletionStart: 3,
          deletionCount: 1,
          hunkContent: [{ type: "change", deletions: 1, deletionLineIndex: 2, additions: 1, additionLineIndex: 2 }],
        },
      ],
    };
    const refs = hunkRefs("item-1", fileDiff);
    expect(refs).toHaveLength(3);
    expect(refs.map((r) => r.index)).toEqual([0, 1, 2]);

    let active = 0;
    let peak = 0;
    const resolvers: Array<() => void> = [];
    const store = new SummaryStore(
      async (_path, patch) =>
        new Promise<string>((resolve) => {
          active += 1;
          peak = Math.max(peak, active);
          resolvers.push(() => {
            active -= 1;
            resolve(`summary:${patch.slice(0, 12)}`);
          });
        }),
    );

    let notifications = 0;
    const unsub = store.subscribe(refs[0]!.key, () => {
      notifications += 1;
    });
    store.want(refs);
    expect(peak).toBe(2);
    expect(store.get(refs[0]!.key).kind).toBe("loading");

    while (resolvers.length > 0) {
      resolvers.shift()!();
      await Promise.resolve();
      await Promise.resolve();
    }
    expect(store.get(refs[0]!.key).kind).toBe("ready");
    expect(store.get(refs[2]!.key).kind).toBe("ready");
    expect(notifications).toBeGreaterThan(0);
    unsub();
  });

  test("runbook handles fenceLanguage, session continuations, risk analysis, and prompt fencing", () => {
    expect(fenceLanguage("bash")).toBe("bash");
    expect(fenceLanguage('{.zsh, title="demo"}')).toBe("zsh");
    expect(fenceLanguage("{sh}")).toBe("sh");
    expect(fenceLanguage("{}")).toBe("");

    expect(runnableCommand("console", "$ echo hi \\\n> world\noutput line\n$ ls")).toBe("echo hi \\\nworld\nls");
    expect(runAsks("echo hello")).toBe(false);
    expect(runAsks("rm -rf /tmp/demo")).toBe(true);
    expect(runAsks("git push \\\n  --force")).toBe(true);
    expect(stepRisks("echo $API_KEY", "Choose either staging or prod")).toEqual(["credentials", "decision"]);

    const steps = runbookSteps([
      {
        section: "Deploy",
        lead: "Only when checks pass",
        language: "bash",
        text: "echo ```inside``` && rm -rf dist",
        line: 12,
      },
    ]);
    expect(steps).toHaveLength(1);
    expect(steps[0]?.risks).toEqual(["destructive", "decision"]);
    const prompt = runbookPrompt("docs/runbook.md", steps);
    expect(prompt).toContain("````bash");
    expect(prompt).toContain("ASK FIRST (destructive, a decision in the doc)");
  });

  test("obsidian wikilinkHref and imageSize parse paths, anchors, and dimensions", () => {
    expect(wikilinkHref("Design Notes#Section One!")).toBe("Design%20Notes.md#section-one");
    expect(wikilinkHref("diagram.png")).toBe("diagram.png");
    expect(wikilinkHref("#Local Heading")).toBe("#local-heading");
    expect(imageSize("300")).toEqual({ width: 300, height: undefined });
    expect(imageSize("300x200")).toEqual({ width: 300, height: 200 });
    expect(imageSize(undefined)).toEqual({});
    expect(imageSize("wide")).toEqual({});
  });

  test("sourceMap front matter, alignment (LCS & identity patience), and minimal-change serialization", () => {
    const yaml = "\ufeff---\ntitle: Demo\n---\n\nBody\n";
    const len = frontMatterLength(yaml);
    expect(len).toBe(21);
    expect(splitFrontMatter(yaml.slice(0, len))).toEqual({ fence: "---", body: "title: Demo" });

    const toml = "+++\nkey = 1\n+++\n";
    expect(splitFrontMatter(toml)).toEqual({ fence: "+++", body: "key = 1" });

    const n1 = fakeNode("paragraph", "one");
    const n2 = fakeNode("paragraph", "two");
    const n3 = fakeNode("paragraph", "three");
    const n2Edited = fakeNode("paragraph", "two-edited");
    expect(alignNodes([n1, n2, n3], [n1, n2Edited, n3])).toEqual([0, -1, 2]);

    // Exercise the > LCS_MAX_CELLS identity patience path (1030 * 1030 > 1<<20)
    const bigBase: ProseNode[] = [];
    for (let i = 0; i < 1030; i += 1) bigBase.push(fakeNode("paragraph", `p${i}`));
    const bigCurr = bigBase.slice();
    bigCurr[0] = fakeNode("paragraph", "head-edit");
    bigCurr[1029] = fakeNode("paragraph", "tail-edit");
    const bigMatch = alignNodes(bigBase, bigCurr);
    expect(bigMatch[0]).toBe(-1);
    expect(bigMatch[1]).toBe(1);
    expect(bigMatch[1028]).toBe(1028);
    expect(bigMatch[1029]).toBe(-1);

    const text = "one\n\n\ntwo\n\nthree\n";
    const map: SourceMap = {
      text,
      blocks: [
        { start: 0, end: 3, nodes: [n1] },
        { start: 6, end: 9, nodes: [n2] },
        { start: 11, end: 16, nodes: [n3] },
      ],
    };
    const next = serializeWithSourceMap(map, [n1, n2Edited, n3], () => "two-edited\n");
    expect(next.text).toBe("one\n\n\ntwo-edited\n\nthree\n");
  });

  test("setupModel computes lead agent rank, lazy classic formatting, nextStep, and setupProgress", () => {
    const strings = cardStrings(["en"]);
    const state: SetupState = {
      agents: [
        { id: "codex", name: "Codex", state: "missing" },
        { id: "claude", name: "Claude Code", state: "signedOut" },
      ],
      account: { signedIn: true, email: "dev@example.com" },
      cli: "installed",
      classic: {
        workspaces: 4,
        app: "cmux",
        savedAt: 1_700_000_000_000,
        resumes: true,
        answered: "imported",
      },
      look: { textSize: null, density: "default", body: 13 },
    };

    const steps = setupSteps(state, strings);
    expect(steps.map((s) => s.id)).toEqual(["classic", "agents", "account", "cli", "look"]);
    expect(steps[0]?.done).toBe(true);
    expect(steps[1]?.action?.run).toEqual({ kind: "signInAgent", id: "claude" });
    expect(nextStep(steps)?.id).toBe("agents");
    expect(setupProgress(steps)).toEqual({ done: 3, total: 4 });

    const chiefSteps = setupSteps({ ...state, forChief: true }, strings);
    expect(chiefSteps.map((s) => s.id)).toEqual(["classic", "agents"]);
  });
});
