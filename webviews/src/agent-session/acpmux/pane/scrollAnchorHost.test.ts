// Where a fresh page opens its chat (scrollAnchorHost.ts `openingAnchor`): the place its handshake
// carries, with no host round trip, else the host's answer to `chat.scrollAnchor.get`.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { setNativeHost } from "../native";
import { carriedPlace, openingAnchor, placeBeforeSwitch, postScrollAnchor, withRecord } from "./scrollAnchorHost";

// `callNative` reads the page's host from `window`.
const scope = globalThis as Record<string, unknown>;
const had = "window" in scope;
const before = scope.window;
beforeAll(() => {
  scope.window = new JSDOM("<!doctype html>", { url: "http://localhost/" }).window;
});
afterAll(() => {
  if (had) scope.window = before;
  else delete scope.window;
});
afterEach(() => setNativeHost(undefined));

/// A host that keeps `place` for every chat, and the calls the page made to it.
function host(place: unknown) {
  const calls: { method: string; params: unknown }[] = [];
  setNativeHost(async (method, params) => {
    calls.push({ method, params });
    return method === "chat.scrollAnchor.get" ? place : null;
  });
  return calls;
}

test("a place the handshake carries is the chat's, and the host is not asked", async () => {
  const calls = host({ rowId: "user-1", offset: 4 });
  expect(await openingAnchor("s-1", { scrollAnchor: { rowId: "user-42", offset: 120.5 } })).toEqual({
    sessionId: "s-1",
    rowId: "user-42",
    offset: 120.5,
  });
  expect(calls).toEqual([]);
});

test("a handshake that says no place is kept opens the chat at its latest message, and the host is not asked", async () => {
  const calls = host({ rowId: "user-1", offset: 4 });
  expect(await openingAnchor("s-1", {})).toBeUndefined();
  expect(await openingAnchor("s-1", { scrollAnchor: null })).toBeUndefined();
  expect(calls).toEqual([]);
});

test("a handshake with no place, or one the page cannot read, asks the host as before", async () => {
  const calls = host({ rowId: "user-1", offset: 4 });
  const asked = { sessionId: "s-1", rowId: "user-1", offset: 4 };
  // An older app sends none; a place with a wrong shape is not trusted to mean "none kept".
  for (const place of [
    undefined,
    null,
    "top",
    { scrollAnchor: { rowId: "", offset: 1 } },
    { scrollAnchor: { rowId: "user-9" } },
  ])
    expect(await openingAnchor("s-1", place)).toEqual(asked);
  expect(calls.map((call) => call.method)).toEqual(Array(5).fill("chat.scrollAnchor.get"));
  expect(calls[0]!.params).toEqual({ sessionId: "s-1" });
});

test("carriedPlace tells a place, none kept and no word apart", () => {
  expect(carriedPlace({ scrollAnchor: { rowId: "a", offset: 0 } })).toEqual({ rowId: "a", offset: 0 });
  expect(carriedPlace({})).toBeNull();
  expect(carriedPlace(undefined)).toBeUndefined();
  expect(carriedPlace({ scrollAnchor: { rowId: "a", offset: Number.NaN } })).toBeUndefined();
});

test("a kept place carries its row's record both ways, and an old place without one still opens", async () => {
  const calls = host({ rowId: "user-361", offset: 58.75, seq: 361 });
  expect(await openingAnchor("s-1", undefined)).toEqual({
    sessionId: "s-1",
    rowId: "user-361",
    offset: 58.75,
    seq: 361,
  });
  expect(carriedPlace({ scrollAnchor: { rowId: "user-42", offset: 3, seq: 40 } })).toEqual({
    rowId: "user-42",
    offset: 3,
    seq: 40,
  });
  // A record number the page cannot use is dropped, not trusted: the place still opens as before.
  for (const seq of [0, -1, 1.5, "40", null])
    expect(carriedPlace({ scrollAnchor: { rowId: "user-42", offset: 3, seq } })).toEqual({
      rowId: "user-42",
      offset: 3,
    });
  postScrollAnchor(
    "s-2",
    withRecord({ rowId: "user-7", offset: 2 }, { rowSeq: (id) => (id === "user-7" ? 25 : undefined) }),
  );
  postScrollAnchor("s-3", withRecord({ rowId: "local-1", offset: 0 }, { rowSeq: () => undefined }));
  await Promise.resolve();
  expect(calls.filter((call) => call.method === "chat.scrollAnchor").map((call) => call.params)).toEqual([
    { sessionId: "s-2", rowId: "user-7", offset: 2, seq: 25 },
    { sessionId: "s-3", rowId: "local-1", offset: 0 },
  ]);
});

test("an in-page switch reads the place only when something can answer it", async () => {
  expect(placeBeforeSwitch("s-1")).toBeUndefined();
  host({ rowId: "user-9", offset: 1, seq: 9 });
  expect(await placeBeforeSwitch("s-1")).toEqual({ sessionId: "s-1", rowId: "user-9", offset: 1, seq: 9 });
});

test("a drawn-only row's place takes the record of the nearest row with one", () => {
  const client = { rowSeq: (id: string) => ({ "user-371": 371, "assistant-380": 380 })[id] };
  const rows = [{ id: "user-371" }, { id: "worked-user-371" }, { id: "assistant-380" }];
  expect(withRecord({ rowId: "worked-user-371", offset: 13.5 }, client, rows)).toEqual({
    rowId: "worked-user-371",
    offset: 13.5,
    seq: 371,
  });
  // Nothing above with a record: the nearest below.
  expect(withRecord({ rowId: "since", offset: 0 }, client, [{ id: "since" }, { id: "assistant-380" }])).toEqual({
    rowId: "since",
    offset: 0,
    seq: 380,
  });
  // A row the rows do not hold, and no record anywhere: the place as it was.
  expect(withRecord({ rowId: "gone", offset: 2 }, client, rows)).toEqual({ rowId: "gone", offset: 2 });
});
