import { describe, expect, test } from "bun:test";
import { decodeEmojiTable, fold } from "../src/icon-picker/emojiData";
import rawEmoji from "../src/icon-picker/generated/emoji-data.json";
import { queryTokens, search, type Searchable } from "../src/icon-picker/search";
import {
  buildGroupedRows,
  filterBindings,
  formatCommandTitle,
  keepUnchanged,
  keyMatches,
  shortcutCategory,
  sortBindings,
  strokes,
  textMatches,
  visibleBindings,
  type BindingQuery,
} from "../src/pages/keybindings/model";
import type { Binding } from "../src/pages/keybindings/types";
import { mergeQueue } from "../src/agent-session/acpmux/direct/queue";
import { sameJsonValue } from "../src/ui/sameJsonValue";
import type { AcpmuxSessionEntry } from "../src/agent-session/acpmux/sessionList";
import { SubsessionStore } from "../src/agent-session/acpmux/subagents/subsessions";
import type { RawEmojiTable } from "../src/icon-picker/emojiData";

function mulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

// Reference unoptimized implementations matching HEAD before Wave #37.

const isWordCharRef = (ch: string | undefined) => !!ch && /[\p{L}\p{N}]/u.test(ch) && ch !== "\n";

function bestTierRef(text: string, token: string, tiers: readonly [number, number, number, number, number]): number {
  let best = 0;
  for (let at = text.indexOf(token); at >= 0; at = text.indexOf(token, at + 1)) {
    const before = text[at - 1];
    const after = text[at + token.length];
    const entryStart = before === "\n";
    if (!entryStart && isWordCharRef(before)) continue;
    const entryEnd = after === undefined || after === "\n";
    const wordEnd = !isWordCharRef(after);
    let tier: number;
    if (entryStart && entryEnd) tier = tiers[0];
    else if (wordEnd) tier = entryStart ? tiers[1] : tiers[2];
    else tier = entryStart ? tiers[3] : tiers[4];
    best = Math.max(best, tier);
  }
  return best;
}

function searchRef<T extends Searchable>(
  items: readonly T[],
  query: string,
  boost: ReadonlyMap<number, number> = new Map(),
  limit = Infinity,
): T[] {
  const tokens = queryTokens(query);
  if (tokens.length === 0) return items.slice(0, limit);
  const scored: { item: T; score: number }[] = [];
  outer: for (const item of items) {
    let score = 0;
    for (const token of tokens) {
      let s = bestTierRef(item.nameText, token, [100, 90, 80, 75, 70]);
      if (!s) s = bestTierRef(item.searchText, token, [50, 48, 46, 44, 40]);
      if (!s) {
        const substring = token.length >= 2 || !/[a-z0-9]/.test(token);
        s = substring && item.searchText.includes(token) ? 10 : 0;
      }
      if (s === 0) continue outer;
      score += s;
    }
    scored.push({ item, score: (score + (boost.get(item.index) ?? 0)) * 1000 - Math.min(999, item.nameText.length) });
  }
  scored.sort((a, b) => b.score - a.score || a.item.index - b.item.index);
  const out: T[] = [];
  for (const { item } of scored) {
    if (out.length >= limit) break;
    out.push(item);
  }
  return out;
}

function filterBindingsRef(bindings: readonly Binding[], query: BindingQuery): Binding[] {
  const filter = query.filter ?? (query.conflictsOnly ? "conflicts" : "all");
  return visibleBindings(bindings).filter((binding) => {
    if (filter === "conflicts" && (binding.removed || binding.conflicts.length === 0)) return false;
    if (filter === "modified" && !(binding.source === "user" || binding.removed === true)) return false;
    if (query.keyFilter) return keyMatches(binding.key, query.keyFilter);
    const needle = query.text.trim().toLowerCase();
    if (!needle) return true;
    return [
      binding.title,
      formatCommandTitle(binding.title),
      binding.command,
      binding.key,
      binding.display,
      binding.when ?? "",
      binding.source,
      shortcutCategory(binding),
    ].some((field) => field.toLowerCase().includes(needle));
  });
}

function sortBindingsRef(bindings: readonly Binding[]): Binding[] {
  return [...bindings].sort(
    (a, b) =>
      formatCommandTitle(a.title).localeCompare(formatCommandTitle(b.title), undefined, { sensitivity: "base" }) ||
      a.key.localeCompare(b.key) ||
      a.id - b.id,
  );
}

describe("perf-wave37: icon-picker/search.ts lazy SearchIndex parity", () => {
  test("matches reference across full emoji table for ASCII, multi-token, Japanese, 1-char, and boost queries", () => {
    const table = decodeEmojiTable(rawEmoji as unknown as RawEmojiTable);
    const boost = new Map<number, number>([
      [table.records[0]!.index, 14],
      [table.records[42]!.index, 9],
      [table.records[300]!.index, 5],
    ]);
    const queries = [
      "",
      "   ",
      "a",
      "s",
      "f",
      "z",
      "1",
      "日",
      "笑",
      "!",
      "sm",
      "he",
      "ro",
      "heart",
      "red heart",
      "thumbs up",
      "smile face",
      "green check",
      "party popper",
      "日本",
      "笑顔",
      "ハート",
      "ｶﾀｶﾅ",
      "nonexistentzzz",
      "a zzzzz",
      "heart:red,face",
    ];
    for (const q of queries) {
      for (const limit of [0, 5, 24, Infinity]) {
        expect(search(table.records, q, boost, limit)).toEqual(searchRef(table.records, q, boost, limit));
      }
    }
  });

  test("handles small arrays (< 32 items) and synthetic non-subset nameText identically to reference", () => {
    const items: Searchable[] = [
      { index: 1, nameText: `\n${fold("foobar")}`, searchText: `\n${fold("alpha beta")}` },
      { index: 2, nameText: `\n${fold("red heart")}`, searchText: `\n${fold("red\nheart\nlove")}` },
      { index: 3, nameText: `\n${fold("café latte")}`, searchText: `\n${fold("café\nlatte\ncoffee")}` },
    ];
    for (const q of ["bar", "foo", "heart", "café", "é", "latte", "love", "beta"]) {
      expect(search(items, q)).toEqual(searchRef(items, q));
    }
  });
});

describe("perf-wave37: keybindings/model.ts prefix buckets, cache, collator, and structural equality parity", () => {
  test("filterBindings, sortBindings, buildGroupedRows, and keepUnchanged match reference across randomized datasets", () => {
    const rng = mulberry32(37_001);
    const cmds = [
      "tab.close",
      "pane.splitRight",
      "workspace.new",
      "agentPane.focus",
      "browser.reload",
      "terminal.clear",
      "palette.open",
      "settings.open",
      "window.new",
      "find.next",
      "ghostty.copy",
      "cloud.connect",
      "sidebar.toggle",
      "custom.unknownAction",
      "palette.startAgentFromAnyApp",
      "showNotifications",
      "openDiffViewer",
      "resetWorkspaceTerminal",
      "macScreen.stopSharing",
      "quit",
    ];
    const sources: Binding["source"][] = ["default", "app", "user", "ghostty", "ghostty-fallback"];

    const bindings: Binding[] = Array.from({ length: 120 }, (_, i) => ({
      id: i + 1,
      command: `${cmds[Math.floor(rng() * cmds.length)]!}.${i}`,
      title: `Command ${Math.floor(rng() * 30)} ${i % 3 === 0 ? "Split..." : i % 3 === 1 ? "Toggle…" : "Open"}`,
      key:
        i % 4 === 0
          ? `cmd+k cmd+${String.fromCharCode(97 + Math.floor(rng() * 26))}`
          : `cmd+shift+${String.fromCharCode(97 + Math.floor(rng() * 26))}`,
      display: `⌘${String.fromCharCode(65 + (i % 26))}`,
      source: sources[Math.floor(rng() * sources.length)]!,
      when: rng() < 0.5 ? "terminalFocus && !inputFocus" : null,
      conflicts: rng() < 0.2 ? [1 + Math.floor(rng() * 120)] : [],
      removed: rng() < 0.15 ? true : undefined,
      category: rng() < 0.2 ? (["window", "terminal", "agents", "customCat"] as const)[i % 4] : undefined,
      heldElsewhere: rng() < 0.05 ? true : undefined,
      args: rng() < 0.3 ? { step: i % 5, flags: [1, rng() < 0.5 ? undefined : 2], extra: undefined } : undefined,
    }));

    expect(sortBindings(bindings)).toEqual(sortBindingsRef(bindings));
    const grouped = buildGroupedRows(sortBindings(bindings));
    expect(grouped.rows.length).toBe(bindings.length);
    expect(grouped.meta.length).toBe(bindings.length);

    const queries: BindingQuery[] = [
      { text: "", conflictsOnly: false },
      { text: "split", conflictsOnly: false },
      { text: "tabs & panes", conflictsOnly: false },
      { text: "system-wide", conflictsOnly: false },
      { text: "ghostty", conflictsOnly: false },
      { text: "terminalFocus", conflictsOnly: false },
      { text: "", conflictsOnly: true },
      { text: "", conflictsOnly: false, filter: "modified" },
      { text: "", conflictsOnly: false, keyFilter: { key: "cmd+k", exact: false } },
      { text: "", conflictsOnly: false, keyFilter: { key: "cmd+k cmd+a", exact: true } },
      { text: "doesnotmatchzzz", conflictsOnly: false },
    ];
    for (const q of queries) {
      expect(filterBindings(bindings, q)).toEqual(filterBindingsRef(bindings, q));
    }

    // In-place binding mutation must invalidate WeakMap search cache.
    const mutable: Binding = { ...bindings[0]!, title: "Alpha Original", key: "cmd+a" };
    expect(textMatches(mutable, "alpha")).toBe(true);
    mutable.title = "Beta Renamed";
    expect(textMatches(mutable, "alpha")).toBe(false);
    expect(textMatches(mutable, "beta")).toBe(true);
    expect(strokes("  CMD+K   cmd+S ")).toEqual(["cmd+k", "cmd+s"]);

    // keepUnchanged preserves identical object identity (including JSON-equal args with omitted undefined / Date / boxed).
    const prev: Binding[] = [
      {
        ...bindings[0]!,
        id: 10,
        conflicts: [],
        args: { a: 1, b: undefined, when: new Date("2026-01-01T00:00:00.000Z") } as Record<string, unknown>,
      },
      {
        ...bindings[1]!,
        id: 11,
        conflicts: [],
        args: { a: 1 },
      },
    ];
    const next: Binding[] = [
      {
        ...bindings[0]!,
        id: 1,
        conflicts: [],
        args: { a: 1, when: "2026-01-01T00:00:00.000Z" },
      },
      {
        ...bindings[1]!,
        id: 2,
        conflicts: [],
        args: { a: 2 },
      },
    ];
    const kept = keepUnchanged(prev, next);
    expect(kept[0]).toBe(prev[0]);
    expect(kept[1]).not.toBe(prev[1]);
  });
});

describe("perf-wave37: direct/queue.ts mergeQueue structural identity retention", () => {
  test("preserves exact array and entry identity on unchanged rich queued prompts and detects deep diffs", () => {
    const listed = [
      {
        promptId: "p-1",
        prompt: "Check build logs",
        images: [{ id: "img-1", name: "shot.png", mimeType: "image/png", width: 800, height: 600 }],
        fromAgent: "worker-1",
        fromHarness: "claude",
        revision: 3,
      },
      {
        promptId: "p-2",
        prompt: "Summarize diff",
        subagentRetry: { agentId: "a-1", name: "Helper", error: "timeout" },
        revision: 4,
      },
    ];
    const first = mergeQueue([], listed);
    expect(first.length).toBe(2);

    // Same payload re-sent as fresh objects: mergeQueue keeps the exact array & entry identities.
    const listedClone = structuredClone(listed);
    const second = mergeQueue(first, listedClone);
    expect(second).toBe(first);
    expect(second[0]).toBe(first[0]);
    expect(second[1]).toBe(first[1]);

    // Deep mutation in nested subagentRetry must produce a fresh entry while keeping the unchanged sibling.
    const listedMutated = structuredClone(listed);
    listedMutated[1]!.subagentRetry!.error = "rate limit";
    const third = mergeQueue(first, listedMutated);
    expect(third).not.toBe(first);
    expect(third[0]).toBe(first[0]);
    expect(third[1]).not.toBe(first[1]);

    // Deep mutation in nested images list must produce a fresh entry while keeping the unchanged sibling.
    const listedImageMutated = structuredClone(listed);
    listedImageMutated[0]!.images = [
      { id: "img-1", name: "shot.png", mimeType: "image/png", width: 800, height: 600 },
      { id: "img-2", name: "shot-2.png", mimeType: "image/png", width: 640, height: 480 },
    ];
    const fourth = mergeQueue(first, listedImageMutated);
    expect(fourth).not.toBe(first);
    expect(fourth[0]).not.toBe(first[0]);
    expect(fourth[1]).toBe(first[1]);
  });
});

describe("perf-wave37: subagents/subsessions.ts SubsessionStore batched & JSON-free parity", () => {
  test("maintains exact sorted machine menus, identity retention, and notifications across bulk & single updates", () => {
    const store = new SubsessionStore();
    let infoEvents = 0;
    let nameEvents = 0;
    store.subscribe(() => {
      infoEvents += 1;
    });
    store.subscribeNames(() => {
      nameEvents += 1;
    });

    const sessions: AcpmuxSessionEntry[] = Array.from({ length: 80 }, (_, i) => ({
      sessionId: `s-${i}`,
      name: `cloud-${i % 3}/worker-${String(80 - i).padStart(3, "0")}`,
      displayName: `Worker ${i}`,
      shortName: `w${i}`,
      displayTitle: `Title ${i}`,
      title: `Title ${i}`,
      peer: `cloud-${i % 3}`,
      host: `cloud-${i % 3}`,
      hostKind: "cloud",
      harness: i % 2 === 0 ? "claude" : "codex",
      model: "claude-opus-4-6",
      effort: "high",
      cwd: `/repo/${i % 4}`,
      startedBy: i >= 5 ? `s-${i % 5}` : undefined,
      status: i % 4 === 0 ? "waiting" : i % 3 === 0 ? "running" : "idle",
      waitingOn: i % 4 === 0 ? { on: "question", prompt: `Approve ${i}?` } : undefined,
      doing: i % 3 === 0 ? "Running tests" : undefined,
      retry: i % 10 === 0 ? { attempt: 1, of: 3, reason: "capacity", nextAt: 5_000 } : undefined,
      formerNames: i % 5 === 0 ? [`legacy-${i}`] : undefined,
    }));

    store.set(sessions);
    expect(infoEvents).toBe(1);
    expect(nameEvents).toBe(1);

    // Verify machine menus are sorted identically to localeCompare + sessionId tie-break.
    for (const host of ["cloud-0", "cloud-1", "cloud-2"]) {
      const got = store.chatsOn(host);
      const expected = [...got].sort(
        (a, b) => a.name.localeCompare(b.name) || (a.sessionId < b.sessionId ? -1 : a.sessionId > b.sessionId ? 1 : 0),
      );
      expect(got).toEqual(expected);
      expect(got.length).toBeGreaterThan(20);
    }

    const prevInfo10 = store.get("s-10");
    const prevRun10 = store.run("s-10");
    const prevPlace10 = store.place("s-10");
    expect(prevInfo10).toBeDefined();

    // Clone entries without semantic changes: zero notifications, exact object identity kept.
    const cloned = sessions.map((s) => ({ ...s, formerNames: s.formerNames ? [...s.formerNames] : undefined }));
    store.set(cloned);
    expect(infoEvents).toBe(1);
    expect(nameEvents).toBe(1);
    expect(store.get("s-10")).toBe(prevInfo10);
    expect(store.run("s-10")).toBe(prevRun10);
    expect(store.place("s-10")).toBe(prevPlace10);

    // Mutate only non-name status field on s-10: info notifies, names do NOT notify, run/place keep identity.
    const statusChanged = cloned.map((s) =>
      s.sessionId === "s-10" ? { ...s, status: "running" as const, doing: "Compiling" } : s,
    );
    store.set(statusChanged);
    expect(infoEvents).toBe(2);
    expect(nameEvents).toBe(1);
    expect(store.get("s-10")?.doing).toBe("Compiling");
    expect(store.run("s-10")).toBe(prevRun10);

    // Bulk rename + removal updates machine menus and removes dropped sessions cleanly.
    const bulkMutated = statusChanged
      .filter((s) => s.sessionId !== "s-0" && s.sessionId !== "s-1")
      .map((s) => (s.sessionId === "s-3" ? { ...s, name: "cloud-0/aaa-first" } : s));
    store.set(bulkMutated);
    expect(nameEvents).toBe(2);
    expect(store.has("s-0")).toBe(false);
    expect(store.chatsOn("cloud-0")[0]?.name).toBe("aaa-first");
  });
});

describe("perf-wave37: ui/sameJsonValue top-level vs array nullish semantics", () => {
  test("distinguishes top-level undefined/toJSON=>undefined from null while coercing inside arrays", () => {
    expect(sameJsonValue(undefined, null)).toBe(false);
    expect(sameJsonValue(null, undefined)).toBe(false);
    expect(sameJsonValue(undefined, Number.NaN)).toBe(false);
    expect(sameJsonValue(() => 1, null)).toBe(false);
    expect(sameJsonValue(Symbol("s"), null)).toBe(false);
    expect(sameJsonValue({ toJSON: () => undefined }, null)).toBe(false);
    expect(sameJsonValue({ toJSON: () => undefined }, undefined)).toBe(true);
    expect(sameJsonValue(Number.NaN, null)).toBe(true);
    expect(sameJsonValue(Number.POSITIVE_INFINITY, null)).toBe(true);
    expect(sameJsonValue([undefined, () => 1, Symbol("s"), Number.NaN], [null, null, null, null])).toBe(true);
    expect(sameJsonValue({ a: undefined }, { a: null })).toBe(false);
    expect(sameJsonValue({ a: { toJSON: () => undefined } }, {})).toBe(true);
    expect(sameJsonValue({ a: { toJSON: () => undefined } }, { a: null })).toBe(false);
    expect(() => sameJsonValue(1n, 1n)).toThrow(TypeError);
  });
});
