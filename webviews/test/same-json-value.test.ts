import { describe, expect, test } from "bun:test";
import { sameJsonObjectExcept, sameJsonValue } from "../src/sameJsonValue";
import { QUICK_ACTION_DEFAULTS, sameQuickActions } from "../src/agent-session/acpmux/header/quickActions";

describe("sameJsonValue", () => {
  test("handles reference identity and primitive fast paths", () => {
    const obj = { a: 1, nested: [true, "ok", null] };
    expect(sameJsonValue(obj, obj)).toBe(true);
    expect(sameJsonValue(1, 1)).toBe(true);
    expect(sameJsonValue(-0, 0)).toBe(true);
    expect(sameJsonValue("abc", "abc")).toBe(true);
    expect(sameJsonValue(true, true)).toBe(true);
    expect(sameJsonValue(null, null)).toBe(true);
    expect(sameJsonValue("1", 1)).toBe(false);
    expect(sameJsonValue(0, false)).toBe(false);
    expect(sameJsonValue(null, {})).toBe(false);
    expect(sameJsonValue([], {})).toBe(false);
  });

  test("matches JSON.stringify semantics for NaN, Infinity, undefined, functions, and symbols", () => {
    expect(sameJsonValue(Number.NaN, Number.NaN)).toBe(true);
    expect(sameJsonValue(Number.NaN, null)).toBe(true);
    expect(sameJsonValue(Number.POSITIVE_INFINITY, null)).toBe(true);
    expect(sameJsonValue(Number.NEGATIVE_INFINITY, Number.POSITIVE_INFINITY)).toBe(true);

    // Top-level omitted values all serialize to undefined, distinct from null.
    expect(sameJsonValue(undefined, undefined)).toBe(true);
    expect(sameJsonValue(undefined, () => {})).toBe(true);
    expect(sameJsonValue(undefined, Symbol("x"))).toBe(true);
    expect(sameJsonValue(undefined, null)).toBe(false);
    expect(sameJsonValue(() => {}, null)).toBe(false);
  });

  test("omits undefined, function, and symbol properties on objects regardless of key order", () => {
    expect(sameJsonValue({ a: 1, b: undefined }, { a: 1 })).toBe(true);
    expect(sameJsonValue({ a: 1 }, { a: 1, b: undefined })).toBe(true);
    expect(sameJsonValue({ a: undefined }, { a: 1 })).toBe(false);
    expect(sameJsonValue({ a: 1 }, { a: undefined })).toBe(false);
    expect(sameJsonValue({ a: 1, fn: () => {}, sym: Symbol("s") }, { a: 1 })).toBe(true);
    expect(sameJsonValue({ a: 1, b: [1, { c: "x" }], d: null }, { d: null, b: [1, { c: "x" }], a: 1 })).toBe(true);
    expect(sameJsonValue({ a: 1 }, { a: 1, b: 0 })).toBe(false);
    expect(sameJsonValue({ a: 1, b: 0 }, { a: 1 })).toBe(false);

    const nullProtoA = Object.assign(Object.create(null), { a: 1, b: undefined });
    const nullProtoB = Object.assign(Object.create(null), { a: 1 });
    expect(sameJsonValue(nullProtoA, nullProtoB)).toBe(true);
    expect(sameJsonValue(nullProtoA, { a: 1 })).toBe(true);
  });

  test("ignores non-enumerable own properties like JSON.stringify", () => {
    const nonEnumLeft = Object.defineProperty({}, "x", { value: 1 });
    const nonEnumNullProto = Object.defineProperty(Object.create(null), "x", { value: 1 });
    expect(sameJsonValue(nonEnumLeft, { x: 2 })).toBe(false);
    expect(sameJsonValue(nonEnumLeft, { x: 1 })).toBe(false);
    expect(sameJsonValue({ x: 1 }, nonEnumLeft)).toBe(false);
    expect(sameJsonValue({ x: 2 }, nonEnumLeft)).toBe(false);
    expect(sameJsonValue(nonEnumLeft, {})).toBe(true);
    expect(sameJsonValue({}, nonEnumLeft)).toBe(true);
    expect(sameJsonValue(nonEnumLeft, { x: undefined })).toBe(true);
    expect(sameJsonValue(nonEnumNullProto, { x: 2 })).toBe(false);
    expect(sameJsonValue({ x: 1 }, nonEnumNullProto)).toBe(false);
  });

  test("coerces sparse/undefined/omitted/non-finite array slots to null and enforces order and length", () => {
    const sparse: unknown[] = [];
    sparse[0] = 1;
    sparse[2] = 3;
    expect(sameJsonValue(sparse, [1, null, 3])).toBe(true);
    expect(
      sameJsonValue(
        [1, undefined, () => {}, Symbol("k"), Number.NaN, Number.POSITIVE_INFINITY],
        [1, null, null, null, null, null],
      ),
    ).toBe(true);
    expect(sameJsonValue([1, 2], [2, 1])).toBe(false);
    expect(sameJsonValue([1, 2], [1, 2, 3])).toBe(false);
    expect(sameJsonValue([1, 2, undefined], [1, 2])).toBe(false);
  });

  test("supports Date, boxed primitives, and single-step toJSON(key) invoked once per property", () => {
    const d1 = new Date("2026-12-23T12:00:00.000Z");
    const d2 = new Date("2026-12-23T12:00:00.000Z");
    const d3 = new Date("2026-12-23T12:00:01.000Z");
    expect(sameJsonValue(d1, d2)).toBe(true);
    expect(sameJsonValue(d1, "2026-12-23T12:00:00.000Z")).toBe(true);
    expect(sameJsonValue(d1, d3)).toBe(false);
    expect(sameJsonValue(new Date(Number.NaN), null)).toBe(true);

    // eslint-disable-next-line no-new-wrappers
    expect(sameJsonValue(new Number(42), 42)).toBe(true);
    // eslint-disable-next-line no-new-wrappers
    expect(sameJsonValue(new Number(Number.NaN), null)).toBe(true);
    // eslint-disable-next-line no-new-wrappers
    expect(sameJsonValue(new String("hi"), "hi")).toBe(true);
    // eslint-disable-next-line no-new-wrappers
    expect(sameJsonValue(new Boolean(false), false)).toBe(true);

    let leftCalls = 0;
    let rightCalls = 0;
    const seenKeys: string[] = [];
    const left = {
      item: {
        toJSON(key: string) {
          leftCalls += 1;
          seenKeys.push(key);
          return { ok: true };
        },
      },
    };
    const right = {
      item: {
        toJSON(key: string) {
          rightCalls += 1;
          seenKeys.push(key);
          return { ok: true };
        },
      },
    };
    expect(sameJsonValue(left, right)).toBe(true);
    expect(leftCalls).toBe(1);
    expect(rightCalls).toBe(1);
    expect(seenKeys).toEqual(["item", "item"]);

    // Array slot toJSON receives string index key.
    const arrKeys: string[] = [];
    expect(
      sameJsonValue(
        [
          {
            toJSON(key: string) {
              arrKeys.push(key);
              return 7;
            },
          },
        ],
        [7],
      ),
    ).toBe(true);
    expect(arrKeys).toEqual(["0"]);

    // toJSON returning undefined is omitted in objects and null in arrays.
    const drop = { toJSON: () => undefined };
    expect(sameJsonValue({ a: 1, b: drop }, { a: 1 })).toBe(true);
    expect(sameJsonValue([drop], [null])).toBe(true);
  });

  test("rejects BigInt values like JSON.stringify", () => {
    expect(() => sameJsonValue(1n, 1n)).toThrow(TypeError);
    expect(() => sameJsonValue({ a: 1n }, { a: 1 })).toThrow(TypeError);
    expect(() => sameJsonValue({ a: 1 }, { a: 1, b: 1n })).toThrow(TypeError);
    expect(() => sameJsonValue([1n], [1])).toThrow(TypeError);
  });

  test("agrees with canonical JSON.stringify across diverse nested shapes", () => {
    const canonical = (v: unknown): unknown => {
      if (v === null || typeof v !== "object") return v;
      if (Array.isArray(v)) return v.map(canonical);
      const out: Record<string, unknown> = {};
      for (const key of Object.keys(v as Record<string, unknown>).sort()) {
        out[key] = canonical((v as Record<string, unknown>)[key]);
      }
      return out;
    };
    const samples: unknown[] = [
      null,
      true,
      false,
      0,
      -0,
      1,
      Number.NaN,
      Number.POSITIVE_INFINITY,
      "",
      "hello",
      [],
      [1, null, undefined, Number.NaN],
      [1, "a", { x: 1, y: undefined }],
      {},
      { a: 1, b: undefined },
      { a: 1 },
      { b: [1, 2], a: { k: "v" } },
      { a: { k: "v" }, b: [1, 2] },
      { a: { k: "w" }, b: [1, 2] },
    ];
    for (const a of samples) {
      for (const b of samples) {
        const expected = JSON.stringify(canonical(a)) === JSON.stringify(canonical(b));
        expect(sameJsonValue(a, b)).toBe(expected);
      }
    }
  });
});

describe("sameJsonObjectExcept", () => {
  test("ignores skipped key and matches remaining JSON fields", () => {
    expect(
      sameJsonObjectExcept(
        { id: "s1", tokens: 10, updatedAt: 1 },
        { id: "s1", tokens: 10, updatedAt: 99 },
        "updatedAt",
      ),
    ).toBe(true);
    expect(
      sameJsonObjectExcept({ id: "s1", tokens: 10, updatedAt: 1 }, { id: "s1", tokens: 11, updatedAt: 1 }, "updatedAt"),
    ).toBe(false);
    expect(
      sameJsonObjectExcept({ id: "s1", members: [1] }, { id: "s1", members: [1, 2, 3], extra: undefined }, "members"),
    ).toBe(true);
    expect(sameJsonObjectExcept(null, null, "updatedAt")).toBe(false);
    expect(sameJsonObjectExcept({ id: "s1" }, null, "updatedAt")).toBe(false);
    expect(
      sameJsonObjectExcept(Object.defineProperty({ id: "s1" }, "x", { value: 1 }), { id: "s1", x: 2 }, "updatedAt"),
    ).toBe(false);
    expect(
      sameJsonObjectExcept({ id: "s1", x: 1 }, Object.defineProperty({ id: "s1" }, "x", { value: 1 }), "updatedAt"),
    ).toBe(false);
  });
});

describe("sameQuickActions", () => {
  test("compares quick action lists by id and mode in order", () => {
    expect(sameQuickActions(QUICK_ACTION_DEFAULTS, QUICK_ACTION_DEFAULTS)).toBe(true);
    expect(
      sameQuickActions(
        QUICK_ACTION_DEFAULTS.map((a) => ({ ...a })),
        QUICK_ACTION_DEFAULTS,
      ),
    ).toBe(true);
    expect(
      sameQuickActions(
        QUICK_ACTION_DEFAULTS.map((a, i) => (i === 0 ? { ...a, mode: "open" as const } : a)),
        QUICK_ACTION_DEFAULTS,
      ),
    ).toBe(false);
    expect(sameQuickActions(QUICK_ACTION_DEFAULTS.slice(1), QUICK_ACTION_DEFAULTS)).toBe(false);
  });
});
