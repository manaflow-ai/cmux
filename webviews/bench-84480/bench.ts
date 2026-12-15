// Same-harness before/after for PR 84480: base store (PR source diff reverted) vs head store, interleaved.
import { SessionListStore as HeadStore } from "../src/agent-session/acpmux/session-list/store";
import { SessionListStore as BaseStore } from "./store-base";

type Store = {
  open(s: string): void;
  apply(c: any): readonly string[];
  commit(s: string): void;
  snapshot(s: string): any;
};
const ROUNDS = Number(process.env.ROUNDS ?? 5);
let clock = 1_700_000_000_000;
const row = (i: number, ms: number, title = "t") => ({
  sessionId: `s${i}`,
  chatId: `s${i}`,
  origin: "local",
  updatedMs: ms,
  title,
});
const rows = (op: any[]) => ({ kind: "rows", sid: "", slot: "live", upserts: op, remove: [], complete: true });

function seed(make: () => Store, n: number, sids: number): Store {
  const st = make();
  const all = Array.from({ length: n }, (_, i) => row(i, clock - i * 1000));
  for (let s = 0; s < sids; s++) {
    st.open(`sid${s}`);
    st.apply({ ...rows(all), sid: `sid${s}` });
    st.commit(`sid${s}`);
  }
  return st;
}

type Work = (st: Store, n: number, k: number) => void;
const commitAll = (st: Store, t: readonly string[]) => {
  for (const s of t) st.commit(s);
};
const W: Record<string, [number, Work]> = {
  single_same_rank: [
    1,
    (st, n, k) => {
      const i = (k * 7919) % n;
      commitAll(st, st.apply({ ...rows([row(i, clock - i * 1000, `t${k}`)]), sid: "sid0" }));
    },
  ],
  single_bump_top: [
    1,
    (st, n, k) => {
      const i = (k * 7919) % n;
      commitAll(st, st.apply({ ...rows([row(i, ++clock + 1e9)]), sid: "sid0" }));
    },
  ],
  single_insert_remove: [
    1,
    (st, n, k) => {
      commitAll(st, st.apply({ ...rows([row(n + 1 + k, clock - 500 * ((k * 31) % n))]), sid: "sid0" }));
      commitAll(
        st,
        st.apply({
          kind: "rows",
          sid: "sid0",
          slot: "live",
          upserts: [],
          remove: [{ origin: "local", chatId: `s${n + 1 + k}` }],
          complete: true,
        }),
      );
    },
  ],
  small_batch_8: [
    1,
    (st, n, k) => {
      const b = [];
      for (let j = 0; j < 8; j++) b.push(row(((k * 8 + j) * 7919) % n, ++clock + 1e9));
      commitAll(st, st.apply({ ...rows(b), sid: "sid0" }));
    },
  ],
  multi_sid_fanout_4: [
    4,
    (st, n, k) => {
      const i = (k * 7919) % n;
      commitAll(st, st.apply({ ...rows([row(i, ++clock + 1e9)]), sid: "sid0" }));
    },
  ],
  adversarial_bulk_50pct: [
    1,
    (st, n, k) => {
      const b = [];
      for (let j = 0; j < n / 2; j++) b.push(row((j * 2 + k) % n, ++clock + 1e9));
      commitAll(st, st.apply({ ...rows(b), sid: "sid0" }));
    },
  ],
};

function p50(xs: number[]) {
  const s = [...xs].sort((a, b) => a - b);
  return s[Math.floor((s.length - 1) / 2)]!;
}
for (const n of [1000, 11000]) {
  for (const [name, [sids, work]] of Object.entries(W)) {
    const ops = n === 1000 ? 200 : 40;
    const res: Record<string, number[]> = { base: [], head: [] };
    for (let r = 0; r < ROUNDS; r++) {
      for (const [label, make] of (r % 2
        ? [
            ["head", () => new HeadStore()],
            ["base", () => new BaseStore()],
          ]
        : [
            ["base", () => new BaseStore()],
            ["head", () => new HeadStore()],
          ]) as [string, () => Store][]) {
        const st = seed(make, n, sids);
        for (let k = 0; k < 10; k++) work(st, n, k); // warmup
        const per: number[] = [];
        for (let k = 10; k < 10 + ops; k++) {
          const t = performance.now();
          work(st, n, k);
          per.push(performance.now() - t);
        }
        res[label]!.push(p50(per));
      }
    }
    const b = res.base!,
      h = res.head!;
    console.log(
      `BENCH n=${n} ${name}: base p50/round=[${b.map((x) => x.toFixed(3)).join(",")}]ms head=[${h.map((x) => x.toFixed(3)).join(",")}]ms median base=${p50(b).toFixed(3)} head=${p50(h).toFixed(3)} speedup=${(p50(b) / p50(h)).toFixed(2)}x`,
    );
  }
}
