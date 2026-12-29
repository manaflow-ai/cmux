import { expect, test } from "bun:test";
import { createSessionInfoStore, DEFAULT_SECTIONS } from "./sessionInfoState";

const memoryStorage = (): Storage => {
  const values = new Map<string, string>();
  return {
    getItem: (key) => values.get(key) ?? null,
    setItem: (key, value) => void values.set(key, value),
  } as unknown as Storage;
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
