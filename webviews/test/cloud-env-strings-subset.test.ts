import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";
import { LOCALES } from "../scripts/pages/gen-strings.mjs";
import envTable from "../src/pages/cloud/environment/generated/strings.json";
import { L } from "../src/pages/cloud/strings";

const cloudDir = path.resolve(import.meta.dir, "../src/pages/cloud");
const envFiles = [
  "EnvironmentSheet.tsx",
  "EnvironmentFields.tsx",
  "environmentView.ts",
  "environmentModel.ts",
  "environmentStore.ts",
];

test("cloud/environment/generated/strings.json includes every key EnvironmentSheet references in every locale", () => {
  const usedKeys = new Set<string>();
  const keyMap = L as Record<string, string>;
  for (const file of envFiles) {
    const src = readFileSync(path.join(cloudDir, file), "utf8");
    for (const match of src.matchAll(/\bL\.(\w+)\b/g)) {
      const key = keyMap[match[1]];
      expect(key, `${file}: L.${match[1]} must exist in cloud/strings.ts`).toBeDefined();
      usedKeys.add(key);
    }
  }

  expect(usedKeys.size).toBeGreaterThan(50);
  const table = envTable as Record<string, Record<string, string>>;
  for (const locale of LOCALES) {
    const catalog = table[locale];
    expect(catalog, `missing locale ${locale}`).toBeDefined();
    for (const key of usedKeys) {
      expect(typeof catalog[key], `missing ${locale}:${key}`).toBe("string");
    }
  }
  // Ensure the subset stays dramatically smaller than the full 337-key Cloud catalog.
  expect(Object.keys(table.en).length).toBeLessThan(120);
});
