// Leo 2026-12-08, with a recording: "the composer search area seems to sometimes have these errant
// suggestions flicker in and out of suggestion". With "fleet" typed, a "Codex (sr2) in
// /tmp/acpmux-peer-scratch-…" start came and went every quarter to half second while nothing was
// typed; every row under it moved, so the highlighted "Search the web" row jumped under the pointer.
import { expect, test } from "bun:test";
import { EMPTY_OMNIBAR } from "../omnibar";
import { chatFolders, isPeerScratch, type AcpmuxSessionEntry } from "../sessionList";
import { omnibarFolders } from "./launchRows";
import { screenRows, type ScreenRow } from "./screenModel";
import { nextExpiry, ROW_HOLD_MS, type SteadyState, steadyRows } from "./steadyRows";

type Row = { key: string };
const keyOf = (row: Row) => row.key;
const r = (...keys: string[]) => keys.map((key) => ({ key }));
const keys = (state: SteadyState<Row>) => state.rows.map(keyOf);

test("a source that lists a row, then not, then again, never moves the rows the person sees", () => {
  const withRow = r("ask", "pr", "a", "b", "launch", "gallery", "search");
  const without = r("ask", "pr", "a", "b", "gallery", "search");
  let state = steadyRows(undefined, withRow, "fleet", 0, keyOf, "search");
  const shown = keys(state);
  // The flap at Leo's cadence: a quarter second each way, for three seconds.
  for (let at = 250; at <= 3000; at += 250) {
    state = steadyRows(state, at % 500 === 0 ? without : withRow, "fleet", at, keyOf, "search");
    expect(keys(state)).toEqual(shown);
  }
});

test("a row its source dropped goes after a second, not before", () => {
  let state = steadyRows(undefined, r("ask", "launch", "search"), "fleet", 0, keyOf);
  state = steadyRows(state, r("ask", "search"), "fleet", 100, keyOf);
  expect(keys(state)).toEqual(["ask", "launch", "search"]);
  expect(nextExpiry(state, 100)).toBe(ROW_HOLD_MS);
  state = steadyRows(state, r("ask", "search"), "fleet", 100 + ROW_HOLD_MS - 1, keyOf);
  expect(keys(state)).toEqual(["ask", "launch", "search"]);
  state = steadyRows(state, r("ask", "search"), "fleet", 100 + ROW_HOLD_MS, keyOf);
  expect(keys(state)).toEqual(["ask", "search"]);
  expect(nextExpiry(state, 100 + ROW_HOLD_MS)).toBeUndefined();
});

test("a new row comes in under the highlighted row, never above it", () => {
  let state = steadyRows(undefined, r("ask", "pr", "gallery", "search"), "fleet", 0, keyOf, "gallery");
  state = steadyRows(state, r("ask", "pr", "launch", "gallery", "search"), "fleet", 50, keyOf, "gallery");
  expect(keys(state)).toEqual(["ask", "pr", "gallery", "launch", "search"]);
  // The highlight is by item: still the gallery row, at the index it had.
  expect(keys(state).indexOf("gallery")).toBe(2);
});

test("rows above the highlighted row keep their order when a source reorders them", () => {
  let state = steadyRows(undefined, r("ask", "a", "b", "search"), "fleet", 0, keyOf, "search");
  state = steadyRows(state, r("ask", "b", "a", "search"), "fleet", 50, keyOf, "search");
  expect(keys(state)).toEqual(["ask", "a", "b", "search"]);
});

test("a listed row updates in place: its new copy, same place", () => {
  const first = [
    { key: "a", title: "old" },
    { key: "b", title: "b" },
  ];
  let state = steadyRows(undefined, first, "x", 0, keyOf, "b");
  state = steadyRows(
    state,
    [
      { key: "a", title: "new" },
      { key: "b", title: "b" },
    ],
    "x",
    10,
    keyOf,
    "b",
  );
  expect(state.rows[0]).toEqual({ key: "a", title: "new" });
});

test("the same rows keep the same list, so nothing redraws", () => {
  const rows = r("ask", "search");
  const state = steadyRows(undefined, rows, "x", 0, keyOf);
  expect(steadyRows(state, [...rows], "x", 10, keyOf).rows).toBe(state.rows);
});

test("new text shows its own rows at once", () => {
  let state = steadyRows(undefined, r("ask", "launch", "search"), "flee", 0, keyOf, "search");
  state = steadyRows(state, r("ask", "search"), "fleet", 10, keyOf, "search");
  expect(keys(state)).toEqual(["ask", "search"]);
});

const scratch = "/tmp/acpmux-peer-scratch-1000-01a22de17fd372b69124b45b5346f3c9/fleet-bench-hetzner-1";
const macScratch =
  "/private/var/folders/px/zdjbrf050bs5yx788x4lf00w0000gn/T/acpmux-peer-scratch-501-01a22de4e28d7007b1090da234d89614/fleet-bench-air-blue";
const session = (sessionId: string, cwd: string, extra: Partial<AcpmuxSessionEntry> = {}) =>
  ({ sessionId, cwd, ...extra }) as AcpmuxSessionEntry;

test("a peer's scratch folder is internal, on Linux and on a Mac", () => {
  expect(isPeerScratch(scratch)).toBe(true);
  expect(isPeerScratch(macScratch)).toBe(true);
  expect(isPeerScratch("/tmp/acpmux-peer-scratch-1000-01a22de17fd372b69124b45b5346f3c9")).toBe(true);
  expect(isPeerScratch("/Users/me/fun/fleet")).toBe(false);
  expect(isPeerScratch("/Users/me/acpmux-peer-scratch-notes")).toBe(false);
});

test("scratch folders and peers' chats are no folder of this Mac's to start in", () => {
  const sessions = [
    session("01a3", scratch, { peer: "hetzner-1" }),
    session("01a2", macScratch),
    session("01a1", "/home/cmux/chats/p4-fastpath-fleet-read", { peer: "hetzner-1" }),
    session("01a0", "/Users/me/fun/fleet-tools"),
  ];
  expect(chatFolders(sessions)).toEqual(["/Users/me/fun/fleet-tools"]);
  // A host-listed project in a scratch folder is none either.
  expect(omnibarFolders([{ cwd: scratch }, { cwd: "/Users/me/fun/fleet-tools" }], [macScratch])).toEqual([
    "/Users/me/fun/fleet-tools",
  ]);
  const rows: ScreenRow[] = screenRows("fleet", {
    omnibar: EMPTY_OMNIBAR,
    ask: { harness: "codex", agent: "Codex" },
    agents: [{ id: "codex", name: "Codex" }],
    defaultAgent: "codex",
    folders: [scratch, macScratch, "/Users/me/fun/fleet-tools"],
  });
  const launches = rows.filter((row) => row.type === "launch");
  expect(launches.map((row) => (row.type === "launch" ? row.folder : ""))).toEqual(["/Users/me/fun/fleet-tools"]);
});

test("chat folders keep their order while chats work: the list's order never moves one", () => {
  const a = session("01a1", "/Users/me/a");
  const b = session("01a2", "/Users/me/b");
  const c = session("01a3", "/Users/me/c");
  // The session list reorders as chats work; the folders a capped list keeps must not.
  expect(chatFolders([a, b, c])).toEqual(["/Users/me/c", "/Users/me/b", "/Users/me/a"]);
  expect(chatFolders([c, a, b])).toEqual(chatFolders([a, b, c]));
  expect(chatFolders([b, c, a])).toEqual(chatFolders([a, b, c]));
});
