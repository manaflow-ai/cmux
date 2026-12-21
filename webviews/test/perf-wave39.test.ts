import { describe, expect, test } from "bun:test";
import { fuzzyFilter, fuzzyScore } from "../src/viewer-empty/fuzzy";
import { fuzzyIndices, mentionItems } from "../src/agent-session/acpmux/mentionItems";
import {
  buildTree,
  childrenOf,
  dropInto,
  dropOnRow,
  isWithin,
  moveOps,
  topmost,
  type DropPlace,
  type Tree,
} from "../src/pages/bookmarks/model";
import { ROOTS, type Bookmark, type BookmarkOp } from "../src/pages/bookmarks/types";
import {
  cloudMachineForRegistry,
  cloudMachinesFromReply,
  cloudTeamsFromReply,
  refreshCloudMachines,
  reloadCloudAccountForTest,
  routeCloudMachines,
} from "../src/agent-session/acpmux/cloudMachines";

function mulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

// Reference unoptimized implementations matching HEAD before Wave #39.

function isWordStartRef(name: string, index: number): boolean {
  const before = name[index - 1];
  const char = name[index];
  if (before === undefined) return true;
  if ("-_. /".includes(before)) return true;
  return before === before.toLowerCase() && char !== char!.toLowerCase();
}

function fuzzyScoreRef(query: string, name: string): number | null {
  if (query === "") return 0;
  const q = query.toLowerCase();
  const n = name.toLowerCase();
  if (n.startsWith(q)) return 1000 + (q.length === n.length ? 100 : 0) - n.length;
  let score = 0;
  let from = 0;
  let previous = -2;
  for (const char of q) {
    const index = n.indexOf(char, from);
    if (index < 0) return null;
    if (index === previous + 1) score += 8;
    if (index === 0 || isWordStartRef(name, index)) score += 12;
    score -= Math.min(index - from, 6);
    previous = index;
    from = index + 1;
  }
  const contiguous = n.indexOf(q);
  if (contiguous >= 0) score += 40 - Math.min(contiguous, 20);
  return score - n.length / 100;
}

function fuzzyFilterRef<T>(items: readonly T[], query: string, name: (item: T) => string): T[] {
  if (query === "") return [...items];
  const wanted = query.toLowerCase();
  const prefix: T[] = [];
  const scored: Array<{ item: T; score: number; index: number }> = [];
  items.forEach((item, index) => {
    if (name(item).toLowerCase().startsWith(wanted)) return void prefix.push(item);
    const score = fuzzyScoreRef(query, name(item));
    if (score != null) scored.push({ item, score, index });
  });
  scored.sort((a, b) => b.score - a.score || a.index - b.index);
  return [...prefix, ...scored.map((entry) => entry.item)];
}

function fuzzyIndicesRef(query: string, text: string): number[] | undefined {
  const fold = (value: string) => {
    let out = "";
    const at: number[] = [];
    let index = 0;
    for (const char of value) {
      const lower = char.toLowerCase();
      out += lower;
      for (let unit = 0; unit < lower.length; unit++) at.push(index);
      index += char.length;
    }
    return { text: out, at };
  };
  const unfold = (raw: string, f: { at: number[] }, start: number, end: number, out: Set<number>) => {
    for (let unit = start; unit < end; unit++) {
      const first = f.at[unit]!;
      out.add(first);
      if (raw.codePointAt(first)! > 0xffff) out.add(first + 1);
    }
  };
  const q = fold(query).text;
  if (!q) return [];
  const t = fold(text);
  const out = new Set<number>();
  const at = t.text.indexOf(q);
  if (at >= 0) {
    unfold(text, t, at, at + q.length, out);
    return [...out].sort((a, b) => a - b);
  }
  let from = 0;
  for (const char of q) {
    const index = t.text.indexOf(char, from);
    if (index < 0) return undefined;
    unfold(text, t, index, index + char.length, out);
    from = index + char.length;
  }
  return [...out].sort((a, b) => a - b);
}

function topmostRef(tree: Tree, ids: Iterable<string>): string[] {
  const chosen = new Set([...ids].filter((id) => tree.nodes.has(id)));
  const roots = [...chosen].filter((id) => {
    for (let up = tree.nodes.get(id)?.parent; up !== undefined; up = tree.nodes.get(up)?.parent) {
      if (chosen.has(up)) return false;
    }
    return true;
  });
  const order = new Map<string, number>();
  let next = 0;
  const visit = (parent: string) => {
    for (const node of childrenOf(tree, parent)) {
      order.set(node.id, next++);
      if (node.kind === "folder") visit(node.id);
    }
  };
  for (const root of ROOTS) visit(root);
  return [...roots].sort((a, b) => (order.get(a) ?? 0) - (order.get(b) ?? 0));
}

function dropIntoRef(tree: Tree, dragged: readonly string[], folder: string): DropPlace | null {
  if (dragged.length === 0 || dragged.some((id) => isWithin(tree, folder, id))) return null;
  const moving = new Set(dragged);
  return { parent: folder, index: childrenOf(tree, folder).filter((node) => !moving.has(node.id)).length };
}

function dropOnRowRef(tree: Tree, dragged: readonly string[], target: Bookmark): DropPlace | null {
  if (dragged.length === 0 || dragged.includes(target.id)) return null;
  if (target.kind === "folder") {
    const into = dropIntoRef(tree, dragged, target.id);
    if (into) return into;
  }
  if (dragged.some((id) => isWithin(tree, target.parent, id))) return null;
  const moving = new Set(dragged);
  const siblings = childrenOf(tree, target.parent).filter((node) => !moving.has(node.id));
  return { parent: target.parent, index: siblings.findIndex((node) => node.id === target.id) };
}

function moveOpsRef(tree: Tree, dragged: readonly string[], place: DropPlace): BookmarkOp[] {
  const moving = topmostRef(tree, dragged);
  const others = childrenOf(tree, place.parent)
    .map((node) => node.id)
    .filter((id) => !moving.includes(id));
  const anchor = others[place.index];
  let current = childrenOf(tree, place.parent).map((node) => node.id);
  const ops: BookmarkOp[] = [];
  let previous: string | undefined;
  for (const id of moving) {
    const rest = current.filter((other) => other !== id);
    const index =
      previous !== undefined ? rest.indexOf(previous) + 1 : anchor !== undefined ? rest.indexOf(anchor) : rest.length;
    const node = tree.nodes.get(id);
    if (!(node?.parent === place.parent && current.indexOf(id) === index)) {
      ops.push({ op: "move", bookmark: id, parent: place.parent, index });
    }
    current = [...rest.slice(0, index), id, ...rest.slice(index)];
    previous = id;
  }
  return ops;
}

describe("perf-wave39: viewer-empty/fuzzy.ts parity", () => {
  test("fuzzyScore and fuzzyFilter match reference across ASCII, camelCase, non-contiguous, and Unicode inputs", () => {
    const names = [
      "a_ab",
      "ab_cd",
      "useSearchIndex.tsx",
      "CamelCaseFile.ts",
      "ALLCAPS_NAME.md",
      "src/pages/bookmarks/model.ts",
      "webviews/src/viewer-empty/fuzzy.ts",
      "README.md",
      "c2",
      "c10",
      "İstanbulGuide.md",
      "CaféLatte.txt",
      "😀rocket_launch.png",
      "foo-bar_baz.qux",
      "a",
      "",
    ];
    const queries = [
      "",
      "a",
      "ab",
      "usi",
      "ccf",
      "model",
      "fuzzy",
      "c",
      "book",
      "ac",
      "café",
      "istanbul",
      "😀r",
      "fbg",
      "zzz",
    ];
    for (const q of queries) {
      for (const n of names) {
        expect(fuzzyScore(q, n)).toBe(fuzzyScoreRef(q, n));
      }
      expect(fuzzyFilter(names, q, (x) => x)).toEqual(fuzzyFilterRef(names, q, (x) => x));
    }
  });
});

describe("perf-wave39: mentionItems.ts fuzzyIndices, folderItems, and harnessItems parity", () => {
  test("fuzzyIndices matches reference across ASCII, non-ASCII, Turkish İ, and emoji surrogate pairs", () => {
    const texts = [
      "src/pages/bookmarks/model.ts",
      "CamelCaseComponent",
      "İstanbul/Café/README.md",
      "hello 😀 world 🚀",
      "a_b_c_d",
      "",
    ];
    const queries = ["", "src", "pbm", "ccc", "mod", "café", "😀w", "🚀", "i", "zzz"];
    for (const q of queries) {
      for (const t of texts) {
        expect(fuzzyIndices(q, t)).toEqual(fuzzyIndicesRef(q, t));
      }
    }
  });

  test("mentionItems ranks folders, extensions, and harnesses cleanly without split/join regressions", () => {
    const items = mentionItems({
      query: "model",
      files: [
        { path: "webviews/src/pages/bookmarks/model.ts", matches: [29, 30, 31, 32, 33] },
        { path: "webviews/src/model/index.ts", matches: [13, 14, 15, 16, 17] },
        { path: "README.md", matches: [] },
        { path: "/leading/model/file.ts", matches: [9, 10, 11, 12, 13] },
      ],
      harnesses: [
        { id: "model-agent", name: "Model Helper", kind: "claude", pickable: true, models: [] },
        { id: "claude", name: "Claude", kind: "claude", pickable: true, models: [] },
      ] as never,
      extension: [
        { app: "github", prefix: "pr", id: "1", label: "Model PR #1", insert: "@pr:1" },
        { app: "github", prefix: "pr", id: "2", label: "Other PR #2", insert: "@pr:2" },
      ] as never,
    });
    expect(items.some((it) => it.kind === "folder" && it.path === "webviews/src/model")).toBe(true);
    expect(items.some((it) => it.kind === "folder" && it.path === "/leading/model")).toBe(true);
    expect(items.some((it) => it.kind === "harness" && it.harnessId === "model-agent")).toBe(true);
    expect(items.some((it) => it.kind === "extension")).toBe(true);
  });
});

describe("perf-wave39: pages/bookmarks/model.ts differential parity", () => {
  test("topmost, dropInto, dropOnRow, and moveOps match reference across 60 randomized bookmark trees", () => {
    const rng = mulberry32(39_001);
    for (let trial = 0; trial < 60; trial += 1) {
      const nodes: Bookmark[] = [];
      const folders: string[] = [...ROOTS];
      const count = 15 + Math.floor(rng() * 35);
      for (let i = 0; i < count; i += 1) {
        const parent = folders[Math.floor(rng() * folders.length)]!;
        const isFolder = i < 6 || rng() < 0.25;
        const id = `bm-${i}`;
        nodes.push({
          id,
          parent,
          kind: isFolder ? "folder" : "url",
          title: `Node ${i}`,
          ...(isFolder ? {} : { url: `https://example.com/${i}` }),
          index: i,
          browser_profile_id: "default",
          created_ms: 1_700_000_000_000,
        });
        if (isFolder) folders.push(id);
      }
      const tree = buildTree(nodes);
      const allIds = nodes.map((n) => n.id);

      for (let op = 0; op < 6; op += 1) {
        const pickCount = 1 + Math.floor(rng() * Math.min(8, allIds.length));
        const dragged: string[] = [];
        for (let k = 0; k < pickCount; k += 1) {
          dragged.push(allIds[Math.floor(rng() * allIds.length)]!);
        }
        expect(topmost(tree, dragged)).toEqual(topmostRef(tree, dragged));

        const targetFolder = folders[Math.floor(rng() * folders.length)]!;
        const into = dropInto(tree, dragged, targetFolder);
        expect(into).toEqual(dropIntoRef(tree, dragged, targetFolder));
        if (into) {
          expect(moveOps(tree, dragged, into)).toEqual(moveOpsRef(tree, dragged, into));
        }

        const targetRow = nodes[Math.floor(rng() * nodes.length)]!;
        const onRow = dropOnRow(tree, dragged, targetRow);
        expect(onRow).toEqual(dropOnRowRef(tree, dragged, targetRow));
        if (onRow) {
          expect(moveOps(tree, dragged, onRow)).toEqual(moveOpsRef(tree, dragged, onRow));
        }
      }
    }
  });
});

describe("perf-wave39: cloudMachines.ts typed equality preserves identity on unchanged replies", () => {
  test("keeps published machine object identity when identical reply arrives and updates on nested size diff", async () => {
    reloadCloudAccountForTest();
    try {
      let currentReply = {
        signedIn: true,
        loaded: true,
        machines: [
          {
            id: "m-1",
            name: "alpha",
            stage: "ready",
            evictAt: 5000,
            size: { cpu: 4, memoryMb: 8192 },
            cloudRegistryId: "reg-1",
          },
          { id: "m-2", name: "beta", stage: "paused", cloudRegistryId: "reg-2" },
        ],
        team: { id: "t-1", name: "Core" },
        teams: [
          { id: "t-1", name: "Core", personal: false },
          { id: "t-2", name: "Personal", personal: true },
        ],
      };
      routeCloudMachines(async () => structuredClone(currentReply));

      await refreshCloudMachines();
      const firstReg1 = cloudMachineForRegistry("reg-1");
      expect(firstReg1?.size?.cpu).toBe(4);

      // Identical reply as fresh objects -> published list keeps exact object identity.
      await refreshCloudMachines();
      expect(cloudMachineForRegistry("reg-1")).toBe(firstReg1);

      // Mutating a nested machine size field replaces published list.
      currentReply = structuredClone(currentReply);
      currentReply.machines[0]!.size!.cpu = 8;
      await refreshCloudMachines();
      const updatedReg1 = cloudMachineForRegistry("reg-1");
      expect(updatedReg1).not.toBe(firstReg1);
      expect(updatedReg1?.size?.cpu).toBe(8);

      expect(cloudMachinesFromReply(currentReply).length).toBe(2);
      expect(cloudTeamsFromReply(currentReply.team, currentReply.teams).find((t) => t.active)?.id).toBe("t-1");
    } finally {
      routeCloudMachines(undefined);
      reloadCloudAccountForTest();
    }
  });
});
