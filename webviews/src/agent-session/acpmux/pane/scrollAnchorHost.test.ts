// Where a fresh page opens its chat (scrollAnchorHost.ts `openingAnchor`): the place its handshake
// carries, with no host round trip, else the host's answer to `chat.scrollAnchor.get`.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { setNativeHost } from "../native";
import { carriedPlace, openingAnchor } from "./scrollAnchorHost";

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
