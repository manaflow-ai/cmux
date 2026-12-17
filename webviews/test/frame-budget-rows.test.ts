import { expect, test } from "bun:test";
import { rowsMoved } from "../src/agent-session/acpmux/conversation/frameBudget";

test("a streaming tail pokes the frame budget without reading older rows", () => {
  const rows = Array.from({ length: 10_000 }, (_, i) => ({ id: String(i), version: 1 }));
  const next = rows.slice();
  next[9999] = { id: "9999", version: 2 };
  let reads = 0;
  const tracked = new Proxy(rows, {
    get(target, key, receiver) {
      if (key !== "length") reads++;
      return Reflect.get(target, key, receiver);
    },
  });
  expect(rowsMoved(tracked, next)).toBe(true);
  expect(reads).toBe(1);
});

test("a quiet tail still checks earlier edits and ignores equivalent replacements", () => {
  const a = { id: "a", version: 1 };
  const b = { id: "b", version: 1 };
  expect(rowsMoved([], [])).toBe(false);
  expect(rowsMoved([a], [])).toBe(true);
  expect(rowsMoved([a], [b])).toBe(true);
  expect(rowsMoved([a, b], [{ ...a }, { ...b }])).toBe(false);
  expect(rowsMoved([a, b], [{ ...a, version: 2 }, b])).toBe(true);
  expect(rowsMoved([a, b, a], [a, a, a])).toBe(true);
});
