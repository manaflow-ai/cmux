import { describe, expect, test } from "bun:test";
import { folderOrderedPaths, planPierreFileTreeRefresh } from "../src/file-tree-refresh";
import { LayeredMap } from "../src/agent-session/acpmux/conversation/layeredMap";
import {
  linkPlace,
  linkPlacesVersion,
  MAX_PLACES,
  parseLinkPlaces,
  setLinkPlaces,
  subscribeLinkPlaces,
  updateLinkPlaces,
} from "../src/agent-session/acpmux/chips/cmuxLinkPlaces";
import { KEYCAP_MODIFIERS, KEYCAP_THEN, keycapKeys, keycapLegend, keycapStrokes } from "../src/ui/keycapLegend";
import {
  createDiffViewerLabelResolver,
  diffGitStrings,
  diffViewerLabelsFor,
  type DiffViewerLabelKey,
} from "../src/labels";
import englishDiffLabels from "../src/pages/diff/generated/locales/en.json";
import { automationState, openChanges, type AutomationHost } from "../src/agent-session/acpmux/automation";
import type { AcpmuxRow, AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import { liveLead, retryParts, retryQuietMs } from "../src/agent-session/acpmux/conversation/thinkingModel";
import type { Translate } from "../src/agent-session/acpmux/i18n";
import { keyHintIsWord, keyHintParts, keyHintSource, keyHintStrokes } from "../src/ui/keyHintModel";

function mulberry32(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

describe("Wave 53A: file-tree-refresh.ts", () => {
  type RefFolder = { entries: (RefFolder | string)[]; folders: Map<string, RefFolder> };
  function refFolderOrderedPaths(paths: readonly string[]): string[] {
    const root: RefFolder = { entries: [], folders: new Map() };
    for (const path of paths) {
      let folder = root;
      let start = 0;
      for (let slash = path.indexOf("/"); slash >= 0; slash = path.indexOf("/", start)) {
        const name = path.slice(start, slash);
        start = slash + 1;
        let next = folder.folders.get(name);
        if (next == null) {
          next = { entries: [], folders: new Map() };
          folder.folders.set(name, next);
          folder.entries.push(next);
        }
        folder = next;
      }
      folder.entries.push(path);
    }
    const ordered: string[] = [];
    const visit = (folder: RefFolder) => {
      for (const entry of folder.entries) {
        if (typeof entry === "string") ordered.push(entry);
        else visit(entry);
      }
    };
    visit(root);
    return ordered;
  }

  test("folderOrderedPaths matches reference on edge cases and clustered/interleaved trees", () => {
    const cases: string[][] = [
      [],
      ["README.md"],
      ["a.ts", "b.ts", "c.ts"],
      ["src/a.ts", "src/b.ts", "test/a.test.ts", "src/c.ts", "README.md", "src/sub/x.ts", "src/sub/y.ts"],
      ["a//b.ts", "a//c.ts", "/leading/a.ts", "/leading/b.ts", "trailing/", "a/b/c", "a/b/c"],
    ];
    for (const paths of cases) {
      expect(folderOrderedPaths(paths)).toEqual(refFolderOrderedPaths(paths));
    }
  });

  test("folderOrderedPaths matches reference on 500 deterministic randomized paths", () => {
    const rng = mulberry32(5301);
    const dirs = ["", "src", "src/a", "src/a/b", "src/a/c", "webviews/src/ui", "webviews/test", "a//b"];
    const paths: string[] = [];
    for (let i = 0; i < 500; i += 1) {
      const dir = dirs[Math.floor(rng() * dirs.length)]!;
      const file = `file_${i % 40}.ts`;
      paths.push(dir ? `${dir}/${file}` : file);
    }
    expect(folderOrderedPaths(paths)).toEqual(refFolderOrderedPaths(paths));
  });

  test("planPierreFileTreeRefresh handles append and reset paths", () => {
    const prev = { paths: ["a.ts", "b.ts"], revision: 1 };
    expect(planPierreFileTreeRefresh(null, { paths: ["a.ts"] }, ["a.ts"])).toEqual({ kind: "reset" });
    expect(
      planPierreFileTreeRefresh(prev, { previousRevision: 1, paths: ["a.ts", "b.ts", "c.ts"] }, [
        "a.ts",
        "b.ts",
        "c.ts",
      ]),
    ).toEqual({
      kind: "append",
      addedPaths: ["c.ts"],
      requiresFullGitStatus: false,
      sourceFollowsPrevious: true,
    });
    expect(planPierreFileTreeRefresh(prev, { paths: ["a.ts", "x.ts", "c.ts"] }, ["a.ts", "x.ts", "c.ts"])).toEqual({
      kind: "reset",
    });
  });
});

describe("Wave 53A: layeredMap.ts", () => {
  test("differential parity against plain Map across 400 randomized operations", () => {
    const rng = mulberry32(5302);
    const oracle = new Map<string, number>();
    let current = LayeredMap.empty<number>();
    const snapshots: Array<{ map: LayeredMap<number>; copy: Map<string, number> }> = [];

    for (let step = 0; step < 400; step += 1) {
      const op = rng();
      if (op < 0.7) {
        const delta = new Map<string, number | undefined>();
        const batch = 1 + Math.floor(rng() * 6);
        for (let b = 0; b < batch; b += 1) {
          const key = `k-${Math.floor(rng() * 80)}`;
          if (rng() < 0.25) {
            delta.set(key, undefined);
            oracle.delete(key);
          } else {
            const val = Math.floor(rng() * 500);
            delta.set(key, val);
            oracle.set(key, val);
          }
        }
        current = current.with(delta);
      } else if (op < 0.85) {
        // Keep-all retain returns identical reference
        const same = current.retain(() => true);
        expect(same).toBe(current);
      } else {
        const mod = 2 + Math.floor(rng() * 4);
        const keep = (k: string) => Number(k.slice(2)) % mod !== 0;
        for (const k of oracle.keys()) if (!keep(k)) oracle.delete(k);
        current = current.retain(keep);
      }

      expect(current.size).toBe(oracle.size);
      const gotKeys = [...current.keys()];
      expect(gotKeys.length).toBe(oracle.size);
      expect(new Set(gotKeys)).toEqual(new Set(oracle.keys()));
      for (let i = 0; i < 80; i += 1) {
        const key = `k-${i}`;
        expect(current.get(key)).toBe(oracle.get(key));
        expect(current.has(key)).toBe(oracle.has(key));
      }

      if (step % 50 === 0) {
        snapshots.push({ map: current, copy: new Map(oracle) });
      }
    }

    // Immutability check on historical snapshots
    for (const snap of snapshots) {
      expect(snap.map.size).toBe(snap.copy.size);
      for (const [k, v] of snap.copy) expect(snap.map.get(k)).toBe(v);
    }
  });

  test("tombstone deletion, re-insertion, no-op delta, and empty retain", () => {
    const base = new Map<string, number>();
    for (let i = 0; i < 40; i += 1) base.set(`r-${i}`, i);
    const m0 = LayeredMap.empty<number>().with(base);
    expect(m0.with(new Map())).toBe(m0);
    expect(m0.with(new Map([["r-0", 0]]))).toBe(m0);
    expect(m0.with(new Map([["missing", undefined]]))).toBe(m0);

    const m1 = m0.with(new Map([["r-5", undefined]]));
    expect(m1.get("r-5")).toBeUndefined();
    expect(m1.has("r-5")).toBe(false);
    expect(m1.size).toBe(39);
    expect(m0.get("r-5")).toBe(5);

    const m2 = m1.with(new Map([["r-5", 999]]));
    expect(m2.get("r-5")).toBe(999);
    expect(m2.size).toBe(40);
    expect(m1.get("r-5")).toBeUndefined();
  });
});

describe("Wave 53A: cmuxLinkPlaces.ts", () => {
  const hex = (n: number) => n.toString(16).padStart(32, "0");

  test("parseLinkPlaces validates kinds, hex ids, trims whitespace, and caps lengths", () => {
    const wsId = `ws_${hex(1)}`;
    const paneId = `pane_${hex(2)}`;
    const tabId = `tab_${hex(3)}`;
    const longTitle = "x".repeat(300);
    const parsed = parseLinkPlaces([
      { id: wsId, kind: "workspace", title: "\u00a0 Main \ufeff", host: " example-host " },
      { id: paneId, kind: "pane", title: longTitle, workspace: "Main" },
      { id: tabId, kind: "tab", title: "Editor", host: "   ", workspace: "" },
      // Invalid entries
      { id: `ws_${hex(0xabc4).toUpperCase()}`, kind: "workspace", title: "UpperHex" },
      { id: `ws_${"a".repeat(31)}`, kind: "workspace", title: "ShortHex" },
      { id: `ws_${"a".repeat(33)}`, kind: "workspace", title: "LongHex" },
      { id: `pane_${hex(5)}`, kind: "workspace", title: "PrefixMismatch" },
      { id: `tab_${hex(6)}`, kind: "other", title: "BadKind" },
      { id: `ws_${hex(7)}`, kind: "workspace", title: "   \u00a0  " },
      null,
      42,
    ]);
    expect(parsed.size).toBe(3);
    expect(parsed.get(wsId)).toEqual({ id: wsId, kind: "workspace", title: "Main", host: "example-host" });
    expect(parsed.get(paneId)).toEqual({ id: paneId, kind: "pane", title: "x".repeat(256), workspace: "Main" });
    expect(parsed.get(tabId)).toEqual({ id: tabId, kind: "tab", title: "Editor" });
    expect("host" in parsed.get(tabId)!).toBe(false);
    expect("workspace" in parsed.get(tabId)!).toBe(false);
    expect(MAX_PLACES).toBe(4096);
  });

  test("updateLinkPlaces handles single-item, multi-item, unheld, unchanged, and duplicate revert pushes", () => {
    const ws1 = `ws_${hex(10)}`;
    const ws2 = `ws_${hex(11)}`;
    const wsUnheld = `ws_${hex(99)}`;
    setLinkPlaces([
      { id: ws1, kind: "workspace", title: "Alpha" },
      { id: ws2, kind: "workspace", title: "Beta", host: "example-host" },
    ]);
    let wakes = 0;
    const unsub = subscribeLinkPlaces(() => {
      wakes += 1;
    });
    const v0 = linkPlacesVersion();

    // Single-item unheld & unchanged: no wake
    updateLinkPlaces([{ id: wsUnheld, kind: "workspace", title: "Nope" }]);
    updateLinkPlaces([{ id: ws1, kind: "workspace", title: "Alpha" }]);
    expect(wakes).toBe(0);
    expect(linkPlacesVersion()).toBe(v0);

    // Single-item change: wakes once
    updateLinkPlaces([{ id: ws1, kind: "workspace", title: "Alpha 2" }]);
    expect(wakes).toBe(1);
    expect(linkPlacesVersion()).toBe(v0 + 1);
    expect(linkPlace(ws1)?.title).toBe("Alpha 2");

    // Multi-item duplicate change-then-revert back to held: no wake
    updateLinkPlaces([
      { id: ws1, kind: "workspace", title: "Temporary" },
      { id: ws1, kind: "workspace", title: "Alpha 2" },
      { id: wsUnheld, kind: "workspace", title: "Ignored" },
    ]);
    expect(wakes).toBe(1);
    expect(linkPlacesVersion()).toBe(v0 + 1);

    // Multi-item real change: wakes once
    updateLinkPlaces([
      { id: wsUnheld, kind: "workspace", title: "Ignored" },
      { id: ws2, kind: "workspace", title: "Beta 2", host: "example-host" },
    ]);
    expect(wakes).toBe(2);
    expect(linkPlace(ws2)?.title).toBe("Beta 2");

    unsub();
    setLinkPlaces([]);
  });
});

describe("Wave 53A: keycapLegend.ts", () => {
  const NAMED: Record<string, string> = {
    "↩": "return",
    "↵": "return",
    "⏎": "return",
    "⌤": "return",
    return: "return",
    enter: "return",
    "⇥": "tab",
    tab: "tab",
    "⎋": "esc",
    esc: "esc",
    escape: "esc",
    "⌫": "delete",
    delete: "delete",
    backspace: "delete",
    "␣": "space",
    space: "space",
  };
  const refMod = (k: string) => (KEYCAP_MODIFIERS as readonly string[]).includes(k);
  function refKeys(combo: string): string[] {
    const keys: string[] = [];
    let rest = combo.trim();
    while (rest.length > 0) {
      const head = rest.charAt(0);
      if (!refMod(head)) break;
      keys.push(head);
      rest = rest.slice(1).trimStart();
    }
    if (rest.length > 0) keys.push(NAMED[rest] ?? NAMED[rest.toLowerCase()] ?? rest);
    return keys;
  }
  function refLegend(key: string): string {
    const keys = refKeys(key);
    const last = keys[keys.length - 1];
    if (!last || keys.length === 1) return last ?? key;
    const word = last.length > 1 && !refMod(last);
    return word ? `${keys.slice(0, -1).join("")} ${last}` : keys.join("");
  }
  function refStrokes(caps: readonly string[]): string[][] {
    const strokes: string[][] = [];
    let stroke: string[] = [];
    for (const cap of caps) {
      stroke.push(refMod(cap) ? cap : refLegend(cap));
      if (!refMod(cap)) {
        strokes.push(stroke);
        stroke = [];
      }
    }
    if (stroke.length > 0) strokes.push(stroke);
    return strokes;
  }

  test("differential parity for keycapKeys, keycapLegend, and keycapStrokes including FIFO cache eviction", () => {
    const samples = [
      "",
      "   ",
      "\u00a0\t\n",
      "⌘",
      "⌃⌥⇧⌘",
      "⌘\u00a0",
      "↩",
      "↵",
      "⏎",
      "⌤",
      "Return",
      "ENTER",
      "⇥",
      "Tab",
      "⎋",
      "Esc",
      "ESCAPE",
      "⌫",
      "Delete",
      "BACKSPACE",
      "␣",
      "Space",
      "⌘↩",
      "⌥ ⇧  return ",
      "⌃\u00a0⌘\u2003Enter",
      "⌘D",
      "⌥⌘2",
      "F12",
      "↑",
      "⌘↑",
      "⇧⌘K",
    ];
    for (const sample of samples) {
      expect(keycapKeys(sample)).toEqual(refKeys(sample));
      expect(keycapLegend(sample)).toEqual(refLegend(sample));
    }
    // Exercise FIFO cache eviction beyond 256 unique entries
    for (let i = 0; i < 320; i += 1) {
      const combo = `⌘K${i}`;
      expect(keycapLegend(combo)).toBe(refLegend(combo));
    }
    expect(keycapLegend("⌘↩")).toBe("⌘ return");

    const strokeCases = [[], ["⌘"], ["⌘", "J", "S"], ["⌃", "⌥", "⇧", "⌘", "↩"], ["⌘", "K", "⌥"], ["⎋"]];
    for (const caps of strokeCases) {
      expect(keycapStrokes(caps)).toEqual(refStrokes(caps));
    }
    expect(KEYCAP_THEN).toBe("then");
  });
});

describe("Wave 53A: labels.ts", () => {
  test("diffViewerLabelsFor and diffGitStrings match en.json and return defensive copies", () => {
    const labels = diffViewerLabelsFor("en");
    const expectedViewerKeys = Object.keys(englishDiffLabels).filter((k) => k.startsWith("diffViewer."));
    expect(Object.keys(labels).length).toBe(expectedViewerKeys.length);
    for (const fullKey of expectedViewerKeys) {
      const shortKey = fullKey.slice("diffViewer.".length) as DiffViewerLabelKey;
      expect(labels[shortKey]).toBe((englishDiffLabels as Record<string, string>)[fullKey]!);
    }

    const git = diffGitStrings("en");
    const expectedGitKeys = Object.keys(englishDiffLabels).filter((k) => !k.startsWith("diffViewer."));
    expect(Object.keys(git)).toEqual(["en"]);
    expect(Object.keys(git.en!).length).toBe(expectedGitKeys.length);
    for (const k of expectedGitKeys) {
      expect(git.en![k]).toBe((englishDiffLabels as Record<string, string>)[k]!);
    }
    // Mutating returned git strings must not pollute future calls
    const firstKey = expectedGitKeys[0]!;
    git.en![firstKey] = "MUTATED";
    expect(diffGitStrings("en").en![firstKey]).toBe((englishDiffLabels as Record<string, string>)[firstKey]!);
  });

  test("createDiffViewerLabelResolver respects overrides, whitespace fallback, and assertMissing", () => {
    const firstKey = Object.keys(englishDiffLabels)
      .find((k) => k.startsWith("diffViewer."))!
      .slice("diffViewer.".length) as DiffViewerLabelKey;
    const resolver = createDiffViewerLabelResolver(
      { [firstKey]: "Custom Override" },
      { language: "en", assertMissing: true },
    );
    expect(resolver(firstKey)).toBe("Custom Override");

    const wsResolver = createDiffViewerLabelResolver({ [firstKey]: "   " }, { language: "en" });
    expect(wsResolver(firstKey)).toBe((englishDiffLabels as Record<string, string>)[`diffViewer.${firstKey}`]!);

    const missingKey = "__definitely_missing_wave53a__" as DiffViewerLabelKey;
    expect(() => resolver(missingKey)).toThrow("Missing cmux diff viewer label");
    // Second call does not throw again once recorded in missingKeys
    expect(resolver(missingKey)).toBe(`diffViewer.${missingKey}`);
  });
});

describe("Wave 53A: automation.ts", () => {
  function makeHost(rows: AcpmuxRow[]): { host: AutomationHost; opened: string[] } {
    const opened: string[] = [];
    const snapshot: AcpmuxSnapshot = {
      connection: "connected",
      sessionId: "sess-53a",
      isWorking: false,
      canLoadOlder: true,
      historyFrom: 12,
      rows,
      queue: [{ id: "q1", prompt: "x".repeat(600), at: 1 }],
      sessions: [{ sessionId: "sess-53a", title: "Demo", harness: "claude", unread: true }],
      permissionGroups: {
        supported: true,
        groups: [
          { groupId: "g-done", revision: 1, state: "resolved", decisions: ["allow_once"], items: [] },
          {
            groupId: "g-pend",
            revision: 2,
            state: "pending",
            decisions: ["allow_once", "deny"],
            items: [{ id: "i1" } as never],
          },
          { groupId: "g-coll", revision: 3, state: "collecting", decisions: ["deny"], items: [] },
        ],
      },
      catalog: [],
    } as unknown as AcpmuxSnapshot;
    const host: AutomationHost = {
      snapshot: () => snapshot,
      call: async () => undefined,
      selectSession: () => {},
      openDiff: (rowId) => opened.push(rowId),
    };
    return { host, opened };
  }

  test("automationState matches full-scan semantics on >30 user/assistant rows with missing text and long text", () => {
    const rows: AcpmuxRow[] = [];
    for (let i = 0; i < 45; i += 1) {
      rows.push({
        id: `u-${i}`,
        version: 1,
        at: i * 10,
        kind: "user",
        text: i === 44 ? undefined : i === 43 ? "U".repeat(700) : `user-${i}`,
        pending: i === 44,
        delivery: i === 44 ? { state: "sending", slow: true } : undefined,
      } as AcpmuxRow);
      rows.push({
        id: `a-${i}`,
        version: 1,
        at: i * 10 + 1,
        kind: "assistant",
        text: i === 44 ? undefined : i === 43 ? "A".repeat(700) : `assistant-${i}`,
        streaming: i === 44,
      } as AcpmuxRow);
    }
    const { host } = makeHost(rows);
    const state = automationState(host);

    const expectedTranscript = rows
      .filter((r) => (r.kind === "user" || r.kind === "assistant") && typeof r.text === "string")
      .slice(-30)
      .map((r) => ({ kind: r.kind, text: (r.text ?? "").slice(0, 500) }));
    const expectedPrompts = rows
      .filter((r) => r.kind === "user")
      .slice(-30)
      .map((r) => ({
        text: (r.text ?? "").slice(0, 500),
        pending: r.pending === true,
        delivery: r.delivery?.state ?? null,
        slow: r.delivery?.slow === true,
      }));

    expect(state.transcript).toEqual(expectedTranscript);
    expect(state.prompts).toEqual(expectedPrompts);
    expect(state.lastAssistant).toEqual({ text: "", streaming: true });
    expect(state.queued).toEqual(["x".repeat(500)]);
    expect(state.permissionGroups.map((g) => g.groupId)).toEqual(["g-pend", "g-coll"]);
  });

  test("openChanges finds the newest activity row with diffs and handles empty/no-diff transcripts", () => {
    const empty = makeHost([]);
    expect(openChanges(empty.host)).toEqual({ error: "no turn with edited files" });
    expect(empty.opened).toEqual([]);

    const rows: AcpmuxRow[] = [
      {
        id: "act-1",
        version: 1,
        at: 1,
        kind: "activity",
        items: [
          {
            kind: "tool",
            text: "Edit",
            tool: {
              id: "t1",
              title: "Edit a.ts",
              kind: "edit",
              status: "completed",
              diffs: [{ path: "a.ts", oldText: "1\n", newText: "2\n" }],
            },
          },
        ],
      } as AcpmuxRow,
      {
        id: "act-2",
        version: 1,
        at: 2,
        kind: "activity",
        items: [
          {
            kind: "tool",
            text: "Edit",
            tool: {
              id: "t2",
              title: "Edit b.ts",
              kind: "edit",
              status: "completed",
              diffs: [{ path: "b.ts", oldText: "x\n", newText: "y\n" }],
            },
          },
        ],
      } as AcpmuxRow,
      { id: "a-end", version: 1, at: 3, kind: "assistant", text: "Done" } as AcpmuxRow,
    ];
    const { host, opened } = makeHost(rows);
    expect(openChanges(host)).toEqual({ opened: "act-2", files: ["b.ts"] });
    expect(opened).toEqual(["act-2"]);
  });
});

describe("Wave 53A: thinkingModel.ts", () => {
  function refLiveLead(label: string, leads: boolean, call: boolean): { lead: string; rest: string } | undefined {
    if (!leads) return undefined;
    const server = call ? /^(\p{L}+ [^\s:]+)(: \S[\s\S]*)$/u.exec(label) : null;
    if (server) return { lead: server[1]!, rest: server[2]! };
    const word = /^(\p{L}+)( \S[\s\S]*)$/u.exec(label);
    return word ? { lead: word[1]!, rest: word[2]! } : undefined;
  }

  test("liveLead matches reference regex across ASCII, MCP, Unicode, and edge inputs", () => {
    const labels = [
      "",
      "a",
      "a b",
      "Thinking",
      "Running bun test",
      "Using repo: repo grep",
      "Using repo: ",
      "Using repo: \nfoo",
      "Using repo: \u00a0foo",
      "Using : foo",
      "Running  double",
      "123 foo",
      ": foo",
      "Écrire foo",
      "Café repo: grep",
      "Using café: grep",
      "日本語 テスト",
      "Editing src/app.ts\nsecond line",
    ];
    for (const label of labels) {
      for (const leads of [false, true]) {
        for (const call of [false, true]) {
          expect(liveLead(label, leads, call)).toEqual(refLiveLead(label, leads, call));
        }
      }
    }
  });

  test("retryParts and retryQuietMs handle all status/error/outage combinations", () => {
    const t: Translate = ((key: string, vars?: Record<string, unknown>) =>
      vars ? `${key}:${JSON.stringify(vars)}` : key) as Translate;
    expect(
      retryParts(t, {
        line: "unavailable",
        cause: "unreachable",
        host: "api.anthropic.com",
        attempt: 1,
        maxRetries: 14,
        errorStatus: 502,
        error: "server_error",
      }),
    ).toEqual({
      label: "turn.live.retry.unavailable",
      detail: `turn.live.retry.outage.host:{"host":"api.anthropic.com"} · turn.live.retry.attempt:{"attempt":1,"max":14} · 502 server error`,
    });
    expect(retryParts(t, { errorStatus: 429, error: "rate_limit" })).toEqual({
      label: "capacity.live",
      detail: "429 rate limit",
    });
    expect(retryParts(t, { errorStatus: 0, error: "" })).toEqual({
      label: "turn.live.retry.unavailable",
      detail: "0",
    });
    expect(retryParts(t, { line: "busy" })).toEqual({ label: "capacity.live" });
    expect(retryQuietMs({ errorStatus: 529 })).toBe(0);
    expect(retryQuietMs({ error: "too_many_requests" })).toBe(0);
    expect(retryQuietMs({ cause: "dns", errorStatus: 429 })).toBe(10_000);
    expect(retryQuietMs({ showAfterMs: 3_500 })).toBe(3_500);
  });
});

describe("Wave 53A: keyHintModel.ts", () => {
  const refIsWord = (key: string) =>
    key.length > 1 && !(KEYCAP_MODIFIERS as readonly string[]).includes(key) && /\p{L}{2}/u.test(key);

  test("keyHintIsWord, keyHintStrokes, keyHintParts, and keyHintSource match reference across all modes", () => {
    const wordSamples = ["", "a", "⌘", "D", "F1", "F12", "12", "a1b", "return", "esc", "Tab", "Éc", "日本語", "↩"];
    for (const key of wordSamples) {
      expect(keyHintIsWord(key)).toBe(refIsWord(key));
    }

    const inputs: Array<string | readonly string[]> = [
      "",
      "   ",
      "⌘",
      "⌃⌘M",
      "⌘↩",
      "⌥ ⇧ Enter",
      "⌃\u00a0⌘\u2003↩",
      "Esc",
      [],
      ["⌘"],
      ["⌘", "J", "S"],
      ["⌘", "J", "⌥"],
      ["⌃", "⌥", "⇧", "⌘", "↩"],
      ["⌘", "K", "⌘", "B"],
    ];
    for (const input of inputs) {
      for (const symbols of [false, true]) {
        const strokes = keyHintStrokes(input, symbols);
        const expectedParts: Array<{ kind: "key"; text: string; word: boolean } | { kind: "then"; text: string }> = [];
        strokes.forEach((stroke, index) => {
          if (index > 0) expectedParts.push({ kind: "then", text: KEYCAP_THEN });
          for (const key of stroke) expectedParts.push({ kind: "key", text: key, word: refIsWord(key) });
        });
        expect(keyHintParts(input, symbols)).toEqual(expectedParts);
      }
      expect(keyHintSource(input)).toBe(typeof input === "string" ? input : input.join(""));
    }
  });
});
