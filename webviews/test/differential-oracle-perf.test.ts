// l10n-allow-file: differential equivalence and adversarial worst-case perf suite across core webviews modules.
import { describe, expect, test } from "bun:test";
import { KeptLayouts, type KeptRow, type RowHeight } from "../src/agent-session/acpmux/conversation/keptLayouts";
import { LayeredMap } from "../src/agent-session/acpmux/conversation/layeredMap";
import {
  PrefixFilter,
  PrefixFlatCache,
  keptPrefix,
  keptWith,
  noteKeptPrefix,
  prefixFlatMap,
} from "../src/agent-session/acpmux/conversation/prefixFlatMap";
import { OrderedRows } from "../src/agent-session/acpmux/direct/orderedRows";
import {
  SealedPages,
  pageIsSealed,
  sealedPageKey,
  type SealedPageAsk,
} from "../src/agent-session/acpmux/direct/sealedPages";
import {
  layoutConversation,
  mergeRowRanges,
  placeRows,
  visibleLayoutRange,
  type AcpmuxRow,
  type RowRange,
} from "../src/agent-session/acpmux/model";
import { SplitMix64, verifyDifferential } from "./helpers/differentialVerify";

describe("differentialVerify harness self-checks", () => {
  test("detects equivalence bugs and emits deterministic VERIFY_SEED repro diagnostics", () => {
    expect(() =>
      verifyDifferential({
        name: "self-check-bug",
        seed: 0xdeadbeefn,
        reference: (n: number) => n * 2,
        candidate: (n: number) => (n === 42 ? 999 : n * 2),
        cases: [1, 2, 42, 50],
      }),
    ).toThrow(/random#2.*VERIFY_SEED=0xdeadbeef/);
  });

  test("detects quadratic worst-case scaling cliffs", () => {
    const naiveSum = (n: number) => (n * (n + 1)) / 2;
    const quadraticCandidate = (n: number) => {
      let acc = 0;
      for (let i = 1; i <= n; i += 1) {
        for (let j = 0; j < n; j += 1) {
          if (j === 0) acc += i;
        }
      }
      return acc;
    };
    expect(() =>
      verifyDifferential({
        name: "self-check-quadratic",
        seed: 0x1234n,
        reference: naiveSum,
        candidate: quadraticCandidate,
        cases: [1, 5, 10],
        scalingProbe: {
          label: "quadratic-blowup",
          small: 500,
          large: 5_000,
          maxScalingRatio: 25,
        },
        benchTrials: 2,
      }),
    ).toThrow(/asymptotic scaling cliff/);
  });
});

describe("differential oracle + adversarial perf suites (6 core webviews modules)", () => {
  test("1. LayeredMap matches naive Map across 300 seeded op-sequences and 20k-key adversarial streams", () => {
    type Op = { kind: "with"; entries: [string, number | undefined][] } | { kind: "retain"; keepMod: number };
    type Case = { ops: Op[]; probeKeys: string[] };
    type Out = { size: number; probed: (number | undefined)[]; keys: string[] };

    const runNaive = (c: Case): Out => {
      const m = new Map<string, number>();
      for (const op of c.ops) {
        if (op.kind === "with") {
          for (const [k, v] of op.entries) {
            if (v === undefined) m.delete(k);
            else m.set(k, v);
          }
        } else {
          for (const k of m.keys()) {
            const num = Number(k.slice(1));
            if (num % op.keepMod !== 0) m.delete(k);
          }
        }
      }
      return {
        size: m.size,
        probed: c.probeKeys.map((k) => m.get(k)),
        keys: [...m.keys()].sort(),
      };
    };

    const runCandidate = (c: Case): Out => {
      let lm = LayeredMap.empty<number>();
      for (const op of c.ops) {
        if (op.kind === "with") {
          lm = lm.with(new Map(op.entries));
        } else {
          lm = lm.retain((k) => Number(k.slice(1)) % op.keepMod === 0);
        }
      }
      return {
        size: lm.size,
        probed: c.probeKeys.map((k) => lm.get(k)),
        keys: [...lm.keys()].sort(),
      };
    };

    const makeStreamCase = (baseKeys: number, streamUpdates: number): Case => {
      const init: [string, number][] = Array.from({ length: baseKeys }, (_, i) => [`k${i}`, i]);
      const ops: Op[] = [{ kind: "with", entries: init }];
      for (let u = 0; u < streamUpdates; u += 1) {
        ops.push({ kind: "with", entries: [[`k${baseKeys - 1}`, baseKeys + u]] });
      }
      return { ops, probeKeys: ["k0", `k${Math.floor(baseKeys / 2)}`, `k${baseKeys - 1}`, "k-missing"] };
    };

    const report = verifyDifferential<Case, Out>({
      name: "LayeredMap",
      seed: 0x101n,
      reference: runNaive,
      candidate: runCandidate,
      cases: (rng: SplitMix64) =>
        Array.from({ length: 300 }, () => {
          const keySpace = rng.int(4, 40);
          const opCount = rng.int(1, 20);
          const ops: Op[] = [];
          for (let i = 0; i < opCount; i += 1) {
            if (rng.bool(0.15)) {
              ops.push({ kind: "retain", keepMod: rng.int(2, 5) });
            } else {
              const batch = rng.int(1, 8);
              const entries: [string, number | undefined][] = [];
              for (let b = 0; b < batch; b += 1) {
                const k = `k${rng.int(0, keySpace - 1)}`;
                entries.push([k, rng.bool(0.25) ? undefined : rng.int(0, 1000)]);
              }
              ops.push({ kind: "with", entries });
            }
          }
          const probeKeys = Array.from({ length: 12 }, (_, idx) => `k${idx % (keySpace + 2)}`);
          return { ops, probeKeys };
        }),
      adversarialCases: [
        { label: "20k-base-2k-repeated-single-key-updates", input: makeStreamCase(20_000, 2_000), maxMs: 500 },
        {
          label: "5k-keys-alternating-delete-reinsert-tombstones",
          input: (() => {
            const ops: Op[] = [{ kind: "with", entries: Array.from({ length: 5_000 }, (_, i) => [`k${i}`, i]) }];
            for (let round = 0; round < 100; round += 1) {
              ops.push({
                kind: "with",
                entries: [
                  [`k${round}`, undefined],
                  [`k${round + 100}`, round + 10_000],
                ],
              });
              ops.push({ kind: "with", entries: [[`k${round}`, round + 20_000]] });
            }
            ops.push({ kind: "retain", keepMod: 2 });
            return { ops, probeKeys: ["k0", "k1", "k50", "k4999"] };
          })(),
          maxMs: 400,
        },
      ],
      scalingProbe: {
        label: "LayeredMap-stream-scaling",
        small: makeStreamCase(2_000, 400),
        large: makeStreamCase(20_000, 400),
        maxScalingRatio: 30,
        maxLargeMs: 400,
      },
    });
    expect(report.randomPassed).toBe(300);
    expect(report.adversarialPassed).toBe(2);
  });

  test("2. prefixFlatMap / PrefixFlatCache / PrefixFilter / keptWith match naive Array ops across 250 seeded + 20k adversarial sequences", () => {
    type Item = { id: number; tag: number };
    type Step =
      | { kind: "append"; item: Item }
      | { kind: "tailReplace"; item: Item }
      | { kind: "midReplace"; index: number; item: Item }
      | { kind: "prepend"; items: Item[] }
      | { kind: "truncate"; len: number };
    type Case = { initial: Item[]; steps: Step[]; useNotes: boolean };
    type Out = { flat: number[]; filtered: number[]; kept: number };

    const expand = (item: Item, index: number, list: readonly Item[]): readonly number[] => {
      const prev = index > 0 ? list[index - 1]!.tag : 0;
      if (item.tag % 4 === 0) return [];
      if (item.tag % 4 === 1) return [item.id * 10 + (prev & 3)];
      return [item.id * 10, item.id * 10 + 1 + (prev & 3)];
    };
    const keepItem = (item: Item) => (item.tag & 1) === 1;

    const applySteps = (c: Case, withNotes: boolean): Item[][] => {
      let cur = c.initial.slice();
      const snapshots: Item[][] = [cur];
      for (const s of c.steps) {
        let next: Item[];
        let noted = -1;
        if (s.kind === "append") {
          next = keptWith(cur, cur.length, [s.item]);
          noted = cur.length;
        } else if (s.kind === "tailReplace" && cur.length > 0) {
          next = keptWith(cur, cur.length - 1, [s.item]);
          noted = cur.length - 1;
        } else if (s.kind === "midReplace" && cur.length > 0) {
          const idx = s.index % cur.length;
          next = cur.slice();
          next[idx] = s.item;
          noted = idx;
        } else if (s.kind === "prepend") {
          next = [...s.items, ...cur];
          noted = 0;
        } else if (s.kind === "truncate") {
          const len = Math.min(cur.length, s.len);
          next = cur.slice(0, len);
          noted = len;
        } else {
          next = cur.slice();
        }
        if (withNotes && noted >= 0) noteKeptPrefix(next, cur, noted, true);
        snapshots.push(next);
        cur = next;
      }
      return snapshots;
    };

    const runNaive = (c: Case): Out => {
      const snaps = applySteps(c, false);
      let flat: number[] = [];
      let filtered: number[] = [];
      for (const snap of snaps) {
        flat = snap.flatMap((it, idx, arr) => [...expand(it, idx, arr)]);
        filtered = snap.filter(keepItem).map((it) => it.id);
      }
      const last = snaps.at(-1)!;
      const prev = snaps.length >= 2 ? snaps[snaps.length - 2]! : last;
      let k = 0;
      const lim = Math.min(prev.length, last.length);
      while (k < lim && prev[k] === last[k]) k += 1;
      return { flat, filtered, kept: k };
    };

    const runCandidate = (c: Case): Out => {
      const snaps = applySteps(c, c.useNotes);
      const flatCache = new PrefixFlatCache<Item, number>(expand);
      const filterCache = new PrefixFilter<Item>(keepItem);
      let flatOut = prefixFlatMap(snaps[0]!, expand);
      let cachedOut = flatCache.read(snaps[0]!);
      let filtered = filterCache.read(snaps[0]!);
      for (let i = 1; i < snaps.length; i += 1) {
        flatOut = prefixFlatMap(snaps[i]!, expand, flatOut);
        cachedOut = flatCache.read(snaps[i]!);
        filtered = filterCache.read(snaps[i]!);
      }
      expect(cachedOut.items).toEqual(flatOut.items);
      const last = snaps.at(-1)!;
      const prev = snaps.length >= 2 ? snaps[snaps.length - 2]! : last;
      return {
        flat: [...flatOut.items],
        filtered: filtered.items.map((it) => it.id),
        kept: keptPrefix(prev, last),
      };
    };

    const makeStreamingCase = (n: number, deltas: number): Case => ({
      initial: Array.from({ length: n }, (_, i) => ({ id: i, tag: i % 7 })),
      steps: Array.from({ length: deltas }, (_, d) => ({
        kind: "tailReplace" as const,
        item: { id: n + d, tag: (d % 5) + 1 },
      })),
      useNotes: true,
    });

    const report = verifyDifferential<Case, Out>({
      name: "prefixFlatMap",
      seed: 0x202n,
      reference: runNaive,
      candidate: runCandidate,
      cases: (rng: SplitMix64) =>
        Array.from({ length: 250 }, () => {
          let nextId = 1;
          const mk = (): Item => ({ id: nextId++, tag: rng.int(0, 15) });
          const initial = Array.from({ length: rng.int(0, 30) }, mk);
          const steps: Step[] = Array.from({ length: rng.int(1, 15) }, () => {
            const r = rng.int(0, 4);
            if (r === 0) return { kind: "append", item: mk() };
            if (r === 1) return { kind: "tailReplace", item: mk() };
            if (r === 2) return { kind: "midReplace", index: rng.int(0, 30), item: mk() };
            if (r === 3) return { kind: "prepend", items: Array.from({ length: rng.int(1, 4) }, mk) };
            return { kind: "truncate", len: rng.int(0, 15) };
          });
          return { initial, steps, useNotes: rng.bool(0.7) };
        }),
      adversarialCases: [
        { label: "20k-rows-200-streaming-tail-deltas", input: makeStreamingCase(20_000, 200), maxMs: 600 },
        {
          label: "alternating-prepend-and-concurrent-stream",
          input: {
            initial: Array.from({ length: 2_000 }, (_, i) => ({ id: i, tag: i % 5 })),
            steps: Array.from({ length: 40 }, (_, k) =>
              k % 4 === 0
                ? { kind: "prepend" as const, items: [{ id: 100_000 + k, tag: 3 }] }
                : { kind: "tailReplace" as const, item: { id: 200_000 + k, tag: (k % 3) + 1 } },
            ),
            useNotes: true,
          },
          maxMs: 400,
        },
      ],
      scalingProbe: {
        label: "prefixFlatMap-tail-stream-scaling",
        small: makeStreamingCase(2_000, 100),
        large: makeStreamingCase(20_000, 100),
        maxScalingRatio: 25,
        maxLargeMs: 400,
      },
    });
    expect(report.randomPassed).toBe(250);
    expect(report.adversarialPassed).toBe(2);
  });

  test("3. OrderedRows matches naive Map+sort oracle across 250 seeded out-of-order/delete/retain streams + 5k adversarial bursts", () => {
    type Op =
      | { kind: "put"; seq: number; id: string; version: number; text: string }
      | { kind: "delete"; id: string }
      | { kind: "retain"; keepMod: number };
    type Case = { ops: Op[] };
    type Out = { ids: string[]; versions: number[]; texts: (string | undefined)[] };

    const makeRow = (id: string, version: number, text: string, seq: number): AcpmuxRow => ({
      id,
      kind: "assistant",
      version,
      at: seq * 10,
      text,
    });

    const runNaive = (c: Case): Out => {
      const rows = new Map<string, AcpmuxRow>();
      const order = new Map<string, number>();
      let tieCounter = 0;
      const insertIdx = new Map<string, number>();
      for (const op of c.ops) {
        if (op.kind === "put") {
          const existed = rows.has(op.id);
          rows.set(op.id, makeRow(op.id, op.version, op.text, op.seq));
          if (!existed) {
            order.set(op.id, op.seq);
            insertIdx.set(op.id, tieCounter++);
          }
        } else if (op.kind === "delete") {
          rows.delete(op.id);
          order.delete(op.id);
          insertIdx.delete(op.id);
        } else {
          for (const id of rows.keys()) {
            const num = Number(id.slice(1));
            if (num % op.keepMod !== 0) {
              rows.delete(id);
              order.delete(id);
              insertIdx.delete(id);
            }
          }
        }
      }
      const sorted = [...rows.values()].sort((a, b) => {
        const oa = order.get(a.id) ?? Infinity;
        const ob = order.get(b.id) ?? Infinity;
        if (oa !== ob) return oa - ob;
        return (insertIdx.get(a.id) ?? 0) - (insertIdx.get(b.id) ?? 0);
      });
      return {
        ids: sorted.map((r) => r.id),
        versions: sorted.map((r) => r.version),
        texts: sorted.map((r) => r.text),
      };
    };

    const runCandidate = (c: Case): Out => {
      const orows = new OrderedRows();
      for (const op of c.ops) {
        if (op.kind === "put") {
          orows.current = op.seq;
          orows.set(op.id, makeRow(op.id, op.version, op.text, op.seq));
        } else if (op.kind === "delete") {
          orows.delete(op.id);
        } else {
          orows.retain((row) => Number(row.id.slice(1)) % op.keepMod === 0);
        }
      }
      const sorted = orows.sorted();
      return {
        ids: sorted.map((r) => r.id),
        versions: sorted.map((r) => r.version),
        texts: sorted.map((r) => r.text),
      };
    };

    const makeAdversarial = (n: number, streamDeltas: number): Case => {
      const ops: Op[] = [];
      // Insert in reverse/interleaved seq order, then stream tail updates + older-page prepends.
      for (let i = 0; i < n; i += 1) {
        const seq = 10_000 + ((i * 7919) % n) * 2;
        ops.push({ kind: "put", seq, id: `r${i}`, version: 1, text: `msg-${i}` });
      }
      for (let d = 0; d < streamDeltas; d += 1) {
        if (d % 20 === 0) {
          // Prepend an older-page record with smaller seq.
          ops.push({ kind: "put", seq: 5_000 - d, id: `r${n + d}`, version: 1, text: `older-${d}` });
        } else {
          ops.push({ kind: "put", seq: 50_000 + d, id: `r${n - 1}`, version: d + 2, text: `stream-${d}` });
        }
      }
      return { ops };
    };

    const report = verifyDifferential<Case, Out>({
      name: "OrderedRows",
      seed: 0x303n,
      reference: runNaive,
      candidate: runCandidate,
      cases: (rng: SplitMix64) =>
        Array.from({ length: 250 }, () => {
          const ops: Op[] = [];
          const idPool = rng.int(4, 30);
          const count = rng.int(1, 40);
          const usedSeqs = new Set<number>();
          let nextSeq = 100;
          for (let i = 0; i < count; i += 1) {
            const roll = rng.nextFloat();
            if (roll < 0.1) {
              ops.push({ kind: "retain", keepMod: rng.int(2, 4) });
            } else if (roll < 0.25) {
              ops.push({ kind: "delete", id: `r${rng.int(0, idPool - 1)}` });
            } else {
              let seq = rng.bool(0.3) ? rng.int(1, 500) : (nextSeq += rng.int(1, 5));
              while (usedSeqs.has(seq)) seq += 1;
              usedSeqs.add(seq);
              ops.push({
                kind: "put",
                seq,
                id: `r${rng.int(0, idPool - 1)}`,
                version: i + 1,
                text: `v${i}`,
              });
            }
          }
          return { ops };
        }),
      adversarialCases: [
        { label: "5k-interleaved-plus-concurrent-prepends-and-stream", input: makeAdversarial(5_000, 300), maxMs: 500 },
        {
          label: "repeated-same-key-updates-2k",
          input: {
            ops: [
              ...Array.from({ length: 1_000 }, (_, i) => ({
                kind: "put" as const,
                seq: i + 1,
                id: `r${i}`,
                version: 1,
                text: `base-${i}`,
              })),
              ...Array.from({ length: 2_000 }, (_, d) => ({
                kind: "put" as const,
                seq: 10_000 + d,
                id: "r999",
                version: d + 2,
                text: `delta-${d}`,
              })),
            ],
          },
          maxMs: 400,
        },
      ],
    });
    expect(report.randomPassed).toBe(250);
    expect(report.adversarialPassed).toBe(2);
  });

  test("4. SealedPages matches naive byte-bounded LRU oracle across 250 seeded + oversized/thrash adversarial cases", () => {
    type PageResult = { lastSeq: number; events: { seq: number; body: string }[]; hasMore: boolean };
    type Op =
      | { kind: "note"; ask: SealedPageAsk; result: PageResult }
      | { kind: "get"; ask: SealedPageAsk }
      | { kind: "clear" };
    type Case = { maxBytes: number; maxPageBytes: number; ops: Op[] };
    type Out = { gets: (number[] | null)[]; size: number; bytesBounded: boolean };

    const runNaive = (c: Case): Out => {
      const lru = new Map<string, { result: PageResult; bytes: number; ask: SealedPageAsk }>();
      const journals = new Map<string, number>();
      let total = 0;
      const gets: (number[] | null)[] = [];
      for (const op of c.ops) {
        if (op.kind === "clear") {
          lru.clear();
          journals.clear();
          total = 0;
        } else if (op.kind === "note") {
          const seenLastSeq = journals.get(op.ask.sessionId);
          if (seenLastSeq !== undefined && op.result.lastSeq < seenLastSeq) {
            for (const [k, v] of lru) {
              if (v.ask.sessionId === op.ask.sessionId) {
                total -= v.bytes;
                lru.delete(k);
              }
            }
            journals.delete(op.ask.sessionId);
          }
          journals.set(op.ask.sessionId, Math.max(journals.get(op.ask.sessionId) ?? -Infinity, op.result.lastSeq));
          if (!pageIsSealed(op.ask, op.result)) continue;
          const key = sealedPageKey(op.ask);
          if (lru.has(key)) continue;
          const bytes = JSON.stringify(op.result).length;
          if (bytes > c.maxPageBytes) continue;
          lru.set(key, { result: structuredClone(op.result), bytes, ask: op.ask });
          total += bytes;
          while (total > c.maxBytes && lru.size > 0) {
            const oldestKey = lru.keys().next().value!;
            total -= lru.get(oldestKey)!.bytes;
            lru.delete(oldestKey);
          }
        } else {
          const key = sealedPageKey(op.ask);
          const hit = lru.get(key);
          if (hit) {
            lru.delete(key);
            lru.set(key, hit);
            gets.push(hit.result.events.map((e) => e.seq));
          } else {
            gets.push(null);
          }
        }
      }
      return { gets, size: lru.size, bytesBounded: total <= c.maxBytes };
    };

    const runCandidate = (c: Case): Out => {
      const sp = new SealedPages(c.maxBytes, c.maxPageBytes);
      const gets: (number[] | null)[] = [];
      for (const op of c.ops) {
        if (op.kind === "clear") {
          sp.clear();
        } else if (op.kind === "note") {
          sp.note(op.ask, op.result);
        } else {
          const res = sp.get(op.ask) as PageResult | undefined;
          gets.push(res ? res.events.map((e) => e.seq) : null);
        }
      }
      expect(sp.bytes).toBeLessThanOrEqual(c.maxBytes);
      return { gets, size: sp.size, bytesBounded: sp.bytes <= c.maxBytes };
    };

    // Use distinct `turns` parameter so exact-key LRU behavior is compared directly without slice ambiguity.
    const makeAsk = (sessionId: string, beforeSeq: number, turns: number): SealedPageAsk => ({
      sessionId,
      beforeSeq,
      turns,
    });
    const makeRes = (beforeSeq: number, lastSeq: number, bodyLen: number): PageResult => ({
      lastSeq,
      hasMore: beforeSeq > 10,
      events: [
        { seq: Math.max(1, beforeSeq - 2), body: "x".repeat(bodyLen) },
        { seq: Math.max(2, beforeSeq - 1), body: "y".repeat(bodyLen) },
      ],
    });

    const report = verifyDifferential<Case, Out>({
      name: "SealedPages",
      seed: 0x404n,
      reference: runNaive,
      candidate: runCandidate,
      cases: (rng: SplitMix64) =>
        Array.from({ length: 250 }, () => {
          const maxBytes = rng.int(600, 4_000);
          const maxPageBytes = rng.int(300, maxBytes);
          const ops: Op[] = [];
          const count = rng.int(5, 35);
          for (let i = 0; i < count; i += 1) {
            const roll = rng.nextFloat();
            const sid = `s${rng.int(0, 2)}`;
            const beforeSeq = rng.int(10, 40);
            const ask = makeAsk(sid, beforeSeq, 10);
            if (roll < 0.05) {
              ops.push({ kind: "clear" });
            } else if (roll < 0.6) {
              const lastSeq = rng.bool(0.85) ? beforeSeq + 10 : beforeSeq - 5;
              ops.push({ kind: "note", ask, result: makeRes(beforeSeq, lastSeq, rng.int(10, 400)) });
            } else {
              ops.push({ kind: "get", ask });
            }
          }
          return { maxBytes, maxPageBytes, ops };
        }),
      adversarialCases: [
        {
          label: "duplicate-key-and-oversized-page-thrash-2k",
          input: {
            maxBytes: 4_096,
            maxPageBytes: 1_024,
            ops: Array.from({ length: 2_000 }, (_, i) => {
              const beforeSeq = 20 + (i % 15);
              const ask = makeAsk("s-thrash", beforeSeq, 10);
              if (i % 3 === 0) return { kind: "get" as const, ask };
              // Every 7th page is oversized (> maxPageBytes) and must be ignored without evicting valid entries.
              const bodyLen = i % 7 === 0 ? 1_200 : 120;
              return { kind: "note" as const, ask, result: makeRes(beforeSeq, 500, bodyLen) };
            }),
          },
          maxMs: 400,
        },
      ],
    });
    expect(report.randomPassed).toBe(250);
    expect(report.adversarialPassed).toBe(1);
  });

  test("5. KeptLayouts matches naive session-LRU oracle across 200 seeded multi-session switch/seed/evict sequences", () => {
    type Op =
      | { kind: "record"; sessionId: string; look: string; rows: KeptRow[]; heights: number[]; scale: number }
      | { kind: "show"; sessionId: string; look: string; scale: number }
      | { kind: "seed"; sessionId: string; rows: KeptRow[]; scale: number }
      | { kind: "forget"; sessionId: string }
      | { kind: "offerAhead"; sessionId: string; rows: KeptRow[] }
      | { kind: "takeAhead"; shown: string };
    type Case = { limit: number; ops: Op[] };
    type Out = {
      shownDrawn: (string | undefined)[];
      seededHeights: (number | undefined)[][];
      takenAhead: (string | undefined)[];
    };

    const runNaive = (c: Case): Out => {
      const kept = new Map<
        string,
        { drawn: string; rows: KeptRow[]; heights: Map<KeptRow, RowHeight>; look: string }
      >();
      const seeding = new Map<
        string,
        Map<string, { version: number; textLength: number; height: number; width: number; scale: number }>
      >();
      const ahead = new Map<string, KeptRow[]>();
      const shownDrawn: (string | undefined)[] = [];
      const seededHeights: (number | undefined)[][] = [];
      const takenAhead: (string | undefined)[] = [];

      for (const op of c.ops) {
        if (op.kind === "record") {
          const hm = new Map<KeptRow, RowHeight>();
          op.rows.forEach((r, idx) => hm.set(r, { width: 760, height: op.heights[idx]!, scale: op.scale }));
          kept.delete(op.sessionId);
          kept.set(op.sessionId, {
            drawn: `drawn:${op.sessionId}:${op.look}`,
            rows: op.rows,
            heights: hm,
            look: op.look,
          });
          while (kept.size > c.limit) {
            const oldest = kept.keys().next().value!;
            kept.delete(oldest);
            seeding.delete(oldest);
          }
        } else if (op.kind === "show") {
          seeding.delete(op.sessionId);
          const entry = kept.get(op.sessionId);
          if (!entry || entry.look !== op.look) {
            shownDrawn.push(undefined);
            continue;
          }
          const sm = new Map<
            string,
            { version: number; textLength: number; height: number; width: number; scale: number }
          >();
          for (const row of entry.rows) {
            const h = entry.heights.get(row);
            if (h && (h.scale ?? 1) === op.scale) {
              sm.set(row.id, {
                version: row.version,
                textLength: row.text?.length ?? 0,
                height: h.height,
                width: h.width,
                scale: h.scale ?? 1,
              });
            }
          }
          seeding.set(op.sessionId, sm);
          shownDrawn.push(entry.drawn);
        } else if (op.kind === "seed") {
          const sm = seeding.get(op.sessionId);
          seededHeights.push(
            op.rows.map((r) => {
              const hit = sm?.get(r.id);
              if (!hit) return undefined;
              if (hit.version !== r.version || hit.textLength !== (r.text?.length ?? 0) || hit.scale !== op.scale) {
                return undefined;
              }
              return hit.height;
            }),
          );
        } else if (op.kind === "forget") {
          kept.delete(op.sessionId);
          seeding.delete(op.sessionId);
        } else if (op.kind === "offerAhead") {
          if (kept.has(op.sessionId) || op.rows.length === 0) continue;
          ahead.delete(op.sessionId);
          ahead.set(op.sessionId, op.rows);
          while (ahead.size > c.limit) ahead.delete(ahead.keys().next().value!);
        } else if (op.kind === "takeAhead") {
          let picked: string | undefined;
          for (const [sid] of ahead) {
            ahead.delete(sid);
            if (sid !== op.shown && !kept.has(sid)) {
              picked = sid;
              break;
            }
          }
          takenAhead.push(picked);
        }
      }
      return { shownDrawn, seededHeights, takenAhead };
    };

    const runCandidate = (c: Case): Out => {
      // Fixed clock keeps seeding active across the sequence (matching naive oracle without wall-clock flakiness).
      const kl = new KeptLayouts<string, KeptRow>(c.limit, () => 0);
      const shownDrawn: (string | undefined)[] = [];
      const seededHeights: (number | undefined)[][] = [];
      const takenAhead: (string | undefined)[] = [];
      for (const op of c.ops) {
        if (op.kind === "record") {
          const hm = new WeakMap<KeptRow, RowHeight>();
          op.rows.forEach((r, idx) => hm.set(r, { width: 760, height: op.heights[idx]!, scale: op.scale }));
          kl.record(op.sessionId, {
            drawn: `drawn:${op.sessionId}:${op.look}`,
            rows: op.rows,
            heights: hm,
            look: op.look,
            view: "inline",
            registry: "reg",
          });
        } else if (op.kind === "show") {
          shownDrawn.push(kl.show(op.sessionId, op.look, "inline", "reg", op.scale));
        } else if (op.kind === "seed") {
          const into = new WeakMap<KeptRow, RowHeight>();
          kl.seed(op.sessionId, op.rows, into, op.scale);
          seededHeights.push(op.rows.map((r) => into.get(r)?.height));
        } else if (op.kind === "forget") {
          kl.forget(op.sessionId);
        } else if (op.kind === "offerAhead") {
          kl.offerAhead(op.sessionId, op.rows);
        } else if (op.kind === "takeAhead") {
          takenAhead.push(kl.takeAhead(op.shown)?.sessionId);
        }
      }
      return { shownDrawn, seededHeights, takenAhead };
    };

    const mkRows = (count: number, versionOffset: number): KeptRow[] =>
      Array.from({ length: count }, (_, i) => ({
        id: `row-${i}`,
        kind: "assistant",
        version: 1 + versionOffset,
        text: `text-${i}-${versionOffset}`,
      }));

    const report = verifyDifferential<Case, Out>({
      name: "KeptLayouts",
      seed: 0x505n,
      reference: runNaive,
      candidate: runCandidate,
      cases: (rng: SplitMix64) =>
        Array.from({ length: 200 }, () => {
          const limit = rng.int(2, 6);
          const ops: Op[] = [];
          const opCount = rng.int(4, 24);
          for (let i = 0; i < opCount; i += 1) {
            const sid = `s${rng.int(0, limit + 2)}`;
            const look = rng.bool(0.8) ? "default" : "compact";
            const scale = rng.bool(0.85) ? 1 : 1.25;
            const roll = rng.int(0, 5);
            if (roll === 0) {
              const rows = mkRows(rng.int(1, 8), rng.int(0, 1));
              ops.push({
                kind: "record",
                sessionId: sid,
                look,
                rows,
                heights: rows.map((_, idx) => 60 + idx * 10),
                scale,
              });
            } else if (roll === 1) {
              ops.push({ kind: "show", sessionId: sid, look, scale });
            } else if (roll === 2) {
              ops.push({ kind: "seed", sessionId: sid, rows: mkRows(rng.int(1, 8), rng.int(0, 1)), scale });
            } else if (roll === 3) {
              ops.push({ kind: "forget", sessionId: sid });
            } else if (roll === 4) {
              ops.push({ kind: "offerAhead", sessionId: sid, rows: mkRows(rng.int(0, 4), 0) });
            } else {
              ops.push({ kind: "takeAhead", shown: sid });
            }
          }
          return { limit, ops };
        }),
      adversarialCases: [
        {
          label: "lru-cap-thrash-with-2k-rows-per-session",
          input: {
            limit: 4,
            ops: Array.from({ length: 16 }, (_, i) => {
              const sid = `heavy-${i % 8}`;
              const rows = mkRows(500, 0);
              return i % 2 === 0
                ? {
                    kind: "record" as const,
                    sessionId: sid,
                    look: "default",
                    rows,
                    heights: rows.map(() => 80),
                    scale: 1,
                  }
                : { kind: "show" as const, sessionId: sid, look: "default", scale: 1 };
            }),
          },
          maxMs: 400,
        },
      ],
    });
    expect(report.randomPassed).toBe(200);
    expect(report.adversarialPassed).toBe(1);
  });

  test("6. mergeRowRanges, visibleLayoutRange, and placeRows match pure naive oracles across 250 seeded + 20k-row adversarial cases", () => {
    type Case = {
      ranges: RowRange[];
      heights: number[];
      overrides: [number, number][];
      scrollTop: number;
      viewportHeight: number;
      overscan: number;
    };
    type Out = {
      merged: RowRange[];
      visible: { first: number; last: number };
      placedTotal: number;
      placedLastTop: number;
    };

    const naiveMergeRanges = (ranges: RowRange[]): RowRange[] => {
      const valid = ranges.filter((r) => r.last > r.first).map((r) => ({ first: r.first, last: r.last }));
      valid.sort((a, b) => a.first - b.first || a.last - b.last);
      const out: RowRange[] = [];
      for (const r of valid) {
        const last = out.at(-1);
        if (last && r.first <= last.last) last.last = Math.max(last.last, r.last);
        else out.push({ ...r });
      }
      return out;
    };

    const naiveUpperBound = (tops: Float64Array, target: number): number => {
      let i = 0;
      while (i < tops.length && tops[i]! <= target) i += 1;
      return i;
    };

    const runNaive = (c: Case): Out => {
      const merged = naiveMergeRanges(c.ranges);
      const overrideMap = new Map(c.overrides);
      const n = c.heights.length;
      const tops = new Float64Array(n);
      const heights = new Float64Array(n);
      let top = 0;
      for (let i = 0; i < n; i += 1) {
        const h = overrideMap.get(i) ?? c.heights[i]!;
        tops[i] = top;
        heights[i] = h;
        top += h;
      }
      const first = n === 0 ? 0 : Math.max(0, naiveUpperBound(tops, Math.max(0, c.scrollTop)) - 1 - c.overscan);
      const last = n === 0 ? 0 : Math.min(n, naiveUpperBound(tops, c.scrollTop + c.viewportHeight) + c.overscan);
      return {
        merged,
        visible: { first, last },
        placedTotal: top,
        placedLastTop: n > 0 ? tops[n - 1]! : 0,
      };
    };

    const runCandidate = (c: Case): Out => {
      const merged = mergeRowRanges(c.ranges);
      const overrideMap = new Map(c.overrides);
      const n = c.heights.length;
      const baseTops = new Float64Array(n);
      const baseHeights = new Float64Array(n);
      let t = 0;
      for (let i = 0; i < n; i += 1) {
        baseTops[i] = t;
        baseHeights[i] = c.heights[i]!;
        t += c.heights[i]!;
      }
      const estimate = {
        tops: baseTops,
        heights: baseHeights,
        gaps: new Float64Array(n),
        totalHeight: t,
        scale: 1,
      };
      const placed = placeRows(estimate, (idx) => overrideMap.get(idx));
      const visible = visibleLayoutRange(placed, c.scrollTop, c.viewportHeight, c.overscan);
      return {
        merged,
        visible,
        placedTotal: placed.totalHeight,
        placedLastTop: n > 0 ? placed.tops[n - 1]! : 0,
      };
    };

    // Quick sanity check that layoutConversation produces valid monotone tops too.
    const sampleRows: AcpmuxRow[] = [
      { id: "u1", kind: "user", version: 1, at: 1, text: "Hi" },
      { id: "a1", kind: "assistant", version: 1, at: 2, text: "Hello!" },
    ];
    const sampleLayout = layoutConversation(sampleRows, 760);
    expect(sampleLayout.tops[1]!).toBeGreaterThanOrEqual(sampleLayout.tops[0]!);

    const makeLargeCase = (n: number): Case => ({
      ranges: Array.from({ length: Math.min(n, 2_000) }, (_, i) => ({
        first: (i * 13) % n,
        last: ((i * 13) % n) + (i % 25),
      })),
      heights: Array.from({ length: n }, (_, i) => (i % 7 === 0 ? 0 : 40 + (i % 5) * 18)),
      overrides: [
        [0, 123.5],
        [Math.floor(n / 2), 0],
        [n - 1, 211.25],
      ],
      scrollTop: n * 25,
      viewportHeight: 820,
      overscan: 4,
    });

    const report = verifyDifferential<Case, Out>({
      name: "layoutRangeAndPlaceRows",
      seed: 0x606n,
      reference: runNaive,
      candidate: runCandidate,
      cases: (rng: SplitMix64) =>
        Array.from({ length: 250 }, () => {
          const n = rng.int(0, 60);
          const heights = Array.from({ length: n }, () => (rng.bool(0.2) ? 0 : rng.int(16, 180)));
          const overrides: [number, number][] = [];
          for (let k = 0; k < Math.min(n, 8); k += 1) {
            if (rng.bool(0.5)) overrides.push([rng.int(0, n - 1), rng.bool(0.2) ? 0 : rng.int(10, 240)]);
          }
          const ranges: RowRange[] = Array.from({ length: rng.int(0, 20) }, () => {
            const first = rng.int(0, Math.max(1, n));
            return { first, last: first + rng.int(-3, 12) };
          });
          return {
            ranges,
            heights,
            overrides,
            scrollTop: rng.int(-50, Math.max(100, n * 100)),
            viewportHeight: rng.int(0, 1200),
            overscan: rng.int(0, 8),
          };
        }),
      adversarialCases: [
        { label: "20k-rows-with-zero-height-runs-and-2k-overlapping-ranges", input: makeLargeCase(20_000), maxMs: 400 },
      ],
      scalingProbe: {
        label: "placeRows-and-visibleRange-scaling",
        small: makeLargeCase(2_000),
        large: makeLargeCase(20_000),
        maxScalingRatio: 25,
        maxLargeMs: 400,
      },
    });
    expect(report.randomPassed).toBe(250);
    expect(report.adversarialPassed).toBe(1);
  });
});
