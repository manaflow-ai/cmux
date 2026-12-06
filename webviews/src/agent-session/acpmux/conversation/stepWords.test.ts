// l10n-allow-file: test fixtures.
// The step-words table (CMUX-2262, stepWords.ts): every action's three forms exist in every language
// the pane ships, and an MCP row says the form its calls are in.
import { expect, test } from "bun:test";
import { fileURLToPath } from "node:url";
import { readCatalog } from "../../../../scripts/pages/catalog.mjs";
import type { Translate } from "../i18n";
import { mcpCall, mcpLabel } from "./mcpCalls";
import { STEP_WORDS, stepForm } from "./stepWords";

type Unit = { stringUnit: { value: string } };
const catalog = readCatalog(fileURLToPath(new URL("../Localizable.xcstrings.d", import.meta.url))) as {
  strings: Record<string, { localizations: Record<string, Unit> }>;
};
const t = ((key: string, values?: Record<string, string | number>) =>
  catalog.strings[key]!.localizations.en!.stringUnit.value.replace(/\{(\w+)\}/g, (_, name: string) =>
    String(values?.[name]),
  )) as Translate;

const mcp = (name: string, args: unknown) =>
  mcpCall({ id: name, title: name, kind: "other", status: "completed", inputSummary: JSON.stringify(args) })!;

test("every action has its three forms in every language the done form has", () => {
  for (const [action, forms] of Object.entries(STEP_WORDS)) {
    const languages = Object.keys(catalog.strings[forms.done]!.localizations).sort();
    for (const key of [forms.running, forms.failed]) {
      const entry = catalog.strings[key];
      expect(entry, `${action}: ${key}`).toBeDefined();
      expect(Object.keys(entry!.localizations).sort()).toEqual(languages);
      for (const [language, unit] of Object.entries(entry!.localizations))
        expect(unit.stringUnit.value, `${key} ${language}`).toContain("{target}");
    }
  }
});

test("a row says its step running, done or failed, from the one table", () => {
  const read = mcp("mcp__notes__read_page", { title: "Release plan" });
  const names = new Map<string, string>();
  expect(mcpLabel(t, [read], names, true)).toBe("Reading Release plan");
  expect(mcpLabel(t, [read], names)).toBe("Read Release plan");
  expect(mcpLabel(t, [read], names, false, true)).toBe("Couldn't read Release plan");
  const create = mcp("mcp__linear__create_issue", { title: "Cloud start fails" });
  expect(mcpLabel(t, [create, create], names, false, true)).toBe("Couldn't create Cloud start fails ×2");
  // A message and a call with no known verb keep their own words.
  expect(mcpLabel(t, [mcp("mcp__slack__send_message", { to: "Leo" })], names, true)).toBe("Sent a message to Leo");
  expect(stepForm(true, true)).toBe("running");
  expect(stepForm(false, true)).toBe("failed");
  expect(stepForm(false, false)).toBe("done");
});
