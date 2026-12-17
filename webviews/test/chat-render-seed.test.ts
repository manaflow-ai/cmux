// l10n-allow-file: test fixture rows, not shipped UI.
// The chat's render seed (chatSnapshot/dataSeed.ts) and the live reconcile over it (seedRows.ts): Leo,
// 2026-12-09, on the update relaunch: "is there a way to carry that over + have it be mildly interactable
// even as stuff comes in? ... the chats unloading and reloading cause a few shifts too". A seed built at the
// quit reads back to the same rows, place and heights; a live frame equal to the seed changes nothing (same
// row objects, same array), and one with a changed row replaces only that row.
import { afterAll, beforeAll, beforeEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import type { AcpmuxRow, AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import { importWithDom } from "./support/importWithDom";

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const saved = { window: scope.window, document: scope.document, had: "window" in scope };
beforeAll(() => {
  scope.window = dom.window;
  scope.document = dom.window.document;
});
afterAll(() => {
  if (saved.had) Object.assign(scope, { window: saved.window, document: saved.document });
});

const seedModule = await importWithDom(() => import("../src/agent-session/acpmux/chatSnapshot/dataSeed"));
const { buildSeed, seedOf, readSeed, takeBootSeed, seedTaken, resetSeedsForTests, SEED_GLOBAL, SEED_MISS_GLOBAL } =
  seedModule;
const { reuseRows, withSeedRows, sameValue } = await importWithDom(
  () => import("../src/agent-session/acpmux/seedRows"),
);
const { keptLayouts } = await importWithDom(() => import("../src/agent-session/acpmux/transcriptKeptLayouts"));
const { LayeredMap } = await importWithDom(() => import("../src/agent-session/acpmux/conversation/layeredMap"));
const { emptySnapshot } = await importWithDom(() => import("../src/agent-session/acpmux/snapshotCache"));

const SESSION = "0190a000-0000-7000-8000-00000000se01";

function row(n: number, text = `Answer ${n}`, version = 1): AcpmuxRow {
  return { id: `r${n}`, version, at: 1_000 + n, kind: n % 2 ? "user" : "assistant", text, turnId: `t${n >> 1}` };
}
function chat(rows: AcpmuxRow[], extra: Partial<AcpmuxSnapshot> = {}): AcpmuxSnapshot {
  return { ...emptySnapshot(), sessionId: SESSION, rows, connection: "attached", ...extra };
}
const win = () => dom.window as unknown as Record<string, unknown>;

beforeEach(() => {
  resetSeedsForTests();
  keptLayouts.clear();
  delete win()[SEED_GLOBAL];
  delete win()[SEED_MISS_GLOBAL];
  delete win().__cmuxRestoredChat;
});

test("a seed built at the quit reads back to the same rows and place, restored as connecting", () => {
  const rows = Array.from({ length: 40 }, (_, i) => row(i));
  const seed = buildSeed(chat(rows), { rowId: "r12", offset: 7 }, 42)!;
  expect(seed.header).toEqual({
    format: 1,
    session_id: SESSION,
    protocol_version: 1,
    rows: 40,
    bytes: seed.snapshot.length,
    anchor_row_id: "r12",
    anchor_in_rows: true,
    saved_at_ms: 42,
  });
  const read = readSeed(JSON.parse(JSON.stringify(seed)), SESSION);
  if ("why" in read) throw new Error(read.why);
  expect(read.snapshot.rows).toEqual(rows);
  expect(read.snapshot.connection).toBe("connecting");
  expect(read.anchor).toEqual({ rowId: "r12", offset: 7 });
});

test("a seed of another chat, format or protocol, or with its place outside its rows, is refused", () => {
  const seed = buildSeed(chat([row(1), row(2)]), { rowId: "r1", offset: 0 })!;
  expect(readSeed(seed, "other")).toEqual({ why: "other_session" });
  expect(readSeed({ ...seed, header: { ...seed.header, format: 2 } }, SESSION)).toEqual({ why: "format" });
  expect(readSeed({ ...seed, header: { ...seed.header, protocol_version: 2 } }, SESSION)).toEqual({ why: "protocol" });
  expect(readSeed({ ...seed, anchor: { rowId: "gone", offset: 0 } }, SESSION)).toEqual({ why: "anchor_missing" });
  expect(readSeed(null, SESSION)).toEqual({ why: "none" });
  expect(buildSeed(chat([]), null)).toBeUndefined();
});

test("a chat past the bound keeps its newest rows, and says its place is outside them", () => {
  const big = "x".repeat(8_000);
  const rows = Array.from({ length: 200 }, (_, i) => row(i, big));
  const seed = buildSeed(chat(rows), { rowId: "r0", offset: 0 })!;
  expect(seed.header.rows).toBeLessThan(200);
  expect(seed.snapshot.length).toBeLessThanOrEqual(640 * 1024);
  expect(seed.header.anchor_in_rows).toBe(false);
});

test("the seed carries the heights the transcript drew, and the chat's first show takes them", () => {
  const rows = [row(1), row(2), row(3)];
  const heights = new WeakMap<AcpmuxRow, { width: number; height: number }>();
  rows.forEach((r, i) => heights.set(r, { width: 640, height: 40 + i }));
  const drawn = LayeredMap.empty<any>().with(
    new Map(rows.map((r, i) => [r.id, { sessionId: SESSION, version: 1, width: 640, height: 50 + i }])),
  );
  keptLayouts.record(SESSION, { drawn, rows, heights, look: 1, view: 1, registry: 1 });
  const seed = buildSeed(chat(rows), null)!;
  expect(seed.layout.map((l) => [l.id, l.est?.height, l.drawn?.height])).toEqual([
    ["r1", 40, 50],
    ["r2", 41, 51],
    ["r3", 42, 52],
  ]);
  // The next launch: a page with no layout of its own.
  keptLayouts.clear();
  win().__cmuxRestoredChat = SESSION;
  win()[SEED_GLOBAL] = JSON.parse(JSON.stringify(seed));
  const taken = takeBootSeed()!;
  expect(taken.sessionId).toBe(SESSION);
  expect(seedTaken(SESSION)).toBe(true);
  expect(takeBootSeed()).toBeUndefined();
  const shown = keptLayouts.show(SESSION, {}, {}, {}, 1)!;
  expect(["r1", "r2", "r3"].map((id) => shown.get(id)?.height)).toEqual([50, 51, 52]);
  const into = keptLayouts.seed(SESSION, taken.snapshot.rows, new WeakMap(), 1);
  expect(taken.snapshot.rows.map((r) => into.get(r)?.height)).toEqual([40, 41, 42]);
});

test("a refused seed records why and draws nothing", () => {
  win().__cmuxRestoredChat = SESSION;
  win()[SEED_GLOBAL] = { header: { format: 9 } };
  expect(takeBootSeed()).toBeUndefined();
  expect(win()[SEED_MISS_GLOBAL]).toBe("format");
});

test("a seed reads the mounted transcript at save time and ignores a stale session", () => {
  const shown = chat([row(1), row(2), row(3)]);
  const place = { rowId: "r2", offset: 12.5 };
  let following = false;
  let reads = 0;
  const read = () => {
    reads++;
    return following ? null : place;
  };
  expect(seedOf(SESSION, shown, read)?.anchor).toEqual(place);
  following = true;
  expect(seedOf(SESSION, shown, read)?.anchor).toBeNull();
  expect(seedOf("previous", shown, read)).toBeUndefined();
  expect(seedOf(SESSION, undefined, read)).toBeUndefined();
  expect(reads).toBe(2);
});

test("live rows equal to the seed keep the seed's objects and array; a changed row alone is replaced", () => {
  const seeded = [row(1), row(2), row(3)];
  const live = seeded.map((r) => ({ ...r }));
  expect(reuseRows(seeded, live)).toBe(seeded);
  const changed = [{ ...seeded[0]! }, { ...seeded[1]!, text: "Answer 2, edited", version: 2 }, { ...seeded[2]! }];
  const out = reuseRows(seeded, changed);
  expect(out[0]).toBe(seeded[0]);
  expect(out[1]).toBe(changed[1]);
  expect(out[2]).toBe(seeded[2]);
  const appended = [...live, row(4)];
  const grown = reuseRows(seeded, appended);
  expect(grown.slice(0, 3)).toEqual(seeded);
  expect(grown[0]).toBe(seeded[0]);
  expect(grown[3]).toBe(appended[3]);
  // Same id and version but other content is not the same row.
  const odd = [{ ...seeded[0]!, text: "other" }, seeded[1]!, seeded[2]!];
  expect(reuseRows(seeded, odd)[0]).toBe(odd[0]);
  expect(sameValue({ a: [1, { b: 2 }] }, { a: [1, { b: 2 }], c: undefined })).toBe(true);
});

test("the reconcile runs until the attach's frame, then frames are drawn as given", () => {
  const passthrough = { keep: (_p: unknown, n: AcpmuxSnapshot) => n, clientLost() {} };
  let clock = 0;
  const chrome = withSeedRows(passthrough, true, () => clock);
  const seeded = chat([row(1), row(2)], { connection: "connecting" });
  const connecting = chrome.keep(
    seeded,
    chat(
      seeded.rows.map((r) => ({ ...r })),
      { connection: "connecting" },
    ),
  );
  expect(connecting.rows).toBe(seeded.rows);
  const attached = chrome.keep(connecting, chat(seeded.rows.map((r) => ({ ...r }))));
  expect(attached.rows).toBe(seeded.rows);
  expect(chrome.armed()).toBe(false);
  const after = chat(seeded.rows.map((r) => ({ ...r })));
  expect(chrome.keep(attached, after).rows).toBe(after.rows);
  // A daemon that never answers stops the compare at its bound.
  const late = withSeedRows(passthrough, true, () => clock);
  clock = 20_000;
  const frame = chat(
    seeded.rows.map((r) => ({ ...r })),
    { connection: "connecting" },
  );
  expect(late.keep(seeded, frame).rows).toBe(frame.rows);
});
