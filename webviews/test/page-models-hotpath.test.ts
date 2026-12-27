import { describe, expect, test } from "bun:test";
import { filterForumThreads, findForumThread } from "../src/pages/forum/model";
import type { ForumThread } from "../src/pages/forum/types";
import {
  bindingCounts,
  buildGroupedRows,
  displayStrokes,
  filterBindings,
  formatCommandTitle,
  identity,
  keepUnchanged as keepUnchangedBindings,
  keyMatches,
  reconcileSelection,
  shortcutCategory,
  sortBindings,
  strokeCaps,
  strokes,
  textMatches,
  visibleBindings,
  type BindingQuery,
} from "../src/pages/keybindings/model";
import type { Binding, BindingSource } from "../src/pages/keybindings/types";
import { sameJson, sameJsonObjectsWithoutKey } from "../src/sameJson";
import {
  fold as stashFold,
  keepUnchanged as keepUnchangedStash,
  matchGroups,
  memberCount,
  parseOneTab,
} from "../src/pages/stash/model";
import type { StashGroup, StashMember } from "../src/pages/stash/types";
import { keptRows, keptSelection, killableRow, sortRows, steppedSelection } from "../src/pages/task-manager/model";
import type { SortKey, SortOrder, TaskManagerRow } from "../src/pages/task-manager/types";
import { intl } from "../src/ui/intl";

function makeRng(seed: number) {
  let state = seed >>> 0;
  return () => {
    state = (Math.imul(state, 1664525) + 1013904223) >>> 0;
    return state / 0x100000000;
  };
}

// ---------- Reference oracles (exact pre-optimization algorithms) ----------

function oracleFormatCommandTitle(title: string): string {
  return title.replace(/(?:\u2026|\.{3})\s*$/, "").trimEnd();
}

function oracleSortBindings(bindings: readonly Binding[]): Binding[] {
  return [...bindings].sort(
    (a, b) =>
      oracleFormatCommandTitle(a.title).localeCompare(oracleFormatCommandTitle(b.title), undefined, {
        sensitivity: "base",
      }) ||
      a.key.localeCompare(b.key) ||
      a.id - b.id,
  );
}

function oracleVisibleBindings(bindings: readonly Binding[]): Binding[] {
  const keyed = new Set<string>();
  for (const b of bindings) if (!b.removed) keyed.add(b.command);
  return bindings.filter((b) => !(b.removed && keyed.has(b.command)));
}

function oracleStrokes(key: string): string[] {
  return key.trim().toLowerCase().split(/\s+/).filter(Boolean);
}

function oracleKeyMatches(key: string, filter: { key: string; exact: boolean }): boolean {
  const have = oracleStrokes(key);
  const want = oracleStrokes(filter.key);
  if (want.length === 0) return true;
  if (filter.exact ? have.length !== want.length : have.length < want.length) return false;
  return want.every((s, i) => have[i] === s);
}

function oracleTextMatches(binding: Binding, text: string): boolean {
  const needle = text.trim().toLowerCase();
  if (!needle) return true;
  return [
    binding.title,
    oracleFormatCommandTitle(binding.title),
    binding.command,
    binding.key,
    binding.display,
    binding.when ?? "",
    binding.source,
    shortcutCategory(binding),
  ].some((field) => field.toLowerCase().includes(needle));
}

function oracleFilterBindings(bindings: readonly Binding[], query: BindingQuery): Binding[] {
  const filter = query.filter ?? (query.conflictsOnly ? "conflicts" : "all");
  return oracleVisibleBindings(bindings).filter((binding) => {
    if (filter === "conflicts" && (binding.removed || binding.conflicts.length === 0)) return false;
    if (filter === "modified" && !(binding.source === "user" || binding.removed === true)) return false;
    if (query.keyFilter) return oracleKeyMatches(binding.key, query.keyFilter);
    return oracleTextMatches(binding, query.text);
  });
}

function oracleKeepUnchangedBindings(previous: readonly Binding[], next: readonly Binding[]): Binding[] {
  if (!previous.length) return [...next];
  const names = new Map<string, number>();
  const name = (b: Binding) => {
    const id = [b.removed ? "removed" : b.source, b.command, b.key, b.when ?? ""].join("\u0000");
    const nth = names.get(id) ?? 0;
    names.set(id, nth + 1);
    return `${id}\u0000${nth}`;
  };
  const held = new Map<string, Binding>();
  let most = -1;
  for (const b of previous) {
    held.set(name(b), b);
    if (b.id > most) most = b.id;
  }
  names.clear();
  const olds: (Binding | undefined)[] = [];
  let fresh = most + 1;
  const ids = new Map<number, number>();
  for (const b of next) {
    const old = held.get(name(b));
    olds.push(old);
    ids.set(b.id, old ? old.id : fresh++);
  }
  const sameBinding = (a: Binding, b: Binding): boolean => {
    const left = a as unknown as Record<string, unknown>;
    const right = b as unknown as Record<string, unknown>;
    let count = 0;
    for (const key in left) {
      if (!Object.prototype.hasOwnProperty.call(left, key)) continue;
      count += 1;
      if (!Object.prototype.hasOwnProperty.call(right, key)) return false;
      const x = left[key];
      const y = right[key];
      if (x === y) continue;
      if (Array.isArray(x) && Array.isArray(y)) {
        if (x.length !== y.length) return false;
        for (let i = 0; i < x.length; i += 1) if (x[i] !== y[i]) return false;
        continue;
      }
      if (typeof x !== "object" || typeof y !== "object" || !sameJson(x, y)) return false;
    }
    for (const key in right) if (Object.prototype.hasOwnProperty.call(right, key)) count -= 1;
    return count === 0;
  };
  return next.map((b, i) => {
    const conflicts = b.conflicts.map((c) => ids.get(c)).filter((c): c is number => c !== undefined);
    const paged: Binding = { ...b, id: ids.get(b.id)!, conflicts };
    const old = olds[i];
    return old && sameBinding(old, paged) ? old : paged;
  });
}

const tmCollator = intl.Collator(undefined, { numeric: true, sensitivity: "base" });
function oracleSortRows(rows: readonly TaskManagerRow[], order: SortOrder | null): TaskManagerRow[] {
  if (!order) return [...rows];
  const sign = order.ascending ? 1 : -1;
  const cmp = (a: TaskManagerRow, b: TaskManagerRow) => {
    switch (order.key) {
      case "task":
        return tmCollator.compare(a.task, b.task);
      case "name":
        return tmCollator.compare(a.name, b.name);
      case "pid":
        return a.pid - b.pid;
      case "cpu":
        return (a.cpu ?? 0) - (b.cpu ?? 0);
      case "memory":
        return a.memoryBytes - b.memoryBytes;
    }
  };
  return rows
    .map((row, index) => ({ row, index }))
    .sort((a, b) => sign * cmp(a.row, b.row) || a.index - b.index)
    .map(({ row }) => row);
}

function oracleKeptRows(previous: readonly TaskManagerRow[], next: readonly TaskManagerRow[]): TaskManagerRow[] {
  const byId = new Map(previous.map((r) => [r.id, r]));
  const keys: (keyof TaskManagerRow)[] = [
    "id",
    "host",
    "pid",
    "task",
    "name",
    "cpu",
    "cpuText",
    "memoryBytes",
    "memoryText",
    "refusal",
  ];
  return next.map((row) => {
    const old = byId.get(row.id);
    return old && keys.every((k) => Object.is(old[k], row[k])) ? old : row;
  });
}

function oracleMatchGroups(groups: readonly StashGroup[], query: string): StashGroup[] {
  const needle = stashFold(query.trim());
  if (!needle) return [...groups];
  const out: StashGroup[] = [];
  for (const group of groups) {
    if (group.name && stashFold(group.name).includes(needle)) {
      out.push(group);
      continue;
    }
    const members = group.members.filter((m) => {
      if (m.title && stashFold(m.title).includes(needle)) return true;
      if (m.url && stashFold(m.url).includes(needle)) return true;
      if (m.name && stashFold(m.name).includes(needle)) return true;
      return (m.tabs ?? []).some(
        (t) =>
          Boolean(t.title && stashFold(t.title).includes(needle)) ||
          Boolean(t.url && stashFold(t.url).includes(needle)),
      );
    });
    if (members.length > 0) out.push({ ...group, members });
  }
  return out;
}

function oracleKeepUnchangedStash(previous: readonly StashGroup[], next: readonly StashGroup[]): StashGroup[] {
  if (previous.length === 0) return [...next];
  const held = new Map(previous.map((g) => [g.id, g]));
  return next.map((group) => {
    const old = held.get(group.id);
    if (!old) return group;
    const oldMembers = new Map(old.members.map((m) => [m.id, m]));
    let allSame = group.members.length === old.members.length;
    const members = group.members.map((m, j) => {
      const kept = oldMembers.get(m.id);
      const chosen = kept && sameJson(kept, m) ? kept : m;
      if (allSame && chosen !== old.members[j]) allSame = false;
      return chosen;
    });
    const unchanged =
      allSame &&
      sameJsonObjectsWithoutKey(
        old as unknown as Record<string, unknown>,
        group as unknown as Record<string, unknown>,
        "members",
      );
    return unchanged ? old : { ...group, members };
  });
}

function oracleFilterForum(threads: readonly ForumThread[], space: string | null, query: string): ForumThread[] {
  const q = query.trim().toLowerCase();
  return threads
    .filter(
      (t) =>
        (space ? t.space === space : true) &&
        (!q || t.title.toLowerCase().includes(q) || t.body.toLowerCase().includes(q)),
    )
    .sort((a, b) => b.updated_at - a.updated_at);
}

// ---------- Tests ----------

describe("keybindings/model parity & edge cases", () => {
  test("formatCommandTitle matches regex oracle on edge cases", () => {
    const cases = [
      "",
      "Close Tab",
      "Open Folder...",
      "Open Folder…",
      "Open Folder...   ",
      "Open Folder…\t\n",
      "Open  ...  ",
      "Select Tab 1…9",
      "Foo......",
      "Foo...…",
      "Foo…...",
      "Trailing NBSP\u00a0",
      "Trailing ellipsis NBSP…\u00a0",
      "Two dots..",
      "One dot.",
      "Zero width\u200b",
      "   ",
    ];
    for (const input of cases) {
      expect(formatCommandTitle(input)).toBe(oracleFormatCommandTitle(input));
    }
  });

  test("strokeCaps, strokes, displayStrokes match oracles on Unicode & ASCII whitespace", () => {
    for (const s of ["", "⌃K", "⌃⌥⇧⌘↑", "⇧⌘Tab", "Enter", "⌃⌥", "⌘"]) {
      const mods = s.match(/^[⌃⌥⇧⌘]*/)?.[0] ?? "";
      const key = s.slice(mods.length);
      expect(strokeCaps(s)).toEqual([...mods.split(""), ...(key ? [key] : [])]);
    }
    for (const raw of ["", "   ", "cmd+k", "  Ctrl+K\t S  ", "cmd+shift+]\u00a0ctrl+a", "⌃K  S", "⇧⌘P\u2003⌥↩"]) {
      expect(strokes(raw)).toEqual(oracleStrokes(raw));
      expect(displayStrokes(raw)).toEqual(raw.trim().split(/\s+/).filter(Boolean));
    }
  });

  test("fuzz parity: sortBindings, filterBindings, visibleBindings, bindingCounts, keepUnchanged, reconcileSelection", () => {
    const rng = makeRng(0x24a01);
    const sources: BindingSource[] = ["default", "app", "user", "ghostty", "ghostty-fallback"];
    const prefixes = ["tab.", "pane.", "browser.", "agent.", "palette.", "window.", "custom."];
    const suffixes = ["", "...", "…", "   ", "...  "];
    const titles = [
      "Open Folder",
      "open folder",
      "Close Tab",
      "Split Right",
      "Select Tab 1…9",
      "Café Mode",
      "Cafe Mode",
      "Zoom-In",
      "Zoom In",
      "Find_Next",
    ];
    const keys = ["cmd+k", "ctrl+k s", "cmd+shift+p", "alt+enter", "ctrl+x ctrl+s", ""];
    const displays = ["⌘K", "⌃K S", "⇧⌘P", "⌥↩", "⌃X ⌃S", ""];
    const whens: (string | null)[] = [null, "terminalFocus", "editorFocus && !readOnly", "a\u0000b"];

    const makeBinding = (id: number): Binding => {
      const source = sources[Math.floor(rng() * sources.length)]!;
      const cmd = `${prefixes[Math.floor(rng() * prefixes.length)]}cmd${Math.floor(rng() * 35)}`;
      const ki = Math.floor(rng() * keys.length);
      const removed = rng() < 0.14 ? true : undefined;
      return {
        id,
        key: keys[ki]!,
        display: displays[ki]!,
        command: cmd,
        title: `${titles[Math.floor(rng() * titles.length)]}${suffixes[Math.floor(rng() * suffixes.length)]}`,
        when: whens[Math.floor(rng() * whens.length)]!,
        source,
        conflicts: rng() < 0.2 ? [Math.floor(rng() * 40)] : [],
        ...(removed ? { removed } : {}),
        ...(rng() < 0.1 ? { args: { depth: Math.floor(rng() * 3), flag: rng() < 0.5 } } : {}),
        ...(rng() < 0.08 ? { heldElsewhere: true } : {}),
        ...(rng() < 0.08 ? { category: "browser" } : {}),
      };
    };

    const list = Array.from({ length: 120 }, (_, i) => makeBinding(i));
    expect(sortBindings(list)).toEqual(oracleSortBindings(list));
    expect(visibleBindings(list)).toEqual(oracleVisibleBindings(list));

    const vis = oracleVisibleBindings(list);
    expect(bindingCounts(list)).toEqual({
      all: vis.length,
      modified: vis.filter((b) => b.source === "user" || b.removed === true).length,
      conflicts: vis.filter((b) => !b.removed && b.conflicts.length > 0).length,
    });

    const queries: BindingQuery[] = [
      { text: "", conflictsOnly: false, filter: "all" },
      { text: "folder", conflictsOnly: false, filter: "all" },
      { text: "TAB", conflictsOnly: false, filter: "modified" },
      { text: "ghostty", conflictsOnly: true, filter: "conflicts" },
      { text: "tabs & panes", conflictsOnly: false },
      { text: "a\u0000b", conflictsOnly: false },
      { text: "folder\u0000tab", conflictsOnly: false },
      { text: "", conflictsOnly: false, keyFilter: { key: "ctrl+k", exact: false } },
      { text: "", conflictsOnly: false, keyFilter: { key: "ctrl+k", exact: true } },
      { text: "", conflictsOnly: false, keyFilter: { key: "  CTRL+K  S ", exact: true } },
      { text: "", conflictsOnly: false, keyFilter: { key: "   ", exact: false } },
    ];
    for (const q of queries) {
      expect(filterBindings(list, q)).toEqual(oracleFilterBindings(list, q));
    }

    // Mutation safety of WeakMap caches
    const mutable: Binding = { ...list[0]!, title: "Alpha", command: "tab.alpha", key: "cmd+a", display: "⌘A" };
    expect(textMatches(mutable, "alpha")).toBe(true);
    expect(shortcutCategory(mutable)).toBe("Tabs & Panes");
    mutable.title = "Omega";
    mutable.command = "browser.omega";
    expect(textMatches(mutable, "alpha")).toBe(false);
    expect(textMatches(mutable, "omega")).toBe(true);
    expect(shortcutCategory(mutable)).toBe("Browser & Terminal");

    // keepUnchanged parity including duplicates, remapped conflicts, and reference identity
    const sortedA = sortBindings(list);
    const nextRaw = sortedA.map((b, idx) => ({
      ...b,
      id: idx + 500,
      conflicts: b.conflicts.map((c) => (c % sortedA.length) + 500),
      title: idx % 17 === 0 ? `${b.title} updated` : b.title,
    }));
    const actualKept = keepUnchangedBindings(sortedA, nextRaw);
    const oracleKept = oracleKeepUnchangedBindings(sortedA, nextRaw);
    expect(actualKept).toEqual(oracleKept);
    for (let i = 0; i < actualKept.length; i += 1) {
      expect(actualKept[i] === sortedA[i]).toBe(oracleKept[i] === sortedA[i]);
    }

    // reconcileSelection parity including embedded NUL
    for (const row of sortedA) {
      const sel = identity(row);
      expect(reconcileSelection(sortedA, sel)).toBe(sel);
    }
    expect(reconcileSelection(sortedA, "missing\u0000x\u0000y\u0000z")).toBeUndefined();
    expect(reconcileSelection(sortedA, undefined)).toBeUndefined();

    // buildGroupedRows preserves all rows
    const grouped = buildGroupedRows(sortedA);
    expect(grouped.rows.length).toBe(sortedA.length);
    expect(grouped.meta.length).toBe(sortedA.length);
    expect(keyMatches("ctrl+k s", { key: "CTRL+K", exact: false })).toBe(true);
  });
});

describe("task-manager/model parity & edge cases", () => {
  test("sortRows & keptRows match reference oracles across all columns, cardinalities, ties, and Object.is edge cases", () => {
    const rng = makeRng(0x24a02);
    const lowCardNames = ["zsh", "Zsh", "node", "Node", "cmux", "Chrome Helper", "tab 01", "tab 1", "café", "cafe"];
    const makeRows = (count: number, highCard: boolean): TaskManagerRow[] =>
      Array.from({ length: count }, (_, i) => {
        const cpuPick = rng();
        const cpu = cpuPick < 0.15 ? null : cpuPick < 0.2 ? -0 : Math.floor(rng() * 1000) / 10;
        const mem = Math.floor(rng() * 1_000_000_000);
        return {
          id: `${i % 4 === 0 ? "remote" : "local"}:${1000 + i}`,
          host: i % 4 === 0 ? "remote" : "local",
          pid: 1000 + Math.floor(rng() * 50),
          task: highCard
            ? `Tab ${i} · ${lowCardNames[i % lowCardNames.length]}`
            : lowCardNames[Math.floor(rng() * lowCardNames.length)]!,
          name: highCard
            ? `proc-${i}-${lowCardNames[i % lowCardNames.length]}`
            : lowCardNames[Math.floor(rng() * lowCardNames.length)]!,
          cpu,
          cpuText: cpu === null ? "—" : `${cpu.toFixed(1)}%`,
          memoryBytes: mem,
          memoryText: `${(mem / 1_048_576).toFixed(1)} MB`,
          refusal: i % 5 === 0 ? "daemon" : null,
        };
      });

    const keys: SortKey[] = ["task", "name", "pid", "cpu", "memory"];
    for (const rows of [
      makeRows(0, false),
      makeRows(1, false),
      makeRows(15, false),
      makeRows(80, false),
      makeRows(80, true),
      // Single unique collator-equivalent class
      makeRows(40, false).map((r, i) => ({ ...r, name: i % 2 === 0 ? "Node" : "node", task: "Same" })),
    ]) {
      expect(sortRows(rows, null)).toEqual(oracleSortRows(rows, null));
      for (const key of keys) {
        for (const ascending of [true, false]) {
          const order: SortOrder = { key, ascending };
          expect(sortRows(rows, order)).toEqual(oracleSortRows(rows, order));
        }
      }
    }

    // keptRows parity: unchanged identity, every field diff, -0 vs +0, NaN === NaN via Object.is
    const prev = makeRows(50, false);
    prev[0] = { ...prev[0]!, cpu: -0 };
    prev[1] = { ...prev[1]!, cpu: Number.NaN };
    const next = prev.map((r, i) => {
      if (i === 0) return { ...r, cpu: 0 }; // -0 vs +0 differs under Object.is
      if (i === 1) return { ...r, cpu: Number.NaN }; // NaN vs NaN matches under Object.is
      if (i === 2) return { ...r, memoryText: "changed" };
      if (i === 3) return { ...r, refusal: "changed" };
      return { ...r };
    });
    const actualKept = keptRows(prev, next);
    const oracleKept = oracleKeptRows(prev, next);
    expect(actualKept).toEqual(oracleKept);
    for (let i = 0; i < next.length; i += 1) {
      expect(actualKept[i] === prev[i]).toBe(oracleKept[i] === prev[i]);
    }
    expect(actualKept[0] === prev[0]).toBe(false);
    expect(actualKept[1] === prev[1]).toBe(true);
    // Repeat tick hits verified positional fast path and matches oracle on both stable & reordered ticks
    const tick2 = actualKept.map((r, i) => (i === 5 ? { ...r, cpu: 99.5, cpuText: "99.5%" } : { ...r }));
    const keptTick2 = keptRows(actualKept, tick2);
    const oracleTick2 = oracleKeptRows(actualKept, tick2);
    expect(keptTick2).toEqual(oracleTick2);
    for (let i = 0; i < tick2.length; i += 1) {
      expect(keptTick2[i] === actualKept[i]).toBe(oracleTick2[i] === actualKept[i]);
    }
    // Reordered tick falls back lazily to Map and matches oracle
    const reordered = [...keptTick2].reverse().map((r) => ({ ...r }));
    const keptReordered = keptRows(keptTick2, reordered);
    const oracleReordered = oracleKeptRows(keptTick2, reordered);
    expect(keptReordered).toEqual(oracleReordered);
    for (let i = 0; i < reordered.length; i += 1) {
      expect(keptReordered[i] === keptTick2[keptTick2.length - 1 - i]).toBe(true);
    }
    // Duplicate IDs in previous still match Map last-wins semantics
    const dupPrev = [prev[0]!, { ...prev[0]!, name: "second-dup" }];
    const dupNext = [{ ...prev[0]!, name: "second-dup" }];
    const keptDup = keptRows(dupPrev, dupNext);
    expect(keptDup[0] === dupPrev[1]).toBe(true);
    expect(keptSelection(prev[4]!.id, prev)).toBe(prev[4]!.id);
    expect(keptSelection("missing", prev)).toBeNull();
    expect(killableRow(prev, prev[1]!.id)).toBe(prev[1]!);
    expect(steppedSelection(prev, prev[0]!.id, 1)).toBe(prev[1]!.id);
  });
});

describe("stash/model parity & edge cases", () => {
  test("parseOneTab handles CRLF, CR, LF, trailing pipe, UTF-8 cap, and blank lines", () => {
    const sample = [
      "https://example.com | Example Title",
      "https://example.com/a | Foo |",
      "https://example.com/empty |",
      "https://bare.example.com",
      "",
      "  https://café.example.com | " + "😀".repeat(300),
      "https://a.com |   spaced   ",
    ].join("\r\n");
    const parsed = parseOneTab(sample);
    expect(parsed).toHaveLength(2);
    expect(parsed[0]!.tabs).toEqual([
      { url: "https://example.com", title: "Example Title" },
      { url: "https://example.com/a", title: "Foo |" },
      { url: "https://example.com/empty" },
      { url: "https://bare.example.com" },
    ]);
    expect(parsed[1]!.tabs[0]!.title!.length).toBeLessThanOrEqual(512);
    expect(parseOneTab("https://a.com | One\rhttps://b.com | Two\r\rhttps://c.com")).toEqual([
      {
        tabs: [
          { url: "https://a.com", title: "One" },
          { url: "https://b.com", title: "Two" },
        ],
      },
      { tabs: [{ url: "https://c.com" }] },
    ]);
  });

  test("matchGroups & keepUnchanged match oracles with diacritics, NUL queries, and mutation safety", () => {
    const groups: StashGroup[] = [
      {
        id: "g1",
        name: "Café Research",
        created_at_ms: 1000,
        members: [{ id: "m1", kind: "tab", title: "MDN Docs", url: "https://developer.mozilla.org" }],
      },
      {
        id: "g2",
        created_at_ms: 2000,
        members: [
          { id: "m2", kind: "tab", title: "Résumé Builder", url: "https://resume.example.com" },
          {
            id: "m3",
            kind: "workspace",
            name: "Dev Space",
            tabs: [
              { title: "Pull Requests", url: "https://github.com/pulls" },
              { title: "Naïve Algo", url: "https://algo.example.com" },
            ],
          },
        ],
      },
    ];
    for (const q of ["", "  ", "cafe", "resume", "naive", "github", "dev", "mdn\u0000https", "missing"]) {
      expect(matchGroups(groups, q)).toEqual(oracleMatchGroups(groups, q));
    }
    expect(memberCount(groups)).toBe(3);

    // Mutation safety
    const m: StashMember = { id: "mx", kind: "tab", title: "Alpha", url: "https://alpha.test" };
    const g: StashGroup = { id: "gx", created_at_ms: 1, members: [m] };
    expect(matchGroups([g], "alpha")).toHaveLength(1);
    m.title = "Beta";
    m.url = "https://beta.test";
    expect(matchGroups([g], "alpha")).toHaveLength(0);
    expect(matchGroups([g], "beta")).toHaveLength(1);

    // keepUnchanged parity: single-member, multi-member, changed count, metadata change
    const next: StashGroup[] = [
      { id: "g1", name: "Café Research", created_at_ms: 1000, members: [{ ...groups[0]!.members[0]! }] },
      {
        id: "g2",
        created_at_ms: 2000,
        members: [
          { ...groups[1]!.members[0]! },
          { ...groups[1]!.members[1]!, name: "Renamed Space" },
          { id: "m4", kind: "tab", title: "Added", url: "https://added.test" },
        ],
      },
    ];
    const actual = keepUnchangedStash(groups, next);
    const oracle = oracleKeepUnchangedStash(groups, next);
    expect(actual).toEqual(oracle);
    expect(actual[0] === groups[0]).toBe(true);
    expect(actual[1] === groups[1]).toBe(false);
    expect(actual[1]!.members[0] === groups[1]!.members[0]).toBe(true);
    expect(actual[1]!.members[1] === groups[1]!.members[1]).toBe(false);
  });
});

describe("forum/model parity & edge cases", () => {
  test("filterForumThreads & findForumThread match oracle including ties and mutations", () => {
    const rng = makeRng(0x24a04);
    const spaces = ["general", "perf", "design", "infra"];
    const words = ["sidebar", "linker", "cache", "theme", "scroll", "socket", "query"];
    const threads: ForumThread[] = Array.from({ length: 150 }, (_, i) => ({
      number: i + 1,
      title: `Thread ${i}: ${words[i % words.length]} ${words[(i * 3) % words.length]}`,
      body: `Measured ${words[(i * 5) % words.length]} latency at ${i % 40}ms`,
      state: "open",
      kind: "finding",
      labels: [],
      author: { kind: "agent", id: "a1", name: "Agent" },
      space: spaces[i % spaces.length]!,
      comments: i % 5,
      created_at: 900,
      updated_at: 1000 + Math.floor(rng() * 30), // deliberate ties
    }));

    for (const space of [null, "perf", "design", "missing"]) {
      for (const query of ["", "   ", "sidebar", "CACHE", "latency", "nomatch"]) {
        expect(filterForumThreads(threads, space, query)).toEqual(oracleFilterForum(threads, space, query));
      }
    }
    expect(findForumThread(threads, 42)).toBe(threads[41]!);
    expect(findForumThread(threads, 9999)).toBeNull();
    expect(findForumThread(threads, null)).toBeNull();

    // Mutation safety of thread lowercase cache
    const mutable = { ...threads[0]!, title: "Alpha Title", body: "Beta Body" };
    expect(filterForumThreads([mutable], null, "alpha")).toHaveLength(1);
    mutable.title = "Gamma Title";
    mutable.body = "Delta Body";
    expect(filterForumThreads([mutable], null, "alpha")).toHaveLength(0);
    expect(filterForumThreads([mutable], null, "delta")).toHaveLength(1);
  });
});
