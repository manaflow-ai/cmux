import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { pushWidestLine, widestLines, type FitLine } from "../src/agent-session/acpmux/folderFit";
import { keptRows, shownRows, type RowBlock } from "../src/agent-session/acpmux/folderRows";
import {
  groupByRepo,
  shownRepoRows,
  shownRepoRowsScan,
  type ProjectRepo,
  type RepoFolder,
} from "../src/agent-session/acpmux/projectRepos";

describe("project picker hot-path differential invariants", () => {
  test("pushWidestLine matches widestLines on varied lengths, kinds, duplicates, and bounds", () => {
    const kinds: FitLine["kind"][] = ["row", "count", "worktree", "lock"];
    let seed = 0x51a7f31;
    const nextInt = (max: number) => {
      seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
      return seed % max;
    };
    for (let trial = 0; trial < 80; trial += 1) {
      const count = nextInt(40);
      const keep = nextInt(9);
      const lines: FitLine[] = [];
      for (let i = 0; i < count; i += 1) {
        const len = nextInt(32);
        const text = `p${nextInt(8)}_` + "x".repeat(len);
        const kind = kinds[nextInt(kinds.length)]!;
        lines.push({ text, kind });
      }
      const streamed: FitLine[] = [];
      for (const line of lines) pushWidestLine(streamed, line.text, line.kind, keep);
      expect(streamed).toEqual(widestLines(lines, keep));
    }
  });

  test("shownRows + keptRows fast path matches cloned non-identical blocks across edge cases", () => {
    const cases: { blocks: RowBlock[]; current?: string }[] = [
      { blocks: [] },
      {
        blocks: [
          { key: "a", rows: ["/a", "/a/wt1", "/a/wt2"], ids: ["/a", "/a/wt1", "/a/wt2"] },
          { key: "b", rows: ["/b"], ids: ["/b"] },
          { key: "c", rows: ["/c", "/c/wt"], ids: ["/c", "/c/wt"] },
        ],
        current: "/b",
      },
      // Duplicate ids across blocks must disable the fast path and match full keptRows semantics.
      {
        blocks: [
          { key: "a", rows: ["/a"], ids: ["/shared"] },
          { key: "b", rows: ["/b"], ids: ["/shared"] },
        ],
      },
      // Empty ids must disable the fast path.
      {
        blocks: [
          { key: "a", rows: ["/a"], ids: [] },
          { key: "b", rows: ["/b"], ids: ["/b"] },
        ],
        current: "/a",
      },
      // Duplicate row values must disable the fast path.
      {
        blocks: [{ key: "a", rows: ["/a", "/a"], ids: ["/a"] }],
      },
    ];
    for (const { blocks, current } of cases) {
      const snap = shownRows(blocks, "f");
      const fast = keptRows(snap, blocks, current);
      const slowSnap = { places: snap.places, rows: snap.rows, folds: snap.folds };
      const slow = keptRows(slowSnap, blocks, current);
      expect(fast).toEqual(slow);
    }
    // Mutating / arriving blocks later falls through to keptRows ordering.
    const initial: RowBlock[] = [
      { key: "a", rows: ["/a", "/a/wt1", "/a/wt2"], ids: ["/a", "/a/wt1", "/a/wt2"] },
      { key: "b", rows: ["/b"], ids: ["/b"] },
    ];
    const snap = shownRows(initial, "f");
    const updated: RowBlock[] = [
      { key: "b", rows: ["/b"], ids: ["/b"] },
      { key: "a", rows: ["/a", "/a/wt2", "/a/wt1", "/a/wt3"], ids: ["/a", "/a/wt1", "/a/wt2", "/a/wt3"] },
      { key: "c", rows: ["/c"], ids: ["/c"] },
      { key: "d", rows: ["/d"], ids: ["/d"] },
    ];
    expect(keptRows(snap, updated, "/d")).toEqual(["/a", "/a/wt1", "/a/wt2", "/b", "/d"]);
  });

  test("shownRepoRows prefix-narrowing cache matches shownRepoRowsScan across forward, backspace, multi-word, and eviction sequences", () => {
    const folders: RepoFolder[] = [];
    for (let i = 0; i < 60; i += 1) {
      const name = i % 3 === 0 ? `cmux-${i}` : i % 3 === 1 ? `atlas-${i}` : `web-${i}`;
      const root = `/Users/dev/Projects/${name}`;
      const repo: ProjectRepo = { root, top: root, name, github: `acme/${name}`, branch: "main" };
      folders.push({ id: root, label: name, repo });
      if (i % 2 === 0) {
        const wt1 = `/Users/dev/checkouts/${name}/lane-sidebar-${i}`;
        const wt2 = `/Users/dev/checkouts/${name}/fix-picker-${i}`;
        folders.push({ id: wt1, label: `lane-sidebar-${i}`, repo: { ...repo, top: wt1, branch: `lane/sidebar-${i}` } });
        folders.push({ id: wt2, label: `fix-picker-${i}`, repo: { ...repo, top: wt2, branch: `fix/picker-${i}` } });
      }
    }
    const groups = groupByRepo(folders, folders[1]?.id, "main");
    const emptyExpanded = new Set<string>();
    const someExpanded = new Set<string>([groups[0]!.key, groups[2]!.key]);
    const sequence = [
      "",
      "c",
      "cm",
      "cmu",
      "cmux",
      "cmux ",
      "cmux s",
      "cmux si",
      "cmux sid",
      "cmux side",
      "cmux sid",
      "cmux s",
      "cmux",
      "cmu",
      "a",
      "at",
      "atl",
      "atlas f",
      "atlas fix",
      "picker",
      "picker 1",
      "picker 12",
      "zzz-no-match",
      "zzz-no-match-more",
      "CMUX SIDEBAR",
      "  side   cmux  ",
      "",
    ];
    for (const q of sequence) {
      expect(shownRepoRows(groups, q, emptyExpanded)).toEqual(shownRepoRowsScan(groups, q, emptyExpanded));
      expect(shownRepoRows(groups, q, someExpanded)).toEqual(shownRepoRowsScan(groups, q, someExpanded));
    }
  });

  test("Combobox imports popupSurface.css so standalone virtualized lists keep flex column layout", () => {
    const combobox = readFileSync(join(import.meta.dir, "../src/ui/Combobox.tsx"), "utf8");
    expect(combobox).toContain('import "./popupSurface.css";');
  });
});
