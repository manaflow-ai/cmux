import { describe, expect, test } from "bun:test";
import {
  mergeFirstPage,
  projectGroups,
  watchable,
  type AllChatsRow,
} from "../src/agent-session/acpmux/newtab/allChatsListModel";
import {
  addGroup,
  addSeparator,
  deleteGroup,
  destinations,
  move,
  nodeAt,
  renameGroup,
  sameLayout,
  samePath,
  step,
  toggleHidden,
  visibleRows,
  within,
} from "../src/pages/settings/menuLayouts";
import { environmentSection } from "../src/agent-session/acpmux/session-info/native/environment";
import { NativeInfoActions } from "../src/agent-session/acpmux/session-info/native/model";
import type { MenuLayout } from "../src/pages/settings/ops";

describe("Wave 141 120Hz perf optimizations", () => {
  test("allChatsListModel mergeFirstPage, projectGroups, and watchable preserve exact semantics", () => {
    const a: AllChatsRow = {
      key: "claude-code:1",
      harness: "claude-code",
      title: "A",
      cwd: "/Users/dev/app/",
      updatedAt: 300,
    };
    const b: AllChatsRow = { key: "codex:2", harness: "codex", title: "B", cwd: "/Users/dev/app/", updatedAt: 200 };
    const c: AllChatsRow = { key: "amp:3", harness: "amp", title: "C", cwd: "/", updatedAt: 100 };
    const d: AllChatsRow = { key: "claude-code:4", harness: "claude-code", title: "D", updatedAt: 50 };

    expect(mergeFirstPage([], [b, c])).toEqual([b, c]);
    expect(mergeFirstPage([a], [])).toEqual([a]);
    expect(mergeFirstPage([a, b], [b, c, d]).map((r) => r.key)).toEqual([
      "claude-code:1",
      "codex:2",
      "amp:3",
      "claude-code:4",
    ]);

    const groups = projectGroups([a, c, b, d]);
    expect(groups.map((g) => ({ key: g.key, label: g.label, count: g.rows.length }))).toEqual([
      { key: "/Users/dev/app/", label: "app", count: 2 },
      { key: "/", label: "/", count: 1 },
      { key: "", label: undefined, count: 1 },
    ]);

    expect(watchable("claude-code:abc")).toBe(true);
    expect(watchable("codex:xyz")).toBe(true);
    expect(watchable("claude-code:")).toBe(false);
    expect(watchable("amp:123")).toBe(false);
  });

  test("menuLayouts move, step, toggleHidden, destinations, and sameLayout preserve tree invariants", () => {
    const base: MenuLayout = {
      items: ["a", { key: "group:1", title: "Tools", items: ["x", "y"] }, "b", "c"],
      hidden: ["x"],
    };

    expect(samePath([1, 0], [1, 0])).toBe(true);
    expect(samePath([1, 0], [1, 1])).toBe(false);
    expect(within([1, 0, 2], [1, 0])).toBe(true);
    expect(within([1], [1, 0])).toBe(false);

    // No-op move returns same layout reference
    expect(move(base, [0], [], 0)).toBe(base);
    expect(move(base, [0], [], 1)).toBe(base);
    // Cannot move folder into itself
    expect(move(base, [1], [1], 0)).toBe(base);

    // Move forward and backward within same container
    const movedFwd = move(base, [0], [], 3);
    expect(movedFwd.items.map((n) => (typeof n === "string" ? n : n.key))).toEqual(["group:1", "b", "a", "c"]);
    const movedBack = move(base, [3], [], 0);
    expect(movedBack.items.map((n) => (typeof n === "string" ? n : n.key))).toEqual(["c", "a", "group:1", "b"]);

    // Step and move across containers
    const stepped = step(base, [1, 0], 1);
    expect((nodeAt(stepped.items, [1]) as { items: unknown[] }).items).toEqual(["y", "x"]);

    // visibleRows propagates hidden flag
    const rows = visibleRows(base, new Set(["group:1"]));
    expect(
      rows.map((r) => ({ key: typeof r.node === "string" ? r.node : r.node.key, depth: r.depth, hidden: r.hidden })),
    ).toEqual([
      { key: "a", depth: 0, hidden: false },
      { key: "group:1", depth: 0, hidden: false },
      { key: "x", depth: 1, hidden: true },
      { key: "y", depth: 1, hidden: false },
      { key: "b", depth: 0, hidden: false },
      { key: "c", depth: 0, hidden: false },
    ]);

    // toggleHidden, addSeparator, addGroup, renameGroup, deleteGroup, destinations, sameLayout
    const unhidden = toggleHidden(base, "x");
    expect(unhidden.hidden).toEqual([]);
    const rehidden = toggleHidden(unhidden, "a");
    expect(rehidden.hidden).toEqual(["a"]);

    const withSep = addSeparator(base);
    expect(withSep.items[withSep.items.length - 1]).toBe("-");

    const added = addGroup(base, "More", "2");
    const renamed = renameGroup(added.layout, [4], "Extra");
    expect(destinations(renamed, [1], (f) => f.title ?? f.key)).toEqual([
      { path: [], trail: [] },
      { path: [4], trail: ["Extra"] },
    ]);

    const deleted = deleteGroup(base, [1]);
    expect(deleted.items).toEqual(["a", "x", "y", "b", "c"]);
    expect(sameLayout(base, { items: [...base.items], hidden: ["x"] })).toBe(true);
    expect(sameLayout(base, deleted)).toBe(false);
  });

  test("environmentSection builds branch URLs, filtered machinePlace menus, and failed move rows without extra arrays", async () => {
    const actions = new NativeInfoActions();
    const t = ((key: string, vars?: Record<string, unknown>) =>
      vars ? `${key}:${JSON.stringify(vars)}` : key) as Parameters<typeof environmentSection>[2];
    const opened: string[] = [];
    const pinned: string[] = [];

    const section = environmentSection(
      {
        summary: { sessionId: "s1", branch: "feat/my branch#1", cwd: "/tmp/repo" },
        repository: "org/repo",
        machineName: "local-mac",
        machineMoves: true,
        onOpenUrl: (url) => opened.push(url),
        cloud: {
          view: { lit: false, pin: "local", at: "local", used: 0, total: 0 },
          modes: ["local", "auto", "cloud"],
          setPin: (pin) => pinned.push(pin),
          move: {
            state: "failed",
            direction: "toCloud",
            to: "Cloud",
            from: "This Mac",
            stepIndex: 1,
            stepCount: 3,
            step: "uploading",
            reason: "Network dropped",
            runsAt: "local",
          } as never,
          cancel: () => {},
          retry: () => {},
        },
      },
      actions,
      t,
    );

    expect(section).toBeDefined();
    const machineRow = section!.rows.find((r) => r.id === "machine");
    expect(machineRow?.menu?.map((m) => m.label)).toEqual(["composer.moveToCloud"]);
    actions.run(machineRow!.menu![0]!.action);
    await Promise.resolve();
    expect(pinned).toEqual(["cloud"]);

    const moveRow = section!.rows.find((r) => r.id === "place-move");
    expect(moveRow?.subtitle).toContain("Network dropped · place.move.stillRunning");

    const branchRow = section!.rows.find((r) => r.id === "branch");
    expect(branchRow?.action).toBeDefined();
    actions.run(branchRow!.action!);
    await Promise.resolve();
    expect(opened).toEqual(["https://github.com/org/repo/tree/feat/my%20branch%231"]);
  });
});
