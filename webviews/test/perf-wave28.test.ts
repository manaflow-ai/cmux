import { expect, test } from "bun:test";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { availableParallelism, tmpdir } from "node:os";
import path from "node:path";
import { matchShikiDocument, packShikiModule } from "../scripts/packed-shiki-data.mjs";
import { bundledIconPack } from "../src/agent-session/acpmux/icons/iconPack";
import { tracksAppearance } from "../src/pages/settings/appearanceUndo";
import type { ListRow, SettingsClient } from "../src/pages/settings/ops";
import { optimistic, optimisticAll, type ScopeData, type Write } from "../src/pages/settings/queries";
import { schema } from "../src/pages/settings/schema";
import { SettingsStore } from "../src/pages/settings/store";
import { TransportError, type ChangeEvent, type SettingsTransport } from "../src/pages/settings/transport";
import { resolveTestWorkerCount, runBoundedWorkers } from "./support/boundedWorkers";
import { computeIconDigestPairs } from "./support/iconDefaultMarkupWorker";

function makeScope(): ScopeData {
  const rows = new Map<string, ListRow>();
  for (const row of schema.rows.slice(0, 40)) {
    rows.set(row.key, {
      key: row.key,
      value: row.default,
      default: row.default,
      stored: null,
      customized: false,
      managed: row.key === schema.rows[5]!.key ? { source: "mdm", reason: "Managed by policy" } : null,
    });
  }
  return {
    revision: 1,
    rows,
    managed: new Map(),
    diagnostics: new Map(),
    notes: new Map(),
    problems: [],
    domains: { themes: [], font_families: [], ui_font_families: [], sounds: [], recent_fonts: [] },
  };
}

const drain = async () => {
  for (let index = 0; index < 5; index += 1) await new Promise((resolve) => setTimeout(resolve, 0));
};

test("optimisticAll matches chained optimistic() calls across set, reset, managed, and resetAll", () => {
  const base = makeScope();
  expect(optimisticAll(base, [])).toBe(base);

  const keys = [...base.rows.keys()];
  const writes: Write[] = [
    { kind: "set", key: keys[0]!, value: "override-1" },
    { kind: "set", key: keys[1]!, value: 999 },
    { kind: "set", key: keys[5]!, value: "managed-ignored" },
    { kind: "set", key: "nonexistent.key", value: true },
    { kind: "reset", key: keys[0]! },
    { kind: "set", key: keys[2]!, value: "override-2" },
    { kind: "resetAll" },
    { kind: "set", key: keys[3]!, value: "after-reset-all" },
  ];

  const expected = writes.reduce((data, write) => optimistic(data, write), base);
  const actual = optimisticAll(base, writes);
  expect([...actual.rows.entries()]).toEqual([...expected.rows.entries()]);
  // Base rows map must remain untouched.
  expect(base.rows.get(keys[3]!)?.value).not.toBe("after-reset-all");
});

test("SettingsStore incremental overlay matches full replay across append, unstage, and rebase", async () => {
  const values = new Map<string, unknown>();
  const pending: Array<{ key: string; value: unknown; resolve: () => void; reject: (code: string) => void }> = [];
  let revision = 1;
  let changed: ((event: ChangeEvent) => void) | null = null;
  const subset = schema.rows.filter((row) => !tracksAppearance(row.key)).slice(0, 20);

  const transport: SettingsTransport = {
    async get() {
      const rows: ListRow[] = subset.map((row) => ({
        key: row.key,
        value: values.has(row.key) ? values.get(row.key) : row.default,
        default: row.default,
        customized: values.has(row.key),
        managed: null,
      }));
      return { rows, snapshot: { revision, schema_hash: "", effective: {}, managed: {}, diagnostics: [] } };
    },
    set(key, value) {
      return new Promise<number>((resolve, reject) => {
        pending.push({
          key,
          value,
          resolve: () => {
            values.set(key, value);
            revision += 1;
            resolve(revision);
            changed?.({ keys: [key], revision });
          },
          reject: (code) => reject(new TransportError({ code, message: "refused" })),
        });
      });
    },
    async reset(key) {
      if (key === "all") values.clear();
      else values.delete(key);
      revision += 1;
      return revision;
    },
    async subscribe(listener) {
      changed = listener.changed;
      return () => {
        changed = null;
      };
    },
  };

  const silentHost: SettingsClient = {
    call: () => Promise.reject({ code: "cmux.protocol.unknown_op", message: "none" }),
    subscribe: () => Promise.reject(new Error("none")),
  };

  const store = new SettingsStore(silentHost, { transport });
  try {
    await store.start();
    const k0 = subset[0]!.key;
    const k1 = subset[1]!.key;
    const k2 = subset[2]!.key;
    const k3 = subset[3]!.key;

    // 1. Sequential single appends (including same-key overwrite) preserve prior snapshot immutability
    const p0 = store.set(k0, "v0");
    const snap0 = store.getSnapshot();
    expect(snap0.rows.get(k0)?.value).toBe("v0");

    const p0Next = store.set(k0, "v0-next");
    const snap0Next = store.getSnapshot();
    expect(snap0Next).not.toBe(snap0);
    expect(snap0.rows.get(k0)?.value).toBe("v0");
    expect(snap0Next.rows.get(k0)?.value).toBe("v0-next");

    const p1 = store.set(k1, "v1");
    expect(store.getSnapshot().rows.get(k0)?.value).toBe("v0-next");
    expect(store.getSnapshot().rows.get(k1)?.value).toBe("v1");

    // 2. Multi-stage burst without intermediate getSnapshot() (hits optimisticAll rebuild path)
    const p2 = store.set(k2, "v2");
    const p3 = store.set(k3, "v3");
    const snapBurst = store.getSnapshot();
    expect(snapBurst.rows.get(k0)?.value).toBe("v0-next");
    expect(snapBurst.rows.get(k1)?.value).toBe("v1");
    expect(snapBurst.rows.get(k2)?.value).toBe("v2");
    expect(snapBurst.rows.get(k3)?.value).toBe("v3");

    await drain();

    // 3. Reject middle staged write (k1) -> unstage shrinks staged list; other staged values remain
    pending.find((entry) => entry.key === k1)!.reject("cmux.settings.invalid");
    expect((await p1).ok).toBe(false);
    const snapAfterReject = store.getSnapshot();
    expect(snapAfterReject.rows.get(k1)?.value).toBe(subset[1]!.default);
    expect(snapAfterReject.rows.get(k0)?.value).toBe("v0-next");
    expect(snapAfterReject.rows.get(k2)?.value).toBe("v2");
    expect(snapAfterReject.rows.get(k3)?.value).toBe("v3");

    // 4. Resolve remaining writes (including queued k0 -> v0-next after v0 settles) -> base updates cleanly
    for (const entry of pending.splice(0)) {
      if (entry.key !== k1) entry.resolve();
    }
    await drain();
    for (const entry of pending.splice(0)) {
      entry.resolve();
    }
    const results = await Promise.all([p0, p0Next, p2, p3]);
    for (const result of results) expect(result.ok).toBe(true);
    expect(store.getSnapshot().rows.get(k0)?.value).toBe("v0-next");
    expect(store.getSnapshot().rows.get(k2)?.value).toBe("v2");
    expect(store.getSnapshot().rows.get(k3)?.value).toBe("v3");
  } finally {
    store.dispose();
  }
});

test("matchShikiDocument matches the reference DOCUMENT regex on edge cases", () => {
  const reference =
    /^(const lang = |export default )Object\.freeze\(JSON\.parse\(("(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*')\)\)$/m;

  const samples = [
    `const lang = Object.freeze(JSON.parse("a" + "b"))`,
    `export default Object.freeze(JSON.parse("hello\\nworld"))`,
    `export default Object.freeze(JSON.parse('it\\'s'))`,
    `const lang = Object.freeze(JSON.parse("trailing\\\\"))`,
    `const lang = Object.freeze(JSON.parse("bad\\\nline"))`,
    `  const lang = Object.freeze(JSON.parse("indented"))`,
    `foo\r\nexport default Object.freeze(JSON.parse("{}"))`,
    `foo\r\nexport default Object.freeze(JSON.parse("{}"))\r\nbar`,
    `export default Object.freeze(JSON.parse("a\rb"))`,
    `export default Object.freeze(JSON.parse("a\\\rb"))`,
    `export default Object.freeze(JSON.parse(""))`,
    `const lang = Object.freeze(JSON.parse("bad") + 1)\nexport default Object.freeze(JSON.parse("{\\"ok\\":true}"))`,
  ];

  for (const sample of samples) {
    const fast = matchShikiDocument(sample);
    const ref = sample.match(reference);
    expect(fast === null).toBe(ref === null);
    if (fast && ref) {
      expect(fast.prefix).toBe(ref[1]!);
      expect(fast.literal).toBe(ref[2]!);
      expect(fast.start).toBe(ref.index!);
      expect(fast.end).toBe(ref.index! + ref[0].length);
    }
  }

  // Verify packShikiModule refuses malformed non-document modules
  expect(() => packShikiModule("export default 42;", "/fake/foo.mjs")).toThrow(/holds no Object\.freeze/);
});

test("resolveTestWorkerCount respects CMUX_CI_CPU_BUDGET, host parallelism, and edge env values", () => {
  const envVar = "CMUX_TEST_WAVE28_WORKERS";
  const prevWorkers = process.env[envVar];
  const prevBudget = process.env.CMUX_CI_CPU_BUDGET;
  const host = Math.max(1, availableParallelism());
  try {
    delete process.env.CMUX_CI_CPU_BUDGET;

    process.env[envVar] = "0";
    expect(resolveTestWorkerCount(20, { envVar, maxWorkers: 8 })).toBe(1);

    process.env[envVar] = "1";
    expect(resolveTestWorkerCount(20, { envVar, maxWorkers: 8 })).toBe(1);

    process.env[envVar] = "3";
    expect(resolveTestWorkerCount(20, { envVar, maxWorkers: 8 })).toBe(Math.min(3, host));

    process.env[envVar] = "99";
    expect(resolveTestWorkerCount(20, { envVar, maxWorkers: 6 })).toBe(Math.min(6, host));

    for (const invalid of ["-1", "NaN", "2foo", "1.5", ""]) {
      process.env[envVar] = invalid;
      expect(resolveTestWorkerCount(20, { envVar, maxWorkers: 4 })).toBe(Math.min(4, host));
    }

    delete process.env[envVar];
    expect(resolveTestWorkerCount(1, { envVar, maxWorkers: 8 })).toBe(1);
    expect(resolveTestWorkerCount(10, { envVar, maxWorkers: 8, minItemsPerWorker: 4 })).toBe(Math.min(2, host));

    // CMUX_CI_CPU_BUDGET clamps both default and explicit env overrides.
    process.env.CMUX_CI_CPU_BUDGET = "2";
    expect(resolveTestWorkerCount(20, { envVar, maxWorkers: 8 })).toBe(Math.min(2, host));
    process.env[envVar] = "8";
    expect(resolveTestWorkerCount(20, { envVar, maxWorkers: 8 })).toBe(Math.min(2, host));

    // Invalid CMUX_CI_CPU_BUDGET values fall back to host parallelism.
    delete process.env[envVar];
    for (const invalidBudget of ["0", "-2", "abc"]) {
      process.env.CMUX_CI_CPU_BUDGET = invalidBudget;
      expect(resolveTestWorkerCount(20, { envVar, maxWorkers: 4 })).toBe(Math.min(4, host));
    }
  } finally {
    if (prevWorkers === undefined) delete process.env[envVar];
    else process.env[envVar] = prevWorkers;
    if (prevBudget === undefined) delete process.env.CMUX_CI_CPU_BUDGET;
    else process.env.CMUX_CI_CPU_BUDGET = prevBudget;
  }
});

test("runBoundedWorkers rejects on unsettled exit code 0, terminates live siblings, guards non-finite counts, and preserves parity", async () => {
  const dir = mkdtempSync(path.join(tmpdir(), "cmux-wave28-worker-"));
  try {
    // 1. Worker 0 exits cleanly with code 0 without posting while worker 1 stays alive on a long timer:
    //    must reject promptly and terminate worker 1 in finally (never hang or leak).
    const siblingWorker = path.join(dir, "silent-exit-with-live-sibling.mjs");
    writeFileSync(
      siblingWorker,
      `import { workerData } from "node:worker_threads";\n` +
        `if (workerData.entries[0].index === 0) process.exit(0);\n` +
        `setInterval(() => {}, 10_000);\n`,
    );
    const startMs = performance.now();
    await expect(
      runBoundedWorkers<number, number>({
        workerUrl: siblingWorker,
        items: [1, 2, 3, 4],
        workerCount: 2,
        runSerial: (xs) => xs.map((x) => x * 2),
      }),
    ).rejects.toThrow(/exited with code 0 before posting a result/);
    expect(performance.now() - startMs).toBeLessThan(5_000);

    // 2. Non-finite workerCount falls back cleanly to serial execution without crashing.
    expect(
      await runBoundedWorkers<number, number>({
        workerUrl: siblingWorker,
        items: [1, 2, 3],
        workerCount: Number.NaN,
        runSerial: (xs) => xs.map((x) => x * 2),
      }),
    ).toEqual([2, 4, 6]);
    expect(
      await runBoundedWorkers<number, number>({
        workerUrl: siblingWorker,
        items: [1, 2, 3],
        workerCount: Number.POSITIVE_INFINITY,
        runSerial: (xs) => xs.map((x) => x * 3),
      }),
    ).toEqual([3, 6, 9]);

    // 3. Parallel icon digest computation matches serial computation 100% identically.
    const sampleIcons = Object.keys(bundledIconPack.icons).slice(0, 8);
    const serial = computeIconDigestPairs(sampleIcons);
    const parallel = await runBoundedWorkers({
      workerUrl: new URL("./support/iconDefaultMarkupWorker.tsx", import.meta.url),
      items: sampleIcons,
      workerCount: 2,
      runSerial: computeIconDigestPairs,
    });
    expect(parallel).toEqual(serial);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
