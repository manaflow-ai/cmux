// l10n-allow-file: test fixtures.
// The transcript's words for a turn's shapes (a run's line, "Worked for", a thought's line, a call's
// time) are read from one fixture the iPhone reads too (cmux-next-ios CmuxMobileKit
// TranscriptParityTests), so the phone cannot drift from the Mac's words.
import { expect, test } from "bun:test";
import { fileURLToPath } from "node:url";
import shared from "../../../../../cmux-tui/crates/acpmux-book/src/translate/fixtures/transcript-words-cases.json";
import { readCatalog } from "../../../../scripts/pages/catalog.mjs";
import { toolFiles } from "../diff";
import type { Translate } from "../i18n";
import type { AcpmuxActivity, AcpmuxRow } from "../model";
import { thoughtHead } from "./thoughtRowModel";
import { toolDuration, toolGroupKind, toolGroupLabel, toolGroups } from "./toolGroups";
import { formatDuration, turnTimeKey } from "./turns";

type Tool = NonNullable<AcpmuxActivity["tool"]>;
type Unit = { stringUnit: { value: string } };
const catalog = readCatalog(fileURLToPath(new URL("../Localizable.xcstrings.d", import.meta.url))) as {
  strings: Record<string, { localizations: { en: Unit | { variations: { plural: Record<string, Unit> } } } }>;
};
const english = new Intl.PluralRules("en");
const t = ((key: string, values?: Record<string, string | number>) => {
  const en = catalog.strings[key]!.localizations.en;
  const unit = "variations" in en ? en.variations.plural[english.select(Number(values?.n ?? 0))]! : en;
  return unit.stringUnit.value.replace(/\{(\w+)\}/g, (_, name: string) => String(values?.[name]));
}) as Translate;

const calls = shared.calls as Record<string, { tool: Omit<Tool, "id"> }>;
const item = (name: string, at: number): AcpmuxActivity => ({
  kind: "tool",
  text: calls[name]!.tool.title,
  tool: { id: `${name}-${at}`, ...calls[name]!.tool } as Tool,
});

test("a run's line reads as the shared cases say", () => {
  for (const run of shared.runs) {
    const items = run.entries.map(item);
    const groups = toolGroups(items);
    expect(groups.length, run.name).toBe(1);
    const group = groups[0]!;
    expect(group.type, run.name).toBe("group");
    if (group.type !== "group") continue;
    expect(group.kind, run.name).toBe(run.kind as typeof group.kind);
    expect(toolGroupKind(items[0]!.tool!), run.name).toBe(run.kind as typeof group.kind);
    const files = toolFiles(items.map((entry) => entry.tool!)).map((file) => file.path);
    expect(toolGroupLabel(t, group.kind, group.items, files), run.name).toBe(run.label);
  }
});

test("a finished turn's Worked for line reads as the shared cases say", () => {
  for (const worked of shared.worked) {
    const key = turnTimeKey({ status: worked.status } as AcpmuxRow);
    expect(t(key, { time: formatDuration(worked.ms) })).toBe(worked.label);
  }
});

test("a closed thought's line is its first line, as the shared cases say", () => {
  for (const thought of shared.thoughts) expect(thoughtHead(thought.text).line).toBe(thought.line);
});

test("a finished call's time reads as the shared cases say", () => {
  for (const duration of shared.durations) {
    const tool = { id: "d", title: "x", kind: "execute", status: "completed", startedAt: 1000, endedAt: 1000 + duration.ms } as Tool;
    expect(toolDuration(t, tool)).toBe(duration.label);
  }
});
