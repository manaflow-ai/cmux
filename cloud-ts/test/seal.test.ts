import { expect, test } from "bun:test";
import type { FeatureCtx } from "../server/control/src/features/types.ts";
import { sealed } from "../server/control/src/seal.ts";
import { BunSql } from "../server/control/src/sql.ts";

// Secrets kept across a memory drop (seal.ts): written only with a key, never in the clear, and only
// readable with the same key under the same name.

function ctxOf(sql: BunSql, key?: string) {
  const held: Promise<unknown>[] = [];
  const ctx = { sql, env: key ? { CLOUD_TS_SEAL_KEY: key } : {}, waitUntil: (p: Promise<unknown>) => void held.push(p) } as unknown as FeatureCtx;
  return { ctx, settle: () => Promise.all(held.splice(0)) };
}

test("without a key nothing is written", async () => {
  const sql = new BunSql(":memory:");
  const { ctx, settle } = ctxOf(sql);
  const s = sealed<{ token: string }>(ctx, "logins");
  expect(s.on).toBe(false);
  s.put("a", { token: "SECRET-1" });
  await settle();
  expect((await s.load()).size).toBe(0);
  expect(sql.all("SELECT name FROM sqlite_master WHERE name = 'sealed'")).toEqual([]);
});

test("with a key a value comes back after memory is gone, and is not stored in the clear", async () => {
  const sql = new BunSql(":memory:");
  const a = ctxOf(sql, "key-one");
  const s = sealed<{ token: string }>(a.ctx, "logins");
  s.put("s1", { token: "SECRET-1" });
  s.put("s1", { token: "SECRET-2" }); // the later write wins
  s.put("s2", { token: "SECRET-3" });
  s.del("s2");
  await a.settle();
  const rows = sql.all<{ k: string; v: string }>("SELECT k, v FROM sealed");
  expect(rows.map((r) => r.k)).toEqual(["s1"]);
  expect(JSON.stringify(rows)).not.toContain("SECRET");

  // A fresh instance over the same database: what a wake-up does.
  const again = sealed<{ token: string }>(ctxOf(sql, "key-one").ctx, "logins");
  expect([...(await again.load())]).toEqual([["s1", { token: "SECRET-2" }]]);
  // Another store's name, or a row moved to another key, does not open.
  expect((await sealed(ctxOf(sql, "key-one").ctx, "other").load()).size).toBe(0);
  sql.run("UPDATE sealed SET k = 's9'");
  expect((await sealed(ctxOf(sql, "key-one").ctx, "logins").load()).size).toBe(0);
  expect(sql.all("SELECT k FROM sealed")).toEqual([]); // a row that does not open is dropped
});

test("another key reads nothing", async () => {
  const sql = new BunSql(":memory:");
  const a = ctxOf(sql, "key-one");
  sealed<{ token: string }>(a.ctx, "logins").put("s1", { token: "SECRET-1" });
  await a.settle();
  expect((await sealed(ctxOf(sql, "key-two").ctx, "logins").load()).size).toBe(0);
});
