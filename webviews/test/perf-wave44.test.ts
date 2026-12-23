import { describe, expect, test } from "bun:test";
import { alignNodes, sameBlock } from "../src/pages/markdown/sourceMap";
import {
  fold,
  keepUnchanged as stashKeepUnchanged,
  matchGroups,
  parseOneTab,
  stashList,
  visibleGroups,
} from "../src/pages/stash/model";
import type { StashGroup } from "../src/pages/stash/types";
import {
  rememberHarnessIcons,
  subscribeHarnessIcons,
  type HarnessIconSpec,
} from "../src/agent-session/shared/harnessIcons";
import { configureQuickActions, quickActions } from "../src/agent-session/acpmux/header/quickActions";
import { diff as appearanceDiff, sameState, type TargetState } from "../src/pages/settings/appearanceHistory";
import { ArtifactsStore } from "../src/pages/artifacts/store";
import { ArtifactsOps, type ArtifactCommit } from "../src/pages/artifacts/types";
import type { PageClient } from "../src/pages/shared/pageClient";

function makeNode(opts: {
  type?: string;
  isText?: boolean;
  text?: string;
  attrs?: Record<string, unknown>;
  children?: any[];
}): any {
  const children = opts.children ?? [];
  return {
    type: opts.type ?? "paragraph",
    isText: opts.isText ?? false,
    text: opts.text,
    marks: [],
    attrs: opts.attrs ?? {},
    childCount: children.length,
    child: (i: number) => children[i],
  };
}

describe("Wave 44: markdown/sourceMap sameBlock & alignNodes", () => {
  test("ignores derived id attr, compares nested attrs with JSON parity, and handles extra keys", () => {
    const t1 = makeNode({ type: "text", isText: true, text: "Hello" });
    const t2 = makeNode({ type: "text", isText: true, text: "Hello" });
    const a = makeNode({
      type: "heading",
      attrs: { id: "a", level: 2, meta: { x: 1, opt: undefined } },
      children: [t1],
    });
    const b = makeNode({ type: "heading", attrs: { id: "b", level: 2, meta: { x: 1 } }, children: [t2] });
    expect(sameBlock(a, b)).toBe(true);

    const c = makeNode({ type: "heading", attrs: { id: "c", level: 3, meta: { x: 1 } }, children: [t2] });
    expect(sameBlock(a, c)).toBe(false);

    // Extra null attr on b (missing on a) must return false (JSON.stringify(undefined) !== JSON.stringify(null))
    const d = makeNode({ type: "heading", attrs: { id: "d", level: 2, meta: { x: 1 }, extra: null }, children: [t2] });
    expect(sameBlock(a, d)).toBe(false);

    // Extra undefined attr on b matches missing attr on a
    const e = makeNode({
      type: "heading",
      attrs: { id: "e", level: 2, meta: { x: 1 }, extra: undefined },
      children: [t2],
    });
    expect(sameBlock(a, e)).toBe(true);

    expect(alignNodes([a, c], [b, c])).toEqual([0, 1]);
  });
});

describe("Wave 44: stash/model", () => {
  test("fold ASCII fast path + diacritic folding, parseOneTab UTF-8 capping, matchGroups, visibleGroups, keepUnchanged", () => {
    expect(fold("Hello World 123")).toBe("hello world 123");
    expect(fold("Café Résumé")).toBe("cafe resume");

    // Multi-byte UTF-8 title > 1024 bytes is truncated on code point boundary
    const longEmoji = "😀".repeat(300); // 1200 UTF-8 bytes
    const imported = parseOneTab(`https://example.com | ${longEmoji}\nhttps://other.test | Short`);
    expect(imported.length).toBe(1);
    expect(imported[0]!.tabs.length).toBe(2);
    expect(new TextEncoder().encode(imported[0]!.tabs[0]!.title!).length).toBeLessThanOrEqual(1024);
    expect(imported[0]!.tabs[1]!.title).toBe("Short");

    const g1: StashGroup = {
      id: "g1",
      name: "Work",
      created_at_ms: 1000,
      members: [
        { id: "m1", kind: "tab", title: "Café Docs", url: "https://docs.example" },
        { id: "m2", kind: "workspace", name: "API", tabs: [{ title: "Swagger", url: "https://api.example" }] },
      ],
    };
    expect(matchGroups([g1], "cafe").map((g) => g.members.map((m) => m.id))).toEqual([["m1"]]);
    expect(matchGroups([g1], "swagger").map((g) => g.members.map((m) => m.id))).toEqual([["m2"]]);
    expect(visibleGroups([g1], new Set(["g1/m1"]))[0]!.members.map((m) => m.id)).toEqual(["m2"]);
    expect(stashList([g1], [g1]).rows).toBe(2);

    const g1Clone = structuredClone(g1);
    const kept = stashKeepUnchanged([g1], [g1Clone]);
    expect(kept[0]).toBe(g1);

    const g1Renamed = { ...structuredClone(g1), name: "Renamed" };
    const afterRename = stashKeepUnchanged([g1], [g1Renamed]);
    expect(afterRename[0]).not.toBe(g1);
    expect(afterRename[0]!.members[0]).toBe(g1.members[0]);
  });
});

describe("Wave 44: artifacts/store keepUnchanged", () => {
  test("preserves unchanged commit objects and replaces commits when trailers or paths change", async () => {
    const commit1: ArtifactCommit = {
      sha: "abc123",
      parents: ["p0"],
      message: "save",
      authorName: "Alice",
      time: 1000,
      trailers: { session: "s1", machine: "m1", harness: "claude" },
      paths: ["a.md"],
    };
    let headSha = "h1";
    let currentCommits: ArtifactCommit[] = [commit1];
    const client: PageClient = {
      call: async (op: string) => {
        if (op === ArtifactsOps.tree) {
          return { ref: "main", sha: headSha, entries: [{ name: "a.md", path: "a.md", type: "blob", size: 2 }] };
        }
        if (op === ArtifactsOps.file) {
          return { path: "a.md", size: 2, contentType: "text/markdown", commit: headSha, content: "hi" };
        }
        if (op === ArtifactsOps.history) {
          return { commits: currentCommits };
        }
        return {};
      },
      watch: async () => () => {},
    } as unknown as PageClient;

    const store = new ArtifactsStore(client);
    await store.start();
    expect(store.getSnapshot().history[0]).toBe(commit1);

    // Refresh at a new head with structurally identical commit keeps the same object reference
    headSha = "h2";
    currentCommits = [structuredClone(commit1)];
    await store.start();
    expect(store.getSnapshot().history[0]).toBe(commit1);

    // Refresh with changed trailers.harness replaces the commit object
    headSha = "h3";
    currentCommits = [{ ...structuredClone(commit1), trailers: { ...commit1.trailers, harness: "codex" } }];
    await store.start();
    expect(store.getSnapshot().history[0]).not.toBe(commit1);
    expect(store.getSnapshot().history[0]!.trailers.harness).toBe("codex");
  });
});

describe("Wave 44: shared/harnessIcons, header/quickActions, settings/appearanceHistory", () => {
  test("rememberHarnessIcons compares all 6 HarnessIconSpec variants without JSON.stringify", () => {
    let fires = 0;
    const unsub = subscribeHarnessIcons(() => {
      fires += 1;
    });
    const specs: { id: string; iconSpec: HarnessIconSpec }[] = [
      { id: "w44-brand", iconSpec: { kind: "brand", brand: "claude", source: "id" } },
      { id: "w44-glyph", iconSpec: { kind: "glyph", name: "terminal", source: "default" } },
      { id: "w44-emoji", iconSpec: { kind: "emoji", text: "🚀", source: "profile" } },
      { id: "w44-symbol", iconSpec: { kind: "symbol", name: "star", text: "S", hue: 120, source: "profile" } },
      { id: "w44-image", iconSpec: { kind: "image", mime: "image/png", data: "AAAA", source: "session" } },
      { id: "w44-mono", iconSpec: { kind: "monogram", text: "AB", hue: 40, source: "default" } },
    ];
    rememberHarnessIcons(specs);
    expect(fires).toBe(1);
    // Cloned identical specs must NOT notify
    rememberHarnessIcons(specs.map((s) => ({ id: s.id, iconSpec: { ...s.iconSpec } })));
    expect(fires).toBe(1);
    // Changing image data notifies
    rememberHarnessIcons([
      { id: "w44-image", iconSpec: { kind: "image", mime: "image/png", data: "BBBB", source: "session" } },
    ]);
    expect(fires).toBe(2);
    unsub();
  });

  test("configureQuickActions and appearanceHistory.sameState/diff parity", () => {
    configureQuickActions({ quickActions: ["changes", { id: "terminal", mode: "open" }] });
    const snap = quickActions();
    configureQuickActions({ quickActions: ["changes", { id: "terminal", mode: "open" }] });
    expect(quickActions()).toBe(snap);

    const a: TargetState = { kind: "setting", key: "k1", customized: true, value: { x: 1, opt: undefined } };
    const b: TargetState = { kind: "setting", key: "k1", customized: true, value: { x: 1 } };
    const c: TargetState = { kind: "setting", key: "k1", customized: true, value: { x: 2 } };
    expect(sameState(a, b)).toBe(true);
    expect(sameState(a, c)).toBe(false);
    expect(appearanceDiff([a], [b])).toEqual([]);
    expect(appearanceDiff([a], [c]).length).toBe(1);
  });
});
