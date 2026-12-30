import { describe, expect, test } from "bun:test";
import {
  groups,
  initialActivityState,
  listOrder,
  matches,
  reduceActivity,
  type ActivitySession,
} from "../src/agent-activity/model";
import { RecentChats, recentSessions, recentTop, recentTopBySort } from "../src/agent-session/acpmux/newTabModel";
import { ChatRowStore, STORE_MAX_BYTES } from "../src/agent-session/acpmux/rows/store";
import type { ChatRow } from "../src/agent-session/acpmux/rows/wire";
import { noteReplaced } from "../src/agent-session/acpmux/sessionIndex";
import { SubsessionStore, subsessionInfo, subsessionRows } from "../src/agent-session/acpmux/subagents/subsessions";
import type { AcpmuxSessionEntry } from "../src/agent-session/acpmux/sessionList";
import {
  buildTree,
  folderChoices,
  folderPath,
  folderTrail,
  treeRows,
  type FolderChoice,
} from "../src/pages/bookmarks/model";
import type { Bookmark } from "../src/pages/bookmarks/types";
import { FilesStore } from "../src/pages/files/store";
import type { FileEntry, GitBadge } from "../src/pages/files/types";

function mulberry32(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

describe("perf-wave36c: FilesStore.searchEntries bounded top-40 heap & forgetGone", () => {
  test("bounded top-40 heap matches full-sort oracle across 1,500+ files with ties and hidden paths", () => {
    const rand = mulberry32(3601);
    const store = new FilesStore(null);
    const folders = (store as unknown as { folders: Map<string, { entries: FileEntry[]; loading: boolean }> }).folders;
    const gitStatuses = (store as unknown as { gitStatuses: Record<string, GitBadge> }).gitStatuses;
    const allEntries: Array<{ folder: string; entry: FileEntry }> = [];

    const prefixes = ["", "src", "src/ui", "src/pages/files", ".hidden", "pkg/a/b", "pkg/a/c"];
    const names = ["alpha", "alpha-2", "alpha_test", "beta", "gamma", "index", ".env", ".alpha", "xalpha"];
    const exts = [".ts", ".tsx", ".json", ".md"];

    for (let f = 0; f < 60; f += 1) {
      const base = prefixes[f % prefixes.length]!;
      const folder = f < prefixes.length ? base : base ? `${base}/d${f}` : `d${f}`;
      const list: FileEntry[] = [];
      for (let e = 0; e < 26; e += 1) {
        const stem = names[Math.floor(rand() * names.length)]!;
        const ext = exts[Math.floor(rand() * exts.length)]!;
        const name = e === 0 ? `${stem}${ext}` : `${stem}-${e}${ext}`;
        const entry: FileEntry = { name, kind: e % 9 === 0 ? "directory" : "file" };
        list.push(entry);
        allEntries.push({ folder, entry });
        if (rand() < 0.1) gitStatuses[folder ? `${folder}/${name}` : name] = "M";
      }
      folders.set(folder, { entries: list, loading: false });
    }

    const oracle = (query: string) => {
      const q = query.trim().toLowerCase();
      if (!q) return [];
      const wantsHidden = q.startsWith(".");
      const scored = allEntries
        .flatMap(({ folder, entry }) => {
          const path = folder ? `${folder}/${entry.name}` : entry.name;
          const hidden = path.startsWith(".") || path.includes("/.");
          const nameLower = entry.name.toLowerCase();
          if (hidden && !wantsHidden && !nameLower.startsWith(q)) return [];
          const pathLower = path.toLowerCase();
          if (!pathLower.includes(q)) return [];
          const idx = nameLower.indexOf(q);
          let rank = 4;
          if (idx === 0) rank = nameLower.length === q.length ? 0 : 1;
          else if (idx > 0 && "-_. ".includes(nameLower[idx - 1]!)) rank = 2;
          else if (idx > 0) rank = 3;
          const depth = folder ? folder.split("/").length : 0;
          return [{ entry, folder, path, rank, hidden: hidden ? 1 : 0, depth }];
        })
        .sort(
          (a, b) =>
            a.hidden - b.hidden ||
            a.rank - b.rank ||
            a.depth - b.depth ||
            a.entry.name.length - b.entry.name.length ||
            a.path.localeCompare(b.path),
        )
        .slice(0, 40);
      return scored.map((item) => {
        const git = item.entry.git ?? gitStatuses[item.path];
        return {
          path: item.path,
          name: item.entry.name,
          folder: item.folder,
          kind: item.entry.kind,
          ...(git ? { git } : {}),
        };
      });
    };

    for (const q of ["", "a", "alpha", "index", ".env", ".alpha", "src/ui", "pkg/a", "ts", "nonexistent"]) {
      expect(store.searchEntries(q)).toEqual(oracle(q));
    }
  });

  test("forgetGone removes deleted subtrees without touching sibling prefix-collisions", () => {
    const store = new FilesStore(null);
    const internal = store as unknown as {
      folders: Map<string, { entries?: FileEntry[]; loading: boolean }>;
      expanded: Set<string>;
      selected: string | undefined;
      forgetGone: (folder: string, entries: FileEntry[]) => void;
    };
    internal.folders.set("src", { entries: [], loading: false });
    internal.folders.set("src/app", { entries: [], loading: false });
    internal.folders.set("src/app/sub", { entries: [], loading: false });
    internal.folders.set("src/app2", { entries: [], loading: false });
    internal.folders.set("src/app2/sub", { entries: [], loading: false });
    internal.expanded.add("src");
    internal.expanded.add("src/app");
    internal.expanded.add("src/app/sub");
    internal.expanded.add("src/app2");
    internal.selected = "src/app/sub/file.ts";

    internal.forgetGone("src", [{ name: "app2", kind: "directory" }]);

    expect(internal.folders.has("src/app")).toBe(false);
    expect(internal.folders.has("src/app/sub")).toBe(false);
    expect(internal.expanded.has("src/app")).toBe(false);
    expect(internal.expanded.has("src/app/sub")).toBe(false);
    expect(internal.folders.has("src/app2")).toBe(true);
    expect(internal.folders.has("src/app2/sub")).toBe(true);
    expect(internal.expanded.has("src/app2")).toBe(true);
    expect(internal.selected).toBe("src");
  });
});

describe("perf-wave36c: ChatRowStore zero-alloc byte length, single-row fast path & settled tracking", () => {
  test("exact JSON byte count matches JSON.stringify across escapes, control chars, surrogates & nested values", () => {
    const samples: ChatRow[] = [
      {
        id: 1,
        rev: 1,
        kind: "text",
        at: 1000,
        est: 2,
        body: {
          text: 'plain "quotes" \\ slash \b\f\n\r\t \u0000 \u0007 \u001f',
          emoji: "😀🚀👨‍👩‍👧‍👦",
          loneHigh: "\ud800",
          loneLow: "\udfff",
          mixedSurrogates: "\ud83d\ude00\ud83dX\ude00",
          nums: [0, -0, 1, 9, 10, 99, 100, 999999999, 1000000000, -42, 3.14159, NaN, Infinity],
          flags: [true, false, null, undefined],
          nested: { a: { b: [1, "x", { empty: {} }] }, skip: undefined },
        },
      } as unknown as ChatRow,
      {
        id: 2,
        rev: 3,
        kind: "text",
        at: 2000,
        est: 1,
        open: true,
        body: { text: "start" },
      } as unknown as ChatRow,
    ];

    const store = new ChatRowStore();
    store.open("s1", "end");
    store.applyBatch([
      {
        kind: "chatWindow",
        replaces: true,
        window: {
          sid: "s1",
          rows: [samples[0]!],
          open: [{ row: samples[1]! }],
          hasBefore: false,
          hasAfter: false,
        },
      } as never,
    ]);

    const expectedInitial = JSON.stringify(samples[0]).length + JSON.stringify(samples[1]).length;
    expect(store.held("s1")?.bytes).toBe(expectedInitial);

    const deltas = ["hello ", '"quoted" \\ \n\t\r\b\f', "\u0001\u001e", "😀", "\ud800", " sep ", "\udc00", "tail"];
    let combined = "start";
    for (const piece of deltas) {
      combined += piece;
      store.applyBatch([{ kind: "chatOp", sid: "s1", op: { op: "text", rowId: 2, text: piece } } as never]);
      const expectedRow2 = { ...samples[1]!, body: { text: combined } };
      expect(store.held("s1")?.bytes).toBe(JSON.stringify(samples[0]).length + JSON.stringify(expectedRow2).length);
      expect((store.snapshot("s1")!.rows[1]!.row!.body as { text: string }).text).toBe(combined);
    }
  });

  test("open rows exceeding STORE_MAX_BYTES do not prematurely evict settled rows", () => {
    const store = new ChatRowStore();
    store.open("s2", "end");
    const settledRows: ChatRow[] = Array.from({ length: 10 }, (_, i) => ({
      id: i + 1,
      rev: 1,
      kind: "text",
      at: i + 1,
      est: 1,
      body: { text: `row-${i + 1}` },
    })) as unknown as ChatRow[];
    const hugeOpenRow = {
      id: 11,
      rev: 1,
      kind: "text",
      at: 11,
      est: 1,
      open: true,
      body: { text: "x".repeat(STORE_MAX_BYTES + 1024) },
    } as unknown as ChatRow;

    store.applyBatch([
      {
        kind: "chatWindow",
        replaces: true,
        window: {
          sid: "s2",
          rows: settledRows,
          open: [{ row: hugeOpenRow }],
          hasBefore: false,
          hasAfter: false,
        },
      } as never,
    ]);
    // Open row pushes total bytes over STORE_MAX_BYTES, but settled bytes are tiny so all 11 rows stay.
    expect(store.snapshot("s2")!.rows.length).toBe(11);
    store.applyBatch([{ kind: "chatOp", sid: "s2", op: { op: "text", rowId: 11, text: " more" } } as never]);
    expect(store.snapshot("s2")!.rows.length).toBe(11);
  });
});

describe("perf-wave36c: agent-activity groups() WeakMap sort cache & filter parity", () => {
  test("cached pre-sorted per-machine sessions match uncached filter+sort across typing and partial snapshots", () => {
    const rand = mulberry32(3602);
    const machines = ["local", "mac-b", "mac-a", "cloud-1"];
    let state = initialActivityState();
    state = {
      ...state,
      machineNames: { local: "This Mac", "mac-b": "Beta", "mac-a": "Alpha", "cloud-1": "Cloud" },
      connections: { local: "connected", "mac-b": "connected", "mac-a": "unreachable", "cloud-1": "connected" },
    };
    for (const machine of machines) {
      const list: ActivitySession[] = [];
      for (let i = 0; i < 60; i += 1) {
        list.push({
          id: `${machine}-s-${Math.floor(rand() * 1000)}-${i}`,
          machine,
          machineName: state.machineNames[machine]!,
          label: i % 3 === 0 ? `Claude task ${i}` : `Codex run ${i}`,
          agentKind: i % 2 === 0 ? "claude" : "codex",
          agentName: i % 2 === 0 ? "Claude" : "Codex",
          attribution: "",
          colorHex: "#000",
          targetApps: ["Safari"],
          status: i % 4 === 0 ? { ended: "done" } : "active",
          startedAt: 0,
          lastActionAt: Math.floor(rand() * 5) * 100, // intentional ties
          acts: 1,
          observes: 0,
          errors: 0,
          foregroundOnly: false,
        });
      }
      state = reduceActivity(state, { type: "sessions", machine, sessions: list });
    }

    const oracle = (st: typeof state) =>
      [...new Set([...Object.keys(st.sessionsByMachine), ...Object.keys(st.connections)])]
        .sort((a, b) => {
          if ((a === "local") !== (b === "local")) return a === "local" ? -1 : 1;
          return (st.machineNames[a] ?? a).localeCompare(st.machineNames[b] ?? b);
        })
        .map((id) => ({
          id,
          name: st.machineNames[id] ?? (id === "local" ? st.strings.thisMac : id),
          connection: st.connections[id] ?? "connected",
          sessions: (st.sessionsByMachine[id] ?? []).filter((s) => matches(s, st.filter)).sort(listOrder),
        }));

    for (const filter of ["", "c", "cl", "claude", "  CODEX ", "alpha", "nomatch", ""]) {
      const next = reduceActivity(state, { type: "filter", value: filter });
      expect(groups(next)).toEqual(oracle(next));
    }
    // Mutating returned group.sessions must not corrupt the cached sorted list.
    const first = groups(state);
    first[0]!.sessions.reverse();
    const again = groups(reduceActivity(state, { type: "filter", value: " " }));
    expect(again).toEqual(oracle(reduceActivity(state, { type: "filter", value: " " })));
  });
});

describe("perf-wave36c: newTabModel, subsessions & bookmarks parity", () => {
  test("newTabModel recentTop & RecentChats incremental patches match recentTopBySort/recentSessions", () => {
    const rand = mulberry32(3603);
    let list: AcpmuxSessionEntry[] = Array.from({ length: 120 }, (_, i) => ({
      sessionId: `chat-${String(i).padStart(3, "0")}`,
      updatedAt: 10_000 + Math.floor(rand() * 25) * 100,
      status: i % 11 === 0 ? "waiting" : "idle",
      indicator: i % 11 === 0 ? "input" : undefined,
      listed: true,
      spawnedBy: i % 7 === 0 ? `chat-${String(i % 5).padStart(3, "0")}` : undefined,
    })) as AcpmuxSessionEntry[];

    expect(recentTop(list, 16)).toEqual(recentTopBySort(list, 16));

    const cache = new RecentChats(6, 24);
    expect(cache.of(list)).toEqual(recentSessions(list, 6, true));

    for (let step = 0; step < 40; step += 1) {
      const next = list.slice();
      const idx = Math.floor(rand() * next.length);
      const bump = step % 3 === 0 ? 50_000 + step * 100 : Math.floor(rand() * 25) * 100 + 10_000;
      next[idx] = {
        ...next[idx]!,
        updatedAt: bump,
        indicator: step % 5 === 0 ? "input" : undefined,
      };
      noteReplaced(list, next, [idx]);
      expect(cache.of(next)).toEqual(recentSessions(next, 6, true));
      list = next;
    }
  });

  test("subsessions subsessionRows, subsessionInfo & SubsessionStore match expected ordering", () => {
    const entries: AcpmuxSessionEntry[] = [
      {
        sessionId: "child-done",
        startedBy: "root",
        createdAt: 300,
        status: "idle",
        shortName: "Done",
        title: "Real Title",
        displayTitle: "lead/Done",
        name: "lead/Done",
        host: "mac-1",
      } as AcpmuxSessionEntry,
      {
        sessionId: "child-work",
        startedBy: "root",
        createdAt: 100,
        status: "running",
        shortName: "Work",
        host: "mac-1",
        name: "mac-1/Zulu",
      } as AcpmuxSessionEntry,
      {
        sessionId: "child-wait",
        startedBy: "root",
        createdAt: 50,
        status: "waiting",
        shortName: "Wait",
        host: "mac-1",
        name: "mac-1/Alpha",
      } as AcpmuxSessionEntry,
      {
        sessionId: "grand-1",
        startedBy: "child-work",
        createdAt: 400,
        status: "idle",
        shortName: "Grand",
      } as AcpmuxSessionEntry,
      {
        sessionId: "archived",
        startedBy: "root",
        createdAt: 999,
        status: "running",
        archived: true,
      } as AcpmuxSessionEntry,
    ];
    const rows = subsessionRows(entries, "root");
    expect(rows.map((r) => [r.sessionId, r.depth])).toEqual([
      ["child-wait", 0],
      ["child-work", 0],
      ["grand-1", 1],
      ["child-done", 0],
    ]);
    expect(subsessionInfo(entries[0]!).title).toBe("Real Title");

    const store = new SubsessionStore();
    store.set([...entries, entries[0]!]); // exercises setTwice collator path
    expect(store.chatsOn("mac-1").map((c) => c.sessionId)).toEqual([
      "child-wait",
      "child-done",
      "child-done",
      "child-work",
    ]);
    // Unique list exercises setWhole + moveMachine binary search with collator.
    const uniqueStore = new SubsessionStore();
    uniqueStore.set(entries);
    expect(uniqueStore.chatsOn("mac-1").map((c) => c.sessionId)).toEqual(["child-wait", "child-done", "child-work"]);
  });

  test("bookmarks treeRows matches folderChoices filtering across collapsed roots and folders", () => {
    const items: Bookmark[] = [
      { id: "f1", parent: "bar", index: 1, kind: "folder", title: "Work" } as Bookmark,
      { id: "f0", parent: "bar", index: 0, kind: "folder", title: "Personal" } as Bookmark,
      { id: "f1a", parent: "f1", index: 0, kind: "folder", title: "Projects" } as Bookmark,
      { id: "f1a1", parent: "f1a", index: 0, kind: "folder", title: "Deep" } as Bookmark,
      { id: "u1", parent: "f1a1", index: 0, kind: "url", title: "Docs", url: "https://example.com" } as Bookmark,
      { id: "o1", parent: "other", index: 0, kind: "folder", title: "Archive" } as Bookmark,
      { id: "o1a", parent: "o1", index: 0, kind: "folder", title: "Old" } as Bookmark,
    ];
    const tree = buildTree(items);
    const titles = { bar: "Bookmarks Bar", other: "Other Bookmarks" };

    const oracleTreeRows = (collapsed: ReadonlySet<string>) => {
      const rows: FolderChoice[] = [];
      let hiddenBelow = Infinity;
      for (const choice of folderChoices(tree, titles)) {
        if (choice.depth > hiddenBelow) continue;
        hiddenBelow = collapsed.has(choice.id) ? choice.depth : Infinity;
        rows.push(choice);
      }
      return rows;
    };

    for (const set of [
      new Set<string>(),
      new Set(["f1"]),
      new Set(["f1a", "o1"]),
      new Set(["bar"]),
      new Set(["bar", "other"]),
    ]) {
      expect(treeRows(tree, titles, set)).toEqual(oracleTreeRows(set));
    }

    expect(folderPath(tree, "u1", titles)).toEqual(["Bookmarks Bar", "Work", "Projects", "Deep"]);
    expect(folderTrail(tree, "f1a1", titles).map((x) => x.id)).toEqual(["bar", "f1", "f1a", "f1a1"]);
  });
});
