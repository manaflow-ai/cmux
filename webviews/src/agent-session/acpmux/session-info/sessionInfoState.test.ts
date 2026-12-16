import { expect, test } from "bun:test";
import { createSessionInfoStore, DEFAULT_SECTIONS } from "./sessionInfoState";

const memoryStorage = (): Storage => {
  const values = new Map<string, string>();
  return {
    get length() {
      return values.size;
    },
    clear() {
      values.clear();
    },
    getItem(key) {
      return values.get(key) ?? null;
    },
    key(index) {
      return [...values.keys()][index] ?? null;
    },
    removeItem(key) {
      values.delete(key);
    },
    setItem(key, value) {
      values.set(key, value);
    },
  };
};

test("context starts expanded in a fresh Session Info panel", () => {
  expect(DEFAULT_SECTIONS.context).toBe(true);
  expect(createSessionInfoStore(memoryStorage).current().sections.context).toBe(true);
});

test("the expanded context default migrates saved version 5 state", () => {
  const storage = memoryStorage();
  storage.setItem("cmux.agentPane.inspector.sections", JSON.stringify({ context: false, v: 5 }));
  expect(createSessionInfoStore(() => storage).current().sections.context).toBe(true);
});
