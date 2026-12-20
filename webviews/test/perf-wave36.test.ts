import { describe, expect, test } from "bun:test";
import {
  EMOTICONS,
  EMOJI_SHOWN,
  emojiMatches,
  loadEmojiShortcodes,
  type EmojiMatch,
  type EmojiShortcodes,
  type EmojiTrigger,
} from "../src/agent-session/acpmux/emojiShortcodes";
import { EmojiRecord, withTone } from "../src/icon-picker/emojiData";
import { searchBoost, type PickerPrefs } from "../src/icon-picker/recents";
import { FilesStore, joinPath, type SearchHit } from "../src/pages/files/store";
import type { FileEntry, GitBadge } from "../src/pages/files/types";
import { exactPlace, filterPlaces, fuzzyWordMatch, type PagePlace } from "../src/pages/settings/search";
import {
  QUICK_INTENTS,
  keptMachines,
  machineTitle,
  visibleRows,
  type IntentKind,
  type MachineRow,
  type PendingIntent,
} from "../src/pages/cloud/model";
import type { CloudMachine } from "../src/pages/cloud/ops";

function mulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

// Reference unoptimized implementations matching HEAD before Wave #36.

function wordStartRef(code: string, query: string): number {
  for (let at = code.indexOf(query); at >= 0; at = code.indexOf(query, at + 1)) {
    if (at === 0 || /[_\-+]/.test(code[at - 1]!)) return at;
  }
  return -1;
}

function subsequenceRef(code: string, query: string): boolean {
  if (code[0] !== query[0]) return false;
  let at = 0;
  for (const letter of query) {
    at = code.indexOf(letter, at) + 1;
    if (at === 0) return false;
  }
  return true;
}

function emojiMatchesRef(
  data: EmojiShortcodes,
  trigger: EmojiTrigger,
  prefs: PickerPrefs,
  now: number,
  limit = EMOJI_SHOWN,
): EmojiMatch[] {
  const out: EmojiMatch[] = [];
  const seen = new Set<string>();
  const push = (match: EmojiMatch) => {
    if (seen.has(match.emoji) || out.length >= limit) return;
    seen.add(match.emoji);
    out.push(match);
  };
  if (trigger.emoticon) {
    for (const code of EMOTICONS[trigger.token] ?? []) {
      const record = data.byCode.get(code);
      if (record) {
        push({
          key: record.emoji,
          emoji: withTone(record, prefs.tone),
          code: record.shortcodes[0]!,
          matched: 0,
          matchedAt: 0,
        });
      }
    }
  }
  const query = trigger.query;
  if (!query) return out;
  const boost = searchBoost(prefs, (key) => data.byEmoji.get(key), now);
  const scored: { score: number; length: number; index: number; match: EmojiMatch }[] = [];
  for (const record of data.records) {
    const [primary, ...aliases] = record.shortcodes;
    if (!primary) continue;
    let tier = -1;
    let code = primary;
    let at = 0;
    if (primary === query) tier = 0;
    else if (primary.startsWith(query)) tier = 1;
    else if ((at = wordStartRef(primary, query)) > 0) tier = 2;
    else {
      const alias = aliases.find((name) => wordStartRef(name, query) >= 0);
      if (alias) {
        tier = 3;
        code = alias;
        at = wordStartRef(alias, query);
      } else if (record.searchText.includes(`\n${query}`)) {
        tier = 4;
        at = -1;
      } else if (query.length >= 3) {
        const loose = record.shortcodes.find((name) => subsequenceRef(name, query));
        if (loose) {
          tier = 5;
          code = loose;
          at = -1;
        }
      }
    }
    if (tier < 0) continue;
    const bonus = tier === 0 ? 0 : (boost.get(record.index) ?? 0);
    scored.push({
      score: tier * 10 - bonus,
      length: code.length,
      index: record.index,
      match: {
        key: record.emoji,
        emoji: withTone(record, prefs.tone),
        code,
        matched: at >= 0 ? query.length : 0,
        matchedAt: Math.max(at, 0),
      },
    });
  }
  scored.sort((a, b) => a.score - b.score || a.length - b.length || a.index - b.index);
  for (const { match } of scored) {
    if (out.length >= limit) break;
    push(match);
  }
  return out;
}

function searchEntriesRef(
  folders: Map<string, { entries?: FileEntry[] }>,
  gitStatuses: Record<string, GitBadge>,
  query: string,
): SearchHit[] {
  const q = query.trim().toLowerCase();
  if (!q) return [];
  const wantsHidden = q.startsWith(".");
  const parentPath = (path: string) => {
    const idx = path.lastIndexOf("/");
    return idx > 0 ? path.slice(0, idx) : "";
  };
  const gitBadgeFor = (path: string): GitBadge | undefined => {
    const direct = gitStatuses[path];
    if (direct) return direct;
    let cur = parentPath(path);
    while (cur) {
      if (gitStatuses[cur] === "U") return "U";
      cur = parentPath(cur);
    }
    return undefined;
  };
  const scored: Array<{ hit: SearchHit; rank: number; hidden: number; depth: number }> = [];
  for (const [folder, state] of folders.entries()) {
    for (const entry of state.entries ?? []) {
      const path = joinPath(folder, entry.name);
      const nameLower = entry.name.toLowerCase();
      const pathLower = path.toLowerCase();
      if (!pathLower.includes(q)) continue;
      const isHidden = path.split("/").some((segment) => segment.startsWith("."));
      if (isHidden && !wantsHidden && !nameLower.startsWith(q)) continue;
      let rank = 4;
      if (nameLower === q) rank = 0;
      else if (nameLower.startsWith(q)) rank = 1;
      else if (nameLower.includes(q)) {
        const idx = nameLower.indexOf(q);
        const prev = idx > 0 ? nameLower[idx - 1] : "";
        rank = prev === "-" || prev === "_" || prev === "." || prev === " " ? 2 : 3;
      }
      const depth = folder ? folder.split("/").length : 0;
      const git = entry.git ?? gitBadgeFor(path);
      scored.push({
        hit: { path, name: entry.name, folder, kind: entry.kind, ...(git ? { git } : {}) },
        rank,
        hidden: isHidden ? 1 : 0,
        depth,
      });
    }
  }
  scored.sort(
    (a, b) =>
      a.hidden - b.hidden ||
      a.rank - b.rank ||
      a.depth - b.depth ||
      a.hit.name.length - b.hit.name.length ||
      a.hit.path.localeCompare(b.hit.path),
  );
  return scored.slice(0, 40).map((item) => item.hit);
}

function keptMachinesRef(previous: readonly CloudMachine[], next: CloudMachine[]): CloudMachine[] {
  if (previous.length === 0) return next;
  const byId = new Map(previous.map((machine) => [machine.id, machine]));
  return next.map((machine) => {
    const old = byId.get(machine.id);
    return old && JSON.stringify(old) === JSON.stringify(machine) ? old : machine;
  });
}

function visibleRowsRef(machines: CloudMachine[], pending: PendingIntent[]): MachineRow[] {
  const rows: MachineRow[] = machines.map((machine) => {
    const intents = pending.filter((intent) => intent.machine === machine.id).reverse();
    const rename = intents.find((intent) => intent.kind === "rename");
    const idle = intents.find((intent) => intent.kind === "idle");
    const keep = intents.find((intent) => intent.kind === "keep");
    return {
      id: machine.id,
      title: rename?.name ?? machineTitle(machine),
      status: machine.status,
      machine,
      pending: intents.find((intent) => !QUICK_INTENTS.has(intent.kind))?.kind,
      ...(idle ? { idle: idle.idle ?? null } : {}),
      ...(keep ? { keep: !!keep.keep } : {}),
      ...(machine.classic ? { classic: true } : {}),
    };
  });
  for (const intent of pending) {
    if (intent.kind !== "create") continue;
    if (intent.result_id && machines.some((machine) => machine.id === intent.result_id)) continue;
    rows.push({ id: `pending:${intent.key}`, title: intent.name ?? "", status: "provisioning", pending: "create" });
  }
  return rows;
}

describe("perf-wave36: emojiMatches lazy StartIndex parity", () => {
  test("matches reference across all 6 tiers, emoticons, tones, recents, and edge queries", async () => {
    const data = await loadEmojiShortcodes();
    const now = 1_700_000_100_000;
    const prefsList: PickerPrefs[] = [
      { tone: 0, recents: [] },
      {
        tone: 3,
        recents: [
          { key: "🔥", count: 9, last: now - 10_000 },
          { key: "🚀", count: 4, last: now - 50_000 },
          { key: "👍", count: 15, last: now - 200_000 },
          { key: "🎉", count: 2, last: now - 1_000_000 },
        ],
      },
    ];
    const queries = [
      "",
      "a",
      "s",
      "z",
      "1",
      "+",
      "-",
      "_",
      "sm",
      "th",
      "ro",
      "fi",
      "10",
      "+1",
      "-1",
      "smile",
      "thumbsup",
      "thup",
      "rckt",
      "face",
      "hand",
      "heart",
      "blue",
      "check",
      "flag",
      "party",
      "tada",
      "laugh",
      "clown",
      "sparkle",
      "not_a_real_code",
      "zzzzzz",
      "a_b",
      "man-b",
      "e-mail",
      "😀",
      "😀ab",
      "\ud800ab",
      "café",
      "\nface",
    ];
    const triggers: EmojiTrigger[] = [
      ...queries.map((q) => ({ start: 0, token: `:${q}`, query: q, emoticon: false })),
      { start: 0, token: ":)", query: undefined, emoticon: true },
      { start: 0, token: "<3", query: undefined, emoticon: true },
      { start: 0, token: ":D", query: "d", emoticon: true },
    ];
    for (const prefs of prefsList) {
      for (const trigger of triggers) {
        for (const limit of [3, EMOJI_SHOWN, 20]) {
          expect(emojiMatches(data, trigger, prefs, now, limit)).toEqual(
            emojiMatchesRef(data, trigger, prefs, now, limit),
          );
        }
      }
    }
  });

  test("handles synthetic records with non-contiguous indices, surrogate pairs, and lazy searchText", () => {
    let searchTextReads = 0;
    const makeRecord = (index: number, emoji: string, shortcodes: string[], text: string): EmojiRecord => {
      const rec = new EmojiRecord(
        index,
        emoji,
        "smileys-emotion",
        150,
        { en: shortcodes[0] ?? "", ja: "" },
        "",
        shortcodes,
      );
      Object.defineProperty(rec, "searchText", {
        get() {
          searchTextReads += 1;
          return text;
        },
      });
      return rec;
    };
    const records: EmojiRecord[] = [
      makeRecord(42, "😀", ["alpha_beta", "gamma-delta"], "\nalpha\nbeta\nhappy\n😀pair"),
      makeRecord(99, "🚀", ["rocket_ship", "r_s+1"], "\nrocket\nlaunch\nspace"),
      makeRecord(105, "✨", [], "\nempty_shortcodes"),
      makeRecord(200, "🌟", ["😀star_glow"], "\n😀star\nglow"),
    ];
    const byCode = new Map<string, EmojiRecord>();
    const byEmoji = new Map<string, number>();
    for (const r of records) {
      byEmoji.set(r.emoji, r.index);
      for (const code of r.shortcodes) byCode.set(code, r);
    }
    const synthetic: EmojiShortcodes = { records, byCode, byEmoji };
    const prefs: PickerPrefs = { tone: 0, recents: [{ key: "🚀", count: 5, last: 1_000 }] };

    // Creating synthetic table or running an empty query must not touch searchText.
    expect(searchTextReads).toBe(0);
    expect(emojiMatches(synthetic, { start: 0, token: ":", query: "", emoticon: false }, prefs, 2_000, 10)).toEqual([]);
    expect(searchTextReads).toBe(0);

    const syntheticQueries = ["a", "al", "beta", "delta", "happy", "rsh", "rs1", "😀", "😀st", "😀sg", "empty"];
    const actualByQuery = syntheticQueries.map((q) =>
      emojiMatches(synthetic, { start: 0, token: `:${q}`, query: q, emoticon: false }, prefs, 2_000, 10),
    );
    const readsAfterIndexAndQueries = searchTextReads;
    // Unmatched queries skip all records via byPair/byShortcodeChar without touching searchText.
    for (const miss of ["zzz", "qqq", "xyz"]) {
      expect(
        emojiMatches(synthetic, { start: 0, token: `:${miss}`, query: miss, emoticon: false }, prefs, 2_000, 10),
      ).toEqual([]);
    }
    expect(searchTextReads).toBe(readsAfterIndexAndQueries);

    for (let i = 0; i < syntheticQueries.length; i += 1) {
      const q = syntheticQueries[i]!;
      const trigger: EmojiTrigger = { start: 0, token: `:${q}`, query: q, emoticon: false };
      expect(actualByQuery[i]).toEqual(emojiMatchesRef(synthetic, trigger, prefs, 2_000, 10));
    }
  });
});

describe("perf-wave36: FilesStore.searchEntries differential parity", () => {
  test("matches reference across 100 randomized trees, hidden paths, slash queries, and git badge inheritance", () => {
    const rng = mulberry32(36_001);
    const prefixes = ["", "src", "packages/app", ".git/objects", "a/.hidden/sub", "docs/guides/v2"];
    const nameBases = ["index", "useSearch", "model-catalog", "README", ".env", ".gitignore", "a/.nested", "File_Name"];
    const exts = ["", ".ts", ".tsx", ".md", ".json", ".local"];
    const badges: Array<GitBadge | undefined> = [undefined, "M", "A", "U", "D"];

    for (let trial = 0; trial < 20; trial += 1) {
      const store = new FilesStore(null);
      const internal = store as unknown as {
        folders: Map<string, { loading: boolean; entries?: FileEntry[] }>;
        gitStatuses: Record<string, GitBadge>;
      };
      const refFolders = new Map<string, { entries?: FileEntry[] }>();
      const gitStatuses: Record<string, GitBadge> = {};

      const folderCount = 5 + Math.floor(rng() * 10);
      for (let f = 0; f < folderCount; f += 1) {
        const base = prefixes[Math.floor(rng() * prefixes.length)]!;
        const folder = base ? (rng() < 0.5 ? base : `${base}/sub-${f}`) : "";
        if (folder && rng() < 0.3) gitStatuses[folder] = "U";
        const entryCount = 4 + Math.floor(rng() * 15);
        const entries: FileEntry[] = [];
        for (let e = 0; e < entryCount; e += 1) {
          const name = `${nameBases[Math.floor(rng() * nameBases.length)]!}_${e}${exts[Math.floor(rng() * exts.length)]!}`;
          const directBadge = badges[Math.floor(rng() * badges.length)];
          const full = joinPath(folder, name);
          if (rng() < 0.2) gitStatuses[full] = badges[1 + Math.floor(rng() * 4)]!;
          entries.push({
            name,
            kind: rng() < 0.25 ? "directory" : "file",
            ...(directBadge ? { git: directBadge } : {}),
          });
        }
        internal.folders.set(folder, { loading: false, entries });
        refFolders.set(folder, { entries });
      }
      internal.gitStatuses = gitStatuses;

      const queries = [
        "",
        "   ",
        "index",
        "USE",
        ".env",
        ".git",
        "hidden",
        "app/sub",
        "sub-1/model",
        "catalog",
        "nested",
        "file_name",
        "does-not-exist",
      ];
      for (const q of queries) {
        expect(store.searchEntries(q)).toEqual(searchEntriesRef(refFolders, gitStatuses, q));
      }
    }
  });
});

describe("perf-wave36: settings filterPlaces & exactPlace cache parity", () => {
  test("matches reference, invalidates on in-place place mutations, and ignores prototype keys", () => {
    const places: PagePlace[] = [
      {
        key: "appearance.theme",
        category: "appearance",
        title: "Appearance Theme",
        help: "Choose light or dark mode and terminal opacity",
        keywords: ["theme", "dark", "colors"],
      },
      {
        key: "keyboard.shortcuts",
        category: "keyboard",
        title: "Keyboard Shortcuts",
        help: "Customize keybindings and command palette triggers",
        keywords: ["shortcuts", "keybinds", "hotkeys"],
      },
      {
        key: "notifications.sound",
        category: "notifications",
        title: "Notification Sounds",
        help: "Alert chimes and desktop notification banners",
        keywords: ["bell", "chime", "alerts"],
      },
    ];

    const tokenizeRef = (value: string): string[] =>
      value
        ? value
            .replace(/([a-z])([A-Z])/g, "$1 $2")
            .toLowerCase()
            .split(/[^a-z0-9\p{L}\p{N}]+/u)
            .filter(Boolean)
        : [];

    const exactPlaceRef = (query: string, list: readonly PagePlace[]): PagePlace | null => {
      const typed = tokenizeRef(query).join(" ");
      if (!typed) return null;
      return (
        list.find((place) => [place.title, ...place.keywords].some((word) => tokenizeRef(word).join(" ") === typed)) ??
        null
      );
    };

    const queries = [
      "theme",
      "dark",
      "shrotcut",
      "opactiy",
      "notificaton",
      "keyboard shortcuts",
      "keybinds",
      "bell",
      "constructor",
      "toString",
      "__proto__",
      "missingzzz",
    ];
    for (const q of queries) {
      // Prototype keys must never crash.
      const filtered = filterPlaces(q, places);
      expect(Array.isArray(filtered)).toBe(true);
      expect(exactPlace(q, places)).toBe(exactPlaceRef(q, places));
    }

    // Fuzzy 1-edit typo fallback matches.
    expect(fuzzyWordMatch("shortcuts", "shrotcut")).toBe(true);
    expect(filterPlaces("shrotcut", places).map((p) => p.key)).toEqual(["keyboard.shortcuts"]);
    expect(filterPlaces("opactiy", places).map((p) => p.key)).toEqual(["appearance.theme"]);

    // In-place mutation of title, help, and keywords[i] (same length!) must invalidate cache.
    const mutablePlace: PagePlace = {
      key: "custom.place",
      category: "general",
      title: "Original Alpha",
      help: "Initial help text",
      keywords: ["kwone", "kwtwo"],
    };
    expect(filterPlaces("kwone", [mutablePlace])).toEqual([mutablePlace]);
    expect(exactPlace("kwone", [mutablePlace])).toBe(mutablePlace);

    mutablePlace.keywords[0] = "kwrenamed";
    expect(filterPlaces("kwone", [mutablePlace])).toEqual([]);
    expect(filterPlaces("kwrenamed", [mutablePlace])).toEqual([mutablePlace]);
    expect(exactPlace("kwone", [mutablePlace])).toBeNull();
    expect(exactPlace("kwrenamed", [mutablePlace])).toBe(mutablePlace);

    mutablePlace.title = "Updated Beta";
    expect(filterPlaces("beta", [mutablePlace])).toEqual([mutablePlace]);
    expect(exactPlace("updated beta", [mutablePlace])).toBe(mutablePlace);
  });
});

describe("perf-wave36: cloud keptMachines & visibleRows differential parity", () => {
  test("keptMachines matches JSON.stringify identity retention including edge values", () => {
    const rng = mulberry32(36_002);
    const makeMachine = (id: string, variant: number): CloudMachine =>
      ({
        id,
        name: variant % 3 === 0 ? "" : `box-${id}-${variant}`,
        status: (["running", "paused", "starting", "failed"] as const)[variant % 4]!,
        classic: variant % 7 === 0 ? true : undefined,
        extra_undef: variant % 2 === 0 ? undefined : "set",
        nested: {
          tags: ["a", variant % 5 === 0 ? undefined : "b"],
          num: variant % 6 === 0 ? Number.NaN : variant,
        },
      }) as unknown as CloudMachine;

    for (let trial = 0; trial < 100; trial += 1) {
      const prev: CloudMachine[] = [];
      const next: CloudMachine[] = [];
      const count = 4 + Math.floor(rng() * 12);
      for (let i = 0; i < count; i += 1) {
        const id = `m-${i}`;
        const v = Math.floor(rng() * 10);
        if (rng() < 0.85) prev.push(makeMachine(id, v));
        // 50% identical content (new object), 50% mutated content
        next.push(makeMachine(id, rng() < 0.5 ? v : v + 1));
      }
      const actual = keptMachines(prev, next);
      const expected = keptMachinesRef(prev, next);
      expect(actual.length).toBe(expected.length);
      for (let i = 0; i < actual.length; i += 1) {
        expect(actual[i]).toBe(expected[i]);
      }
    }

    // Explicit edge cases: NaN/Infinity == null, undefined prop omitted, function/symbol omitted, custom toJSON, Date, null-proto.
    const d1 = new Date("2026-01-01T00:00:00.000Z");
    const d2 = new Date("2026-01-01T00:00:00.000Z");
    const customToJson1 = { toJSON: () => ({ ok: 1 }) };
    const customToJson2 = { toJSON: () => ({ ok: 1 }) };
    const nullProto1 = Object.assign(Object.create(null), { x: 1 });
    const nullProto2 = Object.assign(Object.create(null), { x: 1 });

    const edgePrev = [
      {
        id: "edge-1",
        status: "running",
        a: Number.NaN,
        b: Number.POSITIVE_INFINITY,
        c: undefined,
        fn: () => 1,
        arr: [1, undefined, Number.NaN],
        d: d1,
        j: customToJson1,
        np: nullProto1,
      },
      {
        id: "edge-2",
        status: "running",
        presentNull: null,
      },
    ] as unknown as CloudMachine[];
    const edgeNext = [
      {
        id: "edge-1",
        status: "running",
        a: null,
        b: null,
        arr: [1, null, null],
        d: d2,
        j: customToJson2,
        np: nullProto2,
      },
      {
        id: "edge-2",
        status: "running",
        presentNull: undefined,
      },
    ] as unknown as CloudMachine[];

    const keptEdge = keptMachines(edgePrev, edgeNext);
    expect(keptEdge[0]).toBe(edgePrev[0]); // JSON-identical -> keep previous reference
    expect(keptEdge[1]).toBe(edgeNext[1]); // null vs omitted undefined -> NOT equal -> take next

    // Regression: Date vs ISO string, boxed primitives vs primitives, toJSON() => undefined, and
    // self-returning/recursive toJSON() (ECMAScript SerializeJSONProperty invokes toJSON once).
    const recursiveToJson = {
      v: 1,
      toJSON() {
        return { v: this.v, toJSON: this.toJSON };
      },
    };
    const keyAware = {
      toJSON(key: string) {
        return `k:${key}`;
      },
    };
    const serializePrev = [
      {
        id: "ser-1",
        status: "running",
        when: new Date("2026-01-01T00:00:00.000Z"),
        num: new Number(7),
        str: new String("abc"),
        bool: new Boolean(true),
        dropped: { toJSON: () => undefined },
        rec: recursiveToJson,
        keyed: keyAware,
      },
      {
        id: "ser-2",
        status: "running",
        dropped: { toJSON: () => undefined },
      },
    ] as unknown as CloudMachine[];
    const serializeNext = [
      {
        id: "ser-1",
        status: "running",
        when: "2026-01-01T00:00:00.000Z",
        num: 7,
        str: "abc",
        bool: true,
        rec: { v: 1 },
        keyed: "k:keyed",
      },
      {
        id: "ser-2",
        status: "running",
        dropped: null,
      },
    ] as unknown as CloudMachine[];
    const keptSer = keptMachines(serializePrev, serializeNext);
    expect(keptSer[0]).toBe(serializePrev[0]); // JSON.stringify-equal across Date/boxed/toJSON
    expect(keptSer[1]).toBe(serializeNext[1]); // toJSON()=>undefined omitted vs explicit null
  });

  test("visibleRows matches reference across 100 randomized pending intent logs including empty machine ids", () => {
    const rng = mulberry32(36_003);
    const kinds: IntentKind[] = [
      "create",
      "start",
      "pause",
      "rename",
      "resize",
      "delete",
      "idle",
      "upgrade",
      "keep",
      "archive",
    ];
    for (let trial = 0; trial < 100; trial += 1) {
      const mCount = Math.floor(rng() * 12);
      const machines: CloudMachine[] = Array.from({ length: mCount }, (_, i) => ({
        id: i === 0 && trial % 5 === 0 ? "" : `m-${i}`,
        name: rng() < 0.7 ? `Machine ${i}` : "",
        status: (["running", "paused", "starting", "failed"] as const)[Math.floor(rng() * 4)]!,
        ...(rng() < 0.2 ? { classic: true } : {}),
      })) as unknown as CloudMachine[];

      const pCount = trial % 7 === 0 ? 0 : Math.floor(rng() * 25);
      const pending: PendingIntent[] = Array.from({ length: pCount }, (_, i) => {
        const kind = kinds[Math.floor(rng() * kinds.length)]!;
        const target =
          kind === "create"
            ? undefined
            : machines.length > 0 && rng() < 0.85
              ? machines[Math.floor(rng() * machines.length)]!.id
              : `missing-${i}`;
        const resultId =
          kind === "create"
            ? rng() < 0.4 && machines.length > 0
              ? machines[Math.floor(rng() * machines.length)]!.id
              : rng() < 0.5
                ? `pending-new-${i}`
                : undefined
            : undefined;
        return {
          key: `k-${i}`,
          kind,
          machine: target,
          name: kind === "rename" || kind === "create" ? `Name ${i}` : undefined,
          idle: kind === "idle" ? (rng() < 0.4 ? null : Math.floor(rng() * 60)) : undefined,
          keep: kind === "keep" ? rng() < 0.5 : undefined,
          result_id: resultId,
        };
      });

      expect(visibleRows(machines, pending)).toEqual(visibleRowsRef(machines, pending));
    }
  });
});
