// sameJson (src/sameJson.ts, re-exported at src/agent-session/acpmux/sameJson.ts): tells a summary
// acpmux sends again unchanged from a change, and replaces JSON.stringify equality checks.
import { describe, expect, test } from "bun:test";
import { sameJson, sameJsonObjectsWithoutKey } from "../src/sameJson";
import { sameJson as acpmuxSameJson } from "../src/agent-session/acpmux/sameJson";

test("equal JSON values are the same whatever their key order", () => {
  expect(sameJson({ a: 1, b: [1, { c: "x" }], d: null }, { d: null, b: [1, { c: "x" }], a: 1 })).toBe(true);
  expect(sameJson({ a: 1, gone: undefined }, { a: 1 })).toBe(true);
  expect(sameJson([], [])).toBe(true);
});

test("any difference is a change", () => {
  expect(sameJson({ a: 1 }, { a: 2 })).toBe(false);
  expect(sameJson({ a: 1 }, { a: 1, b: 0 })).toBe(false);
  expect(sameJson({ a: [1, 2] }, { a: [2, 1] })).toBe(false);
  expect(sameJson({ a: {} }, { a: [] })).toBe(false);
  expect(sameJson({ a: null }, { a: {} })).toBe(false);
  expect(sameJson({ a: "1" }, { a: 1 })).toBe(false);
});

describe("sameJson zero-allocation structural equality", () => {
  test("re-export in agent-session/acpmux points to shared sameJson", () => {
    expect(acpmuxSameJson).toBe(sameJson);
  });

  test("handles primitives, non-finite numbers, -0, and omitted root values like JSON.stringify", () => {
    expect(sameJson(1, 1)).toBe(true);
    expect(sameJson(-0, 0)).toBe(true);
    expect(sameJson(NaN, NaN)).toBe(true);
    expect(sameJson(NaN, null)).toBe(true);
    expect(sameJson(Infinity, null)).toBe(true);
    expect(sameJson(-Infinity, NaN)).toBe(true);
    expect(sameJson("abc", "abc")).toBe(true);
    expect(sameJson("abc", "def")).toBe(false);
    expect(sameJson(true, false)).toBe(false);
    expect(sameJson(null, null)).toBe(true);
    expect(sameJson(undefined, undefined)).toBe(true);
    expect(sameJson(undefined, () => {})).toBe(true);
    expect(sameJson(undefined, Symbol("x"))).toBe(true);
    expect(sameJson(undefined, null)).toBe(false);
    expect(sameJson(null, {})).toBe(false);
    expect(sameJson([], {})).toBe(false);
  });

  test("treats object keys as order-insensitive and omits undefined/function/symbol properties", () => {
    expect(sameJson({ a: 1, b: 2 }, { b: 2, a: 1 })).toBe(true);
    expect(sameJson({ a: 1, b: undefined }, { a: 1 })).toBe(true);
    expect(sameJson({ a: 1, fn: () => {}, sym: Symbol("s") }, { a: 1 })).toBe(true);
    expect(sameJson({ a: 1, b: undefined }, { a: 1, b: null })).toBe(false);
    expect(sameJson({ a: 1 }, { a: 1, b: 2 })).toBe(false);
    const nullProto = Object.assign(Object.create(null), { a: 1, b: [true, null] });
    expect(sameJson(nullProto, { b: [true, undefined], a: 1 })).toBe(true);
  });

  test("treats arrays as order-sensitive and normalizes omitted/non-finite elements to null", () => {
    expect(sameJson([1, 2, 3], [1, 2, 3])).toBe(true);
    expect(sameJson([1, 2, 3], [1, 3, 2])).toBe(false);
    expect(sameJson([1, undefined, NaN, Infinity, () => {}], [1, null, null, null, null])).toBe(true);
    const sparse: unknown[] = [];
    sparse.length = 2;
    expect(sameJson(sparse, [null, null])).toBe(true);
    expect(sameJson([1], [1, 2])).toBe(false);
  });

  test("supports Date, invalid Date, custom toJSON(key), boxed primitives, and BigInt throw", () => {
    expect(sameJson(new Date(1_700_000_000_000), new Date(1_700_000_000_000))).toBe(true);
    expect(sameJson(new Date(1_700_000_000_000), new Date(1_700_000_000_001))).toBe(false);
    expect(sameJson(new Date(1_700_000_000_000), new Date(1_700_000_000_000).toISOString())).toBe(true);
    expect(sameJson(new Date(NaN), null)).toBe(true);

    const seenKeys: string[] = [];
    const custom = {
      toJSON(key: string) {
        seenKeys.push(key);
        return { tag: key, ok: true };
      },
    };
    expect(sameJson({ inner: custom }, { inner: { tag: "inner", ok: true } })).toBe(true);
    expect(sameJson([custom], [{ tag: "0", ok: true }])).toBe(true);
    expect(seenKeys).toEqual(["inner", "0"]);

    // Right-hand nested toJSON hooks must be called at most once per property.
    let rightCalls = 0;
    const rightHook = {
      toJSON() {
        rightCalls += 1;
        return rightCalls === 1 ? 1 : undefined;
      },
    };
    expect(sameJson({ x: 1 }, { x: rightHook })).toBe(true);
    expect(rightCalls).toBe(1);

    // Extra right-hand key whose toJSON returns undefined is omitted (matches left).
    let extraCalls = 0;
    const extraOmitted = {
      toJSON() {
        extraCalls += 1;
        return undefined;
      },
    };
    expect(sameJson({ x: 1 }, { x: 1, extra: extraOmitted })).toBe(true);
    expect(extraCalls).toBe(1);
    expect(sameJson({ x: extraOmitted }, { x: 1 })).toBe(false);

    expect(sameJson(new Number(42), 42)).toBe(true);
    expect(sameJson(new String("hi"), "hi")).toBe(true);
    expect(sameJson(new Boolean(false), false)).toBe(true);
    expect(() => sameJson(1n, 1n)).toThrow(TypeError);
    expect(() => sameJson({ x: 1n }, { x: 1 })).toThrow(TypeError);
  });

  test("matches JSON.stringify on equal and unequal nested payloads", () => {
    const a = {
      rules: Array.from({ length: 40 }, (_, i) => ({
        id: `rule-${i}`,
        scope: i % 2 === 0 ? "workspace" : "global",
        enabled: true,
        tags: ["perf", `t-${i}`],
        meta: { priority: i, note: i % 3 === 0 ? null : `note-${i}` },
      })),
    };
    const b = structuredClone(a);
    const c = structuredClone(a);
    c.rules[39]!.meta.priority = 999;

    expect(sameJson(a, b)).toBe(JSON.stringify(a) === JSON.stringify(b));
    expect(sameJson(a, c)).toBe(JSON.stringify(a) === JSON.stringify(c));
  });

  test("sameJsonObjectsWithoutKey ignores one top-level key and preserves JSON semantics on all others", () => {
    expect(sameJsonObjectsWithoutKey({ a: 1, updatedAt: 10 }, { a: 1, updatedAt: 99 }, "updatedAt")).toBe(true);
    expect(sameJsonObjectsWithoutKey({ a: 1, updatedAt: 10 }, { a: 2, updatedAt: 10 }, "updatedAt")).toBe(false);
    expect(sameJsonObjectsWithoutKey({ a: 1, members: [1, 2] }, { a: 1 }, "members")).toBe(true);
    expect(sameJsonObjectsWithoutKey({ a: 1 }, { a: 1, extra: 2 }, "members")).toBe(false);
    expect(sameJsonObjectsWithoutKey({ a: 1 }, { a: 1, extra: undefined }, "members")).toBe(true);
    expect(
      sameJsonObjectsWithoutKey({ a: 1, nested: { members: 1 } }, { a: 1, nested: { members: 2 } }, "members"),
    ).toBe(false);
    expect(() => sameJsonObjectsWithoutKey({ a: 1 }, { a: 1, bad: 1n }, "members")).toThrow(TypeError);
    expect(sameJsonObjectsWithoutKey({ a: 1, members: 1n }, { a: 1, members: 2n }, "members")).toBe(true);
  });
});
