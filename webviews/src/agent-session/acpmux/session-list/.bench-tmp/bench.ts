/// Same-harness before -> after benchmark for SessionListStore DBSP IVM.
/// Usage: bun bench_session_list_ivm.ts <beforeStorePath> <afterStorePath>
import type { SessionListRow } from "./store";

const [beforePath, afterPath] = process.argv.slice(2);
if (!beforePath || !afterPath) {
  console.error("Usage: bun bench_session_list_ivm.ts <beforeStorePath> <afterStorePath>");
  process.exit(1);
}

const BeforeMod = await import(beforePath);
const AfterMod = await import(afterPath);

type StoreCtor = new () => {
  open(sid: string): void;
  close(sid: string): void;
  apply(change: any): readonly string[];
  commit(sid: string): void;
  snapshot(sid: string): any;
};

function makeSeed(n: number): SessionListRow[] {
  const origins = ["local", "peer-a", "peer-b", "peer-c"];
  return Array.from({ length: n }, (_, i) => ({
    sessionId: `s-${String(i).padStart(6, "0")}`,
    origin: origins[i % origins.length]!,
    updatedMs: 1_700_000_000_000 + ((i * 7919) % n) * 10,
    status: i % 5 === 0 ? "running" : "idle",
    unread: i % 11 === 0,
    title: `Session ${i}`,
  }));
}

function median(values: number[]): number {
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.floor(sorted.length / 2)]!;
}

function p95(values: number[]): number {
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.floor(sorted.length * 0.95)]!;
}

function benchCase(
  Ctor: StoreCtor,
  n: number,
  kind:
    | "single_same_rank"
    | "single_bump_top"
    | "single_insert_remove"
    | "small_batch_8"
    | "multi_sid_fanout_4"
    | "adversarial_bulk_50pct",
  rounds: number,
) {
  const seed = makeSeed(n);
  const store = new Ctor();
  store.open("s.0");
  store.apply({ kind: "rows", sid: "s.0", slot: "live", upserts: seed, remove: [], complete: true });
  store.commit("s.0");
  if (kind === "multi_sid_fanout_4") {
    for (const sid of ["s.1", "s.2", "s.3"]) {
      store.open(sid);
      store.apply({ kind: "rows", sid, slot: "live", upserts: seed.slice(0, Math.min(n, 1_000)), remove: [], complete: true });
      store.commit(sid);
    }
  }

  let clock = 1_700_100_000_000;
  const times: number[] = [];
  const warmup = Math.min(3, rounds);
  for (let r = -warmup; r < rounds; r += 1) {
    const idx = Math.abs(r * 1009) % n;
    const base = seed[idx]!;
    const t0 = performance.now();
    if (kind === "single_same_rank") {
      const touched = store.apply({
        kind: "rows",
        sid: "s.0",
        slot: "live",
        upserts: [{ ...base, status: r % 2 === 0 ? "running" : "idle", unread: r % 3 === 0, title: `tick-${r}` }],
        remove: [],
        complete: true,
      });
      for (const sid of touched) store.commit(sid);
    } else if (kind === "single_bump_top") {
      const touched = store.apply({
        kind: "rows",
        sid: "s.0",
        slot: "live",
        upserts: [{ ...base, updatedMs: ++clock, title: `bump-${r}` }],
        remove: [],
        complete: true,
      });
      for (const sid of touched) store.commit(sid);
    } else if (kind === "single_insert_remove") {
      const key = `new-${r}`;
      let touched = store.apply({
        kind: "rows",
        sid: "s.0",
        slot: "live",
        upserts: [{ sessionId: key, origin: "local", updatedMs: ++clock, status: "running" }],
        remove: [],
        complete: true,
      });
      for (const sid of touched) store.commit(sid);
      touched = store.apply({
        kind: "rows",
        sid: "s.0",
        slot: "live",
        upserts: [],
        remove: [{ origin: "local", chatId: key }],
        complete: true,
      });
      for (const sid of touched) store.commit(sid);
    } else if (kind === "small_batch_8") {
      const upserts: SessionListRow[] = [];
      for (let k = 0; k < 8; k += 1) {
        const b = seed[(idx + k * 37) % n]!;
        upserts.push({ ...b, updatedMs: k < 4 ? ++clock : b.updatedMs, title: `batch-${r}-${k}` });
      }
      const touched = store.apply({ kind: "rows", sid: "s.0", slot: "live", upserts, remove: [], complete: true });
      for (const sid of touched) store.commit(sid);
    } else if (kind === "multi_sid_fanout_4") {
      const target = seed[Math.abs(r * 97) % Math.min(n, 1_000)]!;
      const touched = store.apply({
        kind: "rows",
        sid: "s.0",
        slot: "live",
        upserts: [{ ...target, updatedMs: ++clock, title: `fanout-${r}` }],
        remove: [],
        complete: true,
      });
      for (const sid of touched) store.commit(sid);
    } else if (kind === "adversarial_bulk_50pct") {
      const half = Math.floor(n / 2);
      const upserts = Array.from({ length: half }, (_, k) => ({
        ...seed[k]!,
        updatedMs: ++clock,
        title: `bulk-${r}-${k}`,
      }));
      const touched = store.apply({ kind: "rows", sid: "s.0", slot: "live", upserts, remove: [], complete: true });
      for (const sid of touched) store.commit(sid);
    }
    const dt = performance.now() - t0;
    if (r >= 0) times.push(dt);
  }
  store.close("s.0");
  if (kind === "multi_sid_fanout_4") {
    for (const sid of ["s.1", "s.2", "s.3"]) store.close(sid);
  }
  return { p50: median(times), p95: p95(times) };
}

for (const n of [1_000, 11_000]) {
  const cases: Array<
    [
      | "single_same_rank"
      | "single_bump_top"
      | "single_insert_remove"
      | "small_batch_8"
      | "multi_sid_fanout_4"
      | "adversarial_bulk_50pct",
      number,
    ]
  > = [
    ["single_same_rank", n === 11_000 ? 25 : 60],
    ["single_bump_top", n === 11_000 ? 25 : 60],
    ["single_insert_remove", n === 11_000 ? 20 : 50],
    ["small_batch_8", n === 11_000 ? 20 : 50],
    ["multi_sid_fanout_4", n === 11_000 ? 20 : 50],
    ["adversarial_bulk_50pct", n === 11_000 ? 5 : 15],
  ];
  console.log(`\n=== N=${n} ===`);
  for (const [kind, rounds] of cases) {
    const before = benchCase(BeforeMod.SessionListStore, n, kind, rounds);
    const after = benchCase(AfterMod.SessionListStore, n, kind, rounds);
    const speedup = before.p50 / Math.max(after.p50, 0.0001);
    console.log(
      `${kind.padEnd(24)} before p50=${before.p50.toFixed(3)}ms (p95=${before.p95.toFixed(3)}ms) -> after p50=${after.p50.toFixed(3)}ms (p95=${after.p95.toFixed(3)}ms)  speedup=${speedup.toFixed(2)}x`,
    );
  }
}
