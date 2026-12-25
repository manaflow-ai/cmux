import { describe, expect, test } from "bun:test";
import { FilesReader } from "../src/pages/cloud/files";
import type { TransferWatch } from "../src/pages/cloud/transfers";
import type { MachineDetail } from "../src/pages/cloud/detail";
import type { PageClient } from "../src/pages/shared/pageClient";
import { clipUtf8, fixtureRank, rankPalette, type PaletteRankEntry } from "../src/pages/home-channels/paletteRank";
import {
  ENDPOINT_PRESETS,
  endpointPreset,
  endpointUrlProblem,
  modelList,
  validModel,
} from "../src/pages/shared/byoEndpoint";
import { mergeMessages, questionText, threadSummaries, threadTree } from "../src/pages/home-channels/model";
import type { HomeMessage, HomeQuestion } from "../src/pages/home-channels/types";
import { filterApps, matches } from "../src/pages/apps/model";
import type { CatalogApp } from "../src/pages/apps/types";

function mulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

describe("perf-wave73: pages/cloud/files", () => {
  test("FilesController preview & save round-trip ASCII, large multi-chunk Unicode, BOM, and reject NUL/invalid UTF-8", async () => {
    const store = new Map<string, string>();
    let detail: MachineDetail | undefined = {
      machine: { id: "m-1", name: "dev", state: "running" },
      files: { path: "/home/cmux", loading: false },
    } as unknown as MachineDetail;
    const client = {
      call: async (op: string, params: Record<string, unknown>) => {
        if (op === "cmux.cloud.fs.write") {
          store.set(String(params.path), String(params.dataBase64));
          return { revision: "rev-2" };
        }
        if (op === "cmux.cloud.fs.stat") {
          const b64 = store.get(String(params.path)) ?? "";
          return { kind: "file", size: Math.floor((b64.length * 3) / 4), revision: "rev-2" };
        }
        if (op === "cmux.cloud.fs.read") {
          const b64 = store.get(String(params.path)) ?? "";
          return { size: Math.floor((b64.length * 3) / 4), dataBase64: b64 };
        }
        if (op === "cmux.cloud.fs.list") return { path: "/home/cmux", entries: [] };
        return {};
      },
    } as unknown as PageClient;
    const host = {
      epoch: () => 1,
      get: () => detail,
      set: (next: MachineDetail) => {
        detail = next;
      },
      fail: () => {},
      unsupported: () => {},
      canChange: () => true,
      key: () => "idem-1",
    };
    const ctrl = new FilesReader(client, host, {} as unknown as TransferWatch);

    const asciiText = "export const hello = 'world';\n".repeat(1200);
    expect(await ctrl.save("/home/cmux/ascii.ts", asciiText)).toBe(true);
    expect(detail?.files?.preview?.size).toBe(new TextEncoder().encode(asciiText).length);
    await ctrl.preview("/home/cmux/ascii.ts");
    expect(detail?.files?.preview?.text).toBe(asciiText);

    const unicodeText = "日本語 & Café 🚀 line\n".repeat(2500);
    expect(await ctrl.save("/home/cmux/unicode.txt", unicodeText)).toBe(true);
    expect(detail?.files?.preview?.size).toBe(new TextEncoder().encode(unicodeText).length);
    await ctrl.preview("/home/cmux/unicode.txt");
    expect(detail?.files?.preview?.text).toBe(unicodeText);

    // NUL byte binary file must be flagged binary
    store.set("/home/cmux/bin.dat", btoa("abc\0def"));
    await ctrl.preview("/home/cmux/bin.dat");
    expect(detail?.files?.preview?.binary).toBe(true);

    // UTF-8 BOM stripped identically to default TextDecoder("utf-8", { fatal: true })
    store.set("/home/cmux/bom.txt", btoa("\xef\xbb\xbfhello"));
    await ctrl.preview("/home/cmux/bom.txt");
    expect(detail?.files?.preview?.text).toBe("hello");

    // Invalid UTF-8 bytes must be flagged binary and must not poison subsequent BOM decodes
    store.set("/home/cmux/bad-utf8.bin", btoa("\xff\xfe\xfd"));
    await ctrl.preview("/home/cmux/bad-utf8.bin");
    expect(detail?.files?.preview?.binary).toBe(true);

    store.set("/home/cmux/bom-after-err.txt", btoa("\xef\xbb\xbfafter-error"));
    await ctrl.preview("/home/cmux/bom-after-err.txt");
    expect(detail?.files?.preview?.binary).toBeFalsy();
    expect(detail?.files?.preview?.text).toBe("after-error");
  });
});

describe("perf-wave73: pages/home-channels/paletteRank", () => {
  test("clipUtf8 matches TextEncoder across 150 randomized Unicode/surrogate strings and fixtureRank/rankPalette preserve ordering", async () => {
    const enc = new TextEncoder();
    function refClip(text: string, max: number): string {
      if (text.length * 3 <= max || enc.encode(text).length <= max) return text;
      let bytes = 0;
      let end = 0;
      for (const char of text) {
        bytes += enc.encode(char).length;
        if (bytes > max) break;
        end += char.length;
      }
      return text.slice(0, end);
    }
    const rand = mulberry32(0x73a1);
    const atoms = ["a", "é", "中", "🚀", "\ud800", "\udc00", " "];
    for (let trial = 0; trial < 150; trial += 1) {
      const len = 80 + Math.floor(rand() * 200);
      let text = "";
      for (let i = 0; i < len; i += 1) text += atoms[Math.floor(rand() * atoms.length)]!;
      const cap = 64 + Math.floor(rand() * 256);
      expect(clipUtf8(text, cap)).toBe(refClip(text, cap));
    }

    const entries: PaletteRankEntry[] = [
      { title: "Deploy Prod", keywords: ["release", "ship"], sectionIndex: 2 },
      { title: "Hidden Empty", isVisibleWhenQueryEmpty: false, sectionIndex: 1 },
      { title: "Alpha Chat", keywords: ["team"], sectionIndex: 0 },
    ];
    expect(
      fixtureRank({ entries, query: "" }).sections.map((s) => [s.sectionIndex, s.rows.map((r) => r.index)]),
    ).toEqual([
      [0, [2]],
      [2, [0]],
    ]);
    expect(fixtureRank({ entries, query: "SHIP" }).sections).toEqual([
      { sectionIndex: 2, rows: [{ index: 0, score: 0, highlights: [] }] },
    ]);

    const merged = await rankPalette(
      { entries: Array.from({ length: 5002 }, (_, i) => ({ title: `Row ${i}`, sectionIndex: i % 2 })), query: "Row" },
      async (batch) => ({
        strictMatches: 4,
        sections: [{ sectionIndex: 0, rows: [{ index: 0, score: 100 - batch.entries.length, highlights: [0] }] }],
      }),
    );
    expect(merged.sections[0]?.rows.length).toBe(2);
  });
});

describe("perf-wave73: pages/shared/byoEndpoint", () => {
  test("endpointPreset, modelList, validModel, and endpointUrlProblem preserve exact rules", () => {
    for (const preset of ENDPOINT_PRESETS) {
      expect(endpointPreset(preset.id)).toBe(preset);
    }
    expect(modelList("  gpt-4o, claude-3.7  gpt-4o\nllama-3  ")).toEqual(["gpt-4o", "claude-3.7", "llama-3"]);
    expect(modelList("   ")).toEqual([]);
    expect(validModel("gpt-4o")).toBe(true);
    expect(validModel("a".repeat(200))).toBe(true);
    expect(validModel("a".repeat(201))).toBe(false);
    expect(validModel("é".repeat(100))).toBe(true);
    expect(validModel("é".repeat(101))).toBe(false);
    expect(validModel("bad model")).toBe(false);

    expect(endpointUrlProblem("https://api.example.com/v1")).toBeNull();
    expect(endpointUrlProblem("http://localhost:11434/v1")).toBeNull();
    expect(endpointUrlProblem("http://127.0.0.1:8080/v1")).toBeNull();
    expect(endpointUrlProblem("http://192.168.1.10/v1")).toBeNull();
    expect(endpointUrlProblem("http://100.64.0.1/v1")).toBeNull();
    expect(endpointUrlProblem("http://172.16.0.1/v1")).toBeNull();
    expect(endpointUrlProblem("http://172.32.0.1/v1")).toBe("insecure");
    expect(endpointUrlProblem("http://example.com/v1")).toBe("insecure");
    expect(endpointUrlProblem("https://api.example.com/v1?x=1")).toBe("query");
    expect(endpointUrlProblem("https://api.example.com/v1?x=1", true)).toBeNull();
  });
});

describe("perf-wave73: pages/home-channels/model", () => {
  function refMergeMessages(
    window: readonly HomeMessage[],
    incoming: readonly HomeMessage[],
    limit: number,
  ): HomeMessage[] {
    if (incoming.length === 0) return window as HomeMessage[];
    const bySeq = new Map<number, HomeMessage>();
    for (const m of window) bySeq.set(m.seq, m);
    for (const m of incoming) bySeq.set(m.seq, m);
    const sorted = [...bySeq.values()].sort((a, b) => a.seq - b.seq);
    return sorted.length > limit ? sorted.slice(sorted.length - limit) : sorted;
  }

  test("mergeMessages two-pointer fast path matches Map+sort reference across 150 randomized sequences", () => {
    const rand = mulberry32(0x73c2);
    for (let trial = 0; trial < 150; trial += 1) {
      const wLen = Math.floor(rand() * 40);
      const iLen = Math.floor(rand() * 40);
      const mkSeqs = (n: number, sortedFlag: boolean, allowDup: boolean) => {
        const arr: number[] = [];
        if (allowDup) {
          for (let k = 0; k < n; k += 1) arr.push(Math.floor(rand() * 40));
        } else {
          const set = new Set<number>();
          while (set.size < n) set.add(Math.floor(rand() * 80));
          arr.push(...set);
        }
        if (sortedFlag) arr.sort((a, b) => a - b);
        return arr;
      };
      const w = mkSeqs(wLen, trial % 3 !== 0, trial % 5 === 0).map(
        (seq, idx) =>
          ({ id: `w-${seq}-${idx}`, seq, author: "a", createdAt: seq, parts: [] }) as unknown as HomeMessage,
      );
      const inc = mkSeqs(iLen, trial % 4 !== 0, trial % 7 === 0).map(
        (seq, idx) =>
          ({ id: `i-${seq}-${idx}`, seq, author: "b", createdAt: seq + 1, parts: [] }) as unknown as HomeMessage,
      );
      const limit = 10 + Math.floor(rand() * 50);
      expect(mergeMessages(w, inc, limit)).toEqual(refMergeMessages(w, inc, limit));
    }
    // Non-finite seq (e.g. length-1 NaN) must fall back to Map+sort without dropping messages.
    const nanWin = [{ id: "w-nan", seq: Number.NaN, author: "a", createdAt: 1, parts: [] }] as unknown as HomeMessage[];
    const okInc = [{ id: "i-1", seq: 1, author: "b", createdAt: 2, parts: [] }] as unknown as HomeMessage[];
    expect(mergeMessages(nanWin, okInc, 10)).toEqual(refMergeMessages(nanWin, okInc, 10));
  });

  test("threadSummaries, threadTree, and questionText preserve exact ordering and deduplication", () => {
    const msgs = Array.from({ length: 12 }, (_, i) => ({
      id: `m-${i}`,
      seq: i + 1,
      author: `user-${i % 8}`,
      createdAt: 100 + i,
      threadRoot: "root-1",
      replyTo: i === 0 ? { message: "root-1" } : { message: `m-${i - 1}` },
      parts: [],
    })) as unknown as HomeMessage[];
    const summaries = threadSummaries(msgs);
    expect(summaries.get("root-1")?.authors).toEqual([
      "user-0",
      "user-1",
      "user-2",
      "user-3",
      "user-4",
      "user-5",
      "user-6",
      "user-7",
    ]);
    const tree = threadTree(msgs, "root-1");
    expect(tree.length).toBe(12);
    expect(tree[0]?.depth).toBe(1);
    expect(tree[1]?.parent?.id).toBe("m-0");

    const q = {
      type: "question",
      state: { kind: "answered", selections: { i1: { optionIds: ["o5", "o1", "o3"], other: "extra" } } },
      items: [
        {
          id: "i1",
          prompt: "Choose",
          options: Array.from({ length: 8 }, (_, j) => ({ id: `o${j}`, label: `Opt ${j}` })),
        },
      ],
    } as unknown as HomeQuestion;
    expect(questionText(q)).toBe("Choose\n✓ Opt 5, Opt 1, Opt 3, extra");

    // Duplicate option IDs must preserve Array.prototype.find first-match semantics.
    const qDup = {
      type: "question",
      state: { kind: "answered", selections: { i1: { optionIds: ["dup", "o2", "o3"] } } },
      items: [
        {
          id: "i1",
          prompt: "Dup",
          options: [
            { id: "dup", label: "First" },
            { id: "o1", label: "One" },
            { id: "o2", label: "Two" },
            { id: "o3", label: "Three" },
            { id: "dup", label: "Second" },
          ],
        },
      ],
    } as unknown as HomeQuestion;
    expect(questionText(qDup)).toBe("Dup\n✓ First, Two, Three");
  });
});

describe("perf-wave73: pages/apps/model", () => {
  test("filterApps and matches WeakMap search blob preserve exact multi-word case-insensitive filtering", () => {
    const apps: CatalogApp[] = [
      {
        id: "linear-sync",
        name: "Linear Issues",
        description: "Track project issues and cycles",
        publisher: "Acme",
        categories: ["Productivity", "Issues"],
        keywords: ["triage", "sprint"],
        tier: "third-party",
      },
      {
        id: "git-helper",
        name: "Git Review",
        description: "Diff viewer for pull requests",
        publisher: "DevTools",
        categories: ["Developer"],
        keywords: ["pr", "review"],
        tier: "third-party",
      },
    ] as unknown as CatalogApp[];

    expect(filterApps(apps, "LINEAR sprint", "Issues").map((a) => a.id)).toEqual(["linear-sync"]);
    expect(filterApps(apps, "issues sprint", undefined).map((a) => a.id)).toEqual(["linear-sync"]);
    expect(matches(apps[1]!, "git REVIEW")).toBe(true);
    expect(matches(apps[1]!, "git sprint")).toBe(false);
  });
});
