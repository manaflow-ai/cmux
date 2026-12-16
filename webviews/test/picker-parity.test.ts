// l10n-allow-file: test fixtures.
// Picker parity, the page half: the catalog acpmux serves for a harness (its `_acpmux/models` row,
// the shape the daemon half in acpmux's `model_probe_parity_tests.rs` checks it serves) reaches the
// model picker whole. Every model the harness listed is a picker row, every reasoning level it
// advertised for that model is offered and nothing else, a model with one level or none draws no
// Reasoning column, and Speed shows where the harness offers it (the person, 2026-12-14: "all of the
// models and all of the reasoning that is supposed to show up does in fact show up").
//
// The fixtures (`test/fixtures/picker-parity/<harness>.json`) are real harness answers captured on a
// signed-in Mac; `expected` is what the harness advertised, never what cmux showed.
import { expect, test } from "bun:test";
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { mergeModelCatalog } from "../src/agent-session/acpmux/modelCatalog";
import { buildPickerCatalog, orderedEfforts } from "../src/agent-session/acpmux/modelCatalogData";
import { BUNDLED_MODEL_CATALOG } from "../src/agent-session/acpmux/bundledModelCatalog";
import { reasoningChoices } from "../src/agent-session/acpmux/composerPickerModel";
import { translate } from "../src/agent-session/acpmux/i18n";

type Expected = { id: string; name: string; levels: string[]; speed?: true; selectRefused?: true };
type Fixture = { harness: string; family: string; captured: string; expected: Expected[] };

const dir = join(import.meta.dir, "fixtures", "picker-parity");
const fixtures: Fixture[] = readdirSync(dir)
  .filter((file) => file.endsWith(".json"))
  .sort()
  .map((file) => JSON.parse(readFileSync(join(dir, file), "utf8")) as Fixture);

/** The levels the picker can offer: what a harness lists, less its default sentinel and switches. */
const NOT_LEVELS = new Set(["default", "ultracode", "ultrathink"]);

/** `<base>-<level>` where the harness also lists `base` with that level: Antigravity's one id per
 *  level (`claude-opus-5-5-low`) beside the model its option offers, which acpmux serves once with
 *  the level among its efforts (`model_catalog::variant_efforts`). */
function foldedVariant(id: string, expected: Expected[]): { base: string; level: string } | undefined {
  const cut = id.lastIndexOf("-");
  if (cut < 0) return undefined;
  const base = id.slice(0, cut);
  const level = id.slice(cut + 1);
  return expected.find((entry) => entry.id === base)?.levels.includes(level) ? { base, level } : undefined;
}

function gaps(fixture: Fixture): string[] {
  const { harness, family } = fixture;
  const served = fixture.expected.filter((entry) => !foldedVariant(entry.id, fixture.expected));
  const acpmux = mergeModelCatalog(
    { harnesses: [{ id: harness, name: harness, family, kind: "acp" }] },
    {
      harnesses: [
        {
          harness,
          models: served.map(({ id, name, levels, speed }) => ({
            id,
            name,
            efforts: levels,
            ...(speed ? { fast: true } : {}),
          })),
        },
      ],
    },
  );
  const picker = buildPickerCatalog({ catalog: BUNDLED_MODEL_CATALOG, acpmux });
  const row = picker.harnesses.find((entry) => entry.acpmuxHarness === harness);
  if (!row) return fixture.expected.length ? [`${harness}: no picker tab`] : [];
  const found: string[] = [];
  for (const want of fixture.expected) {
    const variant = foldedVariant(want.id, fixture.expected);
    const model = row.models.find((entry) => entry.id === (variant?.base ?? want.id));
    if (variant) {
      if (!model?.efforts.includes(variant.level))
        found.push(`${harness}: ${want.id} folds into ${variant.base}, whose row offers no ${variant.level}`);
      continue;
    }
    if (!model) {
      found.push(`${harness}: ${want.id} is not a picker row`);
      continue;
    }
    const levels = want.levels.filter((level) => !NOT_LEVELS.has(level));
    const offered = reasoningChoices(
      model.efforts.map((value) => ({ value })),
      { efforts: model.efforts, ...(model.defaultEffort ? { defaultEffort: model.defaultEffort } : {}) },
      (key) => translate(key),
    ).map((choice) => choice.id);
    const column = offered.length > 1 ? offered : [];
    const wanted = levels.length > 1 ? orderedEfforts(levels) : [];
    if (JSON.stringify(column) !== JSON.stringify(wanted))
      found.push(`${harness}: ${want.id} offers ${JSON.stringify(column)}, advertised ${JSON.stringify(wanted)}`);
    if (want.speed && !model.fast) found.push(`${harness}: ${want.id} has Speed, the picker offers none`);
  }
  return found;
}

test("parity fixtures exist and carry what each harness advertised", () => {
  expect(fixtures.length).toBeGreaterThan(0);
  for (const fixture of fixtures) {
    expect(typeof fixture.harness).toBe("string");
    expect(Array.isArray(fixture.expected)).toBe(true);
    expect(JSON.stringify(fixture)).not.toMatch(/[\w.+-]+@[\w-]+\.[\w.]+/);
  }
});

for (const fixture of fixtures)
  test(`${fixture.harness}: every captured model and level reaches the picker`, () => {
    expect(gaps(fixture)).toEqual([]);
  });
