import { describe, expect, test } from "bun:test";
import { BUNDLED_MODEL_CATALOG } from "../src/agent-session/acpmux/bundledModelCatalog";
import {
  retryModelSections,
  uniqueRetryModels,
  type RetryModel,
} from "../src/agent-session/acpmux/conversation/retryModelSections";
import { mergeModelCatalog } from "../src/agent-session/acpmux/modelCatalog";
import { buildPickerCatalog, type ModelCatalog } from "../src/agent-session/acpmux/modelCatalogData";
import { compareVersions, newestFirst, newestFirstInPlaces, versionKey } from "../src/agent-session/acpmux/modelRank";
import { curatedSections, modelSections, type CuratedModel } from "../src/agent-session/acpmux/modelSections";
import { olderInMenu, relevantModelSections } from "../src/agent-session/acpmux/relevantModels";

function makePrng(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (Math.imul(state, 1664525) + 1013904223) >>> 0;
    return state / 0x100000000;
  };
}

describe("perf-wave35: buildPickerCatalog parity & edge cases", () => {
  test("preserves multi-family order, alias folding, menuModels 3-tier resolution, user overrides, and uncatalogued kin profiles", () => {
    const customCatalog: ModelCatalog = {
      schemaVersion: 1,
      generatedAt: "2026-12-20T00:00:00Z",
      source: "snapshot",
      providers: {
        anthropic: { name: "Anthropic" },
        openai: { name: "OpenAI" },
      },
      models: {
        "opencode/a": { name: "OpenCode A" },
        "opencode-go/b": { name: "OpenCode Go B" },
        "opencode/c": { name: "OpenCode C" },
        "opencode-go/deprecated": { name: "Old", status: "deprecated" },
      },
      harnesses: [
        {
          id: "claude",
          name: "Claude Code",
          brand: "claude",
          families: ["claude", "claude-alt", "claude"],
          modelSource: "catalog",
          models: [
            {
              id: "claude-opus-5-5",
              name: "Claude Opus 5.5",
              shortName: "Opus 5.5",
              aliases: ["opus"],
              contextWindow: 1_000_000,
              efforts: ["low", "medium", "high"],
            },
            {
              id: "claude-sonnet-5-5",
              name: "Claude Sonnet 5.5",
              shortName: "Sonnet 5.5",
              aliases: ["sonnet"],
              contextWindow: 200_000,
            },
            {
              id: "claude-fable-5-2",
              name: "Claude Fable 5.2",
              shortName: "Fable 5.2",
              contextWindow: 1_000_000,
              efforts: ["high"],
            },
          ],
        },
        {
          id: "opencode",
          name: "OpenCode",
          brand: "opencode",
          families: ["opencode"],
          modelSource: "probe",
          models: [],
        },
      ],
    };

    const acpmux = mergeModelCatalog(
      {
        harnesses: [
          { id: "claude-alt-1", family: "claude-alt" },
          { id: "claude", family: "claude", kind: "claude-stdio" },
          { id: "claude-sr2", family: "claude" },
        ],
      },
      {
        harnesses: [
          {
            harness: "claude",
            topModels: ["opus", "claude-fable-5-2[1m]", "sonnet"],
            models: [
              { id: "opus", name: "Opus 5.5" },
              { id: "claude-fable-5-2[1m]", name: "Fable 5.2 (1M)" },
              { id: "sonnet", name: "Sonnet 5.5" },
            ],
          },
          {
            harness: "claude-sr2",
            topModels: ["opus"],
            models: [
              { id: "opus", name: "Opus 5.5" },
              { id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5" },
            ],
          },
        ],
      },
    );

    const built = buildPickerCatalog({
      catalog: customCatalog,
      user: {
        overrides: {
          "claude/sonnet": { hidden: true },
          "*/claude-opus-5-5": { fast: true },
        },
      },
      acpmux,
      session: {
        harness: "claude",
        model: "claude-opus-5-5",
        configOptions: [
          {
            id: "model",
            category: "model",
            currentValue: "claude-opus-5-5",
            options: [
              { value: "opus", name: "Opus 5.5" },
              { value: "extra-session-model", name: "Extra Model" },
            ],
          },
        ],
      },
    });

    const claude = built.harnesses.find((h) => h.id === "claude")!;
    expect(claude).toBeDefined();
    // Running pinned release keeps its own id, alias folds into it, hidden alias hides sonnet release,
    // and extra session model is appended cleanly.
    expect(claude.models.map((m) => m.id)).toEqual(["claude-opus-5-5", "claude-fable-5-2[1m]"]);
    expect(claude.models.map((m) => m.id)).not.toContain("claude-sonnet-5-5");
    expect(claude.models.find((m) => m.id === "claude-opus-5-5")?.fast).toBe(true);
    // menuModels resolves "opus" -> running "claude-opus-5-5" and "claude-fable-5-2[1m]" -> folded 1M release
    expect(claude.topModels).toEqual(["claude-opus-5-5", "claude-fable-5-2[1m]"]);
    expect(claude.models.find((m) => m.id === "claude-fable-5-2[1m]")?.release).toBe("claude-fable-5-2");

    // Uninstalled opencode feedModels preserves catalog.models insertion order across providers and skips deprecated
    const opencode = built.harnesses.find((h) => h.id === "opencode")!;
    expect(opencode.models.map((m) => m.id)).toEqual(["opencode/a", "opencode-go/b", "opencode/c"]);
  });

  test("handles full BUNDLED_MODEL_CATALOG with large probe & session option lists deterministically", () => {
    const probes = Array.from({ length: 120 }, (_, i) => ({
      id: `openrouter/org-${i % 10}/m-${i}`,
      name: `Org ${i % 10} Model ${i}`,
      contextWindow: i % 4 === 0 ? 1_000_000 : 128_000,
    }));
    const acpmux = mergeModelCatalog(
      { harnesses: [{ id: "openrouter", family: "openrouter" }] },
      { harnesses: [{ harness: "openrouter", topModels: probes.slice(0, 30).map((p) => p.id), models: probes }] },
    );
    const first = buildPickerCatalog({
      catalog: BUNDLED_MODEL_CATALOG,
      acpmux,
      session: {
        harness: "openrouter",
        model: probes[5]!.id,
        configOptions: [
          {
            id: "model",
            category: "model",
            currentValue: probes[5]!.id,
            options: probes.map((p) => ({ value: p.id, name: p.name })),
          },
        ],
      },
    });
    const second = buildPickerCatalog({
      catalog: BUNDLED_MODEL_CATALOG,
      acpmux,
      session: {
        harness: "openrouter",
        model: probes[5]!.id,
        configOptions: [
          {
            id: "model",
            category: "model",
            currentValue: probes[5]!.id,
            options: probes.map((p) => ({ value: p.id, name: p.name })),
          },
        ],
      },
    });
    expect(first).toEqual(second);
    const or = first.harnesses.find((h) => h.id === "openrouter")!;
    expect(or.models.length).toBe(120);
    expect(or.topModels?.length).toBe(120);
  });

  test("clears codexUpdateVersion and unavailable cleanly when the active model appears in both options and current", () => {
    const customCatalog: ModelCatalog = {
      schemaVersion: 1,
      generatedAt: "2026-12-20T00:00:00Z",
      source: "snapshot",
      providers: { openai: { name: "OpenAI" } },
      models: {},
      harnesses: [
        {
          id: "codex",
          name: "Codex",
          brand: "codex",
          families: ["codex"],
          modelSource: "catalog",
          models: [{ id: "gpt-6", name: "GPT 6", shortName: "GPT 6", efforts: ["high"] }],
        },
      ],
    };
    const acpmux = mergeModelCatalog(
      { harnesses: [{ id: "codex", family: "codex" }] },
      {
        harnesses: [
          {
            harness: "codex",
            models: [{ id: "gpt-6", name: "GPT 6", unavailable: "Update Codex", codexUpdateVersion: "2.0" }],
          },
        ],
      },
    );
    const built = buildPickerCatalog({
      catalog: customCatalog,
      acpmux,
      session: {
        harness: "codex",
        model: "gpt-6",
        configOptions: [
          {
            id: "model",
            category: "model",
            currentValue: "gpt-6",
            options: [{ value: "gpt-6", name: "GPT 6" }],
          },
        ],
      },
    });
    const codex = built.harnesses.find((h) => h.id === "codex")!;
    expect(Object.hasOwn(codex.models, "-1")).toBe(false);
    const row = codex.models.find((m) => m.id === "gpt-6")!;
    expect(row.codexUpdateVersion).toBeUndefined();
    expect(row.unavailable).toBeUndefined();
  });
});

describe("perf-wave35: newestFirstInPlaces differential parity", () => {
  function biggerVersionRef(a: readonly number[], b: readonly number[]): boolean {
    for (let index = 0; index < Math.max(a.length, b.length); index += 1) {
      const difference = (a[index] ?? -1) - (b[index] ?? -1);
      if (difference !== 0) return difference > 0;
    }
    return false;
  }

  function referenceNewestFirstInPlaces<T>(
    shown: readonly T[],
    more: readonly T[],
    nameOf: (row: T) => string,
    options: { fixed?: (row: T) => boolean; keep?: (row: T) => boolean } = {},
  ): { shown: T[]; more: T[] } {
    const fixed = (row: T) => options.fixed?.(row) ?? false;
    const top = [...newestFirst(shown, nameOf, undefined, fixed)];
    let rest = [...newestFirst(more, nameOf, undefined, fixed)];
    const detail = (row: T) => nameOf(row).split(" · ")[1] ?? "";
    let moved = false;
    for (let at = 0; at < top.length; at += 1) {
      const row = top[at]!;
      const key = versionKey(nameOf(row));
      if (fixed(row) || key.version.length === 0) continue;
      let best = -1;
      rest.forEach((candidate, index) => {
        const other = versionKey(nameOf(candidate));
        if (fixed(candidate) || other.line !== key.line || detail(candidate) !== detail(row)) return;
        if (!biggerVersionRef(other.version, key.version)) return;
        if (best < 0 || compareVersions(other, versionKey(nameOf(rest[best]!))) < 0) best = index;
      });
      if (best < 0) continue;
      top[at] = rest[best]!;
      moved = true;
      if (options.keep?.(row)) {
        rest.splice(best, 1);
        top.splice(at + 1, 0, row);
        at += 1;
      } else rest[best] = row;
    }
    if (moved) rest = [...newestFirst(rest, nameOf, undefined, fixed)];
    return { shown: top, more: rest };
  }

  test("matches reference across 200 randomized cases with fixed, keep, ties, and multi-segment details", () => {
    const rand = makePrng(35001);
    const families = ["Opus", "Sonnet", "Haiku", "GPT", "Gemini", "Default"];
    const details = ["", " · 1M context", " · 1M context · fast", " · fast"];
    for (let trial = 0; trial < 200; trial += 1) {
      const makeRow = (id: number) => {
        const fam = families[Math.floor(rand() * families.length)]!;
        const ver =
          fam === "Default" || rand() < 0.15 ? "" : ` ${1 + Math.floor(rand() * 6)}.${Math.floor(rand() * 12)}`;
        const det = details[Math.floor(rand() * details.length)]!;
        return {
          id: `r-${id}`,
          name: `${fam}${ver}${det}`,
          fixed: rand() < 0.15,
          keep: rand() < 0.2,
        };
      };
      const shownCount = Math.floor(rand() * 16);
      const moreCount = Math.floor(rand() * 30);
      const shown = Array.from({ length: shownCount }, (_, i) => makeRow(i));
      const more = Array.from({ length: moreCount }, (_, i) => makeRow(100 + i));
      const opts = {
        fixed: (r: { fixed: boolean }) => r.fixed,
        keep: (r: { keep: boolean }) => r.keep,
      };
      const got = newestFirstInPlaces(shown, more, (r) => r.name, opts);
      const expected = referenceNewestFirstInPlaces(shown, more, (r) => r.name, opts);
      expect(got.shown.map((r) => r.id)).toEqual(expected.shown.map((r) => r.id));
      expect(got.more.map((r) => r.id)).toEqual(expected.more.map((r) => r.id));
    }
  });
});

describe("perf-wave35: curatedSections differential parity", () => {
  function referenceCuratedSections<T extends CuratedModel>(
    sections: { latest: T[]; older: T[] },
    top: readonly string[] | undefined,
  ): { latest: T[]; older: T[] } {
    if (!top) return sections;
    const all = [...sections.latest, ...sections.older];
    const latest: T[] = [];
    for (const id of top) {
      const model = all.find((choice) => choice.id === id || choice.release === id);
      if (!model) continue;
      const variants = all.filter(
        (choice) => choice !== model && (choice.id.startsWith(`${id}[`) || choice.name.startsWith(`${model.name} · `)),
      );
      for (const choice of [model, ...variants]) if (!latest.includes(choice)) latest.push(choice);
    }
    if (latest.length === 0) return sections;
    const folded = olderInMenu(latest);
    const shown = latest.filter((choice) => !folded.has(choice));
    return { latest: shown, older: all.filter((choice) => !shown.includes(choice)) };
  }

  test("matches reference across 200 randomized cases with bracket/dot variants and release aliases", () => {
    const rand = makePrng(35002);
    const families = ["Opus", "Sonnet", "Fable", "Codex"];
    for (let trial = 0; trial < 200; trial += 1) {
      const n = Math.floor(rand() * 30);
      const models: CuratedModel[] = [];
      for (let i = 0; i < n; i += 1) {
        const fam = families[Math.floor(rand() * families.length)]!;
        const baseId = `${fam.toLowerCase()}-${i % 8}`;
        const suffixRoll = rand();
        const id = suffixRoll < 0.2 ? `${baseId}[1m]` : suffixRoll < 0.3 ? `${baseId}[1m][fast]` : `${baseId}-${i}`;
        const baseName = `${fam} ${4 + (i % 3)}.${i % 5}`;
        const nameRoll = rand();
        const name = nameRoll < 0.2 ? `${baseName} · 1M` : nameRoll < 0.3 ? `${baseName} · 1M · fast` : baseName;
        models.push({
          id,
          name,
          release: rand() < 0.25 ? baseId : undefined,
          family: fam.toLowerCase(),
        });
      }
      const secs = modelSections(models, "claude");
      const topCount = Math.floor(rand() * 12);
      const top =
        rand() < 0.05
          ? undefined
          : Array.from({ length: topCount }, () => {
              if (n === 0 || rand() < 0.15) return "missing-id";
              const pick = models[Math.floor(rand() * n)]!;
              return rand() < 0.4 && pick.release ? pick.release : pick.id.split("[")[0]!;
            });
      const got = curatedSections(secs, top);
      const expected = referenceCuratedSections(secs, top);
      expect(got.latest).toEqual(expected.latest);
      expect(got.older).toEqual(expected.older);
    }
  });
});

describe("perf-wave35: retryModelSections & uniqueRetryModels differential parity", () => {
  const nameKeyRef = (name: string) =>
    name
      .replace(/^claude\s+/i, "")
      .replace(/\s+/g, " ")
      .trim()
      .toLowerCase();
  const sameModelRef = (a: RetryModel, b: RetryModel) =>
    a.id === b.id || (a.release ?? a.id) === (b.release ?? b.id) || nameKeyRef(a.name) === nameKeyRef(b.name);

  function referenceUniqueRetryModels(models: readonly RetryModel[], current: string | undefined): RetryModel[] {
    const kept: RetryModel[] = [];
    for (const model of models) {
      const index = kept.findIndex((other) => sameModelRef(other, model));
      if (index < 0) kept.push(model);
      else if (model.id === current && kept[index]!.id !== current) kept[index] = model;
    }
    return kept;
  }

  function referenceRetryModelSections(
    models: readonly RetryModel[],
    current: string | undefined,
    top?: readonly string[],
  ) {
    const isCurrent = (model: RetryModel) =>
      typeof current === "string" && current.length > 0 && (model.id === current || model.release === current);
    const available = models.filter((model) => isCurrent(model) || !model.unavailable);
    const unique = referenceUniqueRetryModels(available, current);
    const candidates = unique.map((model) =>
      isCurrent(model) && model.unavailable ? { ...model, unavailable: undefined } : model,
    );
    const mappedTop = top?.flatMap((id) => {
      const reported = available.find((model) => model.id === id || model.release === id);
      const kept = reported && unique.find((model) => sameModelRef(model, reported));
      return kept ? [kept.id] : [];
    });
    const { shown, more } = relevantModelSections(candidates, mappedTop, current);
    const original = new Map(unique.map((model) => [model.id, model]));
    return {
      latest: shown.map((model) => original.get(model.id) ?? model),
      more: more.map((model) => original.get(model.id) ?? model),
    };
  }

  test("matches reference across 300 randomized cases with current replacements, aliases, normalized names, and unavailable rows", () => {
    const rand = makePrng(35003);
    const ids = ["opus", "claude-opus-5-5", "sonnet", "claude-sonnet-5-5", "haiku", "m-a", "m-b", "m-c"];
    const names = [
      "Claude Opus 5.5",
      "Opus 5.5",
      "  opus  5.5 ",
      "Sonnet 5.5",
      "Claude Sonnet 5.5",
      "Haiku 5.5",
      "Model A",
      "Model B",
    ];
    for (let trial = 0; trial < 300; trial += 1) {
      const n = Math.floor(rand() * 20);
      const models: RetryModel[] = Array.from({ length: n }, () => ({
        id: ids[Math.floor(rand() * ids.length)]!,
        name: names[Math.floor(rand() * names.length)]!,
        release: rand() < 0.45 ? ids[Math.floor(rand() * ids.length)]! : undefined,
        family: rand() < 0.5 ? "opus" : "sonnet",
        unavailable: rand() < 0.2 ? "offline" : undefined,
      }));
      const current = rand() < 0.2 ? undefined : ids[Math.floor(rand() * ids.length)]!;
      const top =
        rand() < 0.2
          ? undefined
          : Array.from({ length: Math.floor(rand() * 10) }, () => ids[Math.floor(rand() * ids.length)]!);

      expect(uniqueRetryModels(models, current)).toEqual(referenceUniqueRetryModels(models, current));
      expect(retryModelSections(models, current, "claude", top)).toEqual(
        referenceRetryModelSections(models, current, top),
      );
    }
  });
});
