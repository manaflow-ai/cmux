/// <reference types="bun" />
// l10n-allow-file: bench output labels, not shipped UI.
//
// Deterministic pure-Bun micro-suite measuring Wave 26A model picker pure-TS hot paths:
//   1. relevant.older_in_menu.cold     olderInMenu() across unique multi-harness catalogs
//   2. relevant.older_in_menu.warm     olderInMenu() on settled multi-harness catalog
//   3. relevant.sections_top           relevantModelSections() with curated top list over 400 models
//   4. relevant.sections_fallback      relevantModelSections() without top list over 843 models
//   5. variants.group_843              groupVariants() across all 843 production snapshot models + duplicates
//   6. variants.provider_of            providerOf() + providerName() across 843 models
//   7. taxonomy.classify_version       classify() + versionOf() across 843 models
//   8. taxonomy.default_model          defaultModel() across 200 models x 40 recents (miss -> newest)
//   9. quick_menu.search_groups        searchGroups() + twinRows() across 450 search matches
//  10. quick_menu.size_names_tabs      menuSizeNames() + familyTabs() + leadRoute() across 14 families
//  11. catalog.build_picker.cold       buildPickerCatalog() on fresh ModelCatalog clone (843 models)
//  12. catalog.build_picker.warm       buildPickerCatalog() on settled ModelCatalog ref (snapshot update)
//  13. catalog.apply_user_empty        applyUserLayer() with empty user config {}
//  14. catalog.efforts_order           advertisedEfforts() + orderedEfforts() across 1,000 lists
//
// Run on the CI fleet:
//   cd webviews && cmux-ci test -- "bun bench/model-picker-hotpaths.bench.ts"
// Or pass a source root for exact before/after A/B on the same host:
//   bun bench/model-picker-hotpaths.bench.ts [SRC_ROOT]

import { resolve } from "node:path";
import snapshotJson from "../../web/data/model-catalog/snapshot.json";
import type { ModelCatalog, ModelInfo } from "../src/agent-session/acpmux/modelCatalogData";
import type { QuickFamily } from "../src/agent-session/acpmux/quickModelMenuModel";

const srcRoot = resolve(process.argv[2] ?? `${import.meta.dir}/../src`);
const relevantMod = await import(`${srcRoot}/agent-session/acpmux/relevantModels.ts`);
const variantsMod = await import(`${srcRoot}/agent-session/acpmux/modelVariants.ts`);
const taxonomyMod = await import(`${srcRoot}/agent-session/acpmux/modelTaxonomy.ts`);
const quickMenuMod = await import(`${srcRoot}/agent-session/acpmux/quickModelMenuModel.ts`);
const catalogMod = await import(`${srcRoot}/agent-session/acpmux/modelCatalogData.ts`);

const { olderInMenu, relevantModelSections } = relevantMod;
const { groupVariants, providerName, providerOf } = variantsMod;
const { classify, defaultModel, versionOf } = taxonomyMod;
const { familyTabs, leadRoute, menuSizeNames, searchGroups, twinRows } = quickMenuMod;
const { advertisedEfforts, applyUserLayer, buildPickerCatalog, orderedEfforts, readModelCatalog } = catalogMod;

function hashStr(h: number, s: string | undefined): number {
  if (!s) return h;
  let acc = h;
  for (let i = 0; i < s.length; i += 1) {
    acc = Math.imul(acc ^ s.charCodeAt(i), 16777619) >>> 0;
  }
  return acc;
}

function hashNum(h: number, n: number | undefined): number {
  if (n === undefined) return h;
  return Math.imul(h ^ (n | 0), 16777619) >>> 0;
}

function median(values: readonly number[]): number {
  const sorted = [...values].sort((a, b) => a - b);
  const mid = sorted.length >> 1;
  return sorted.length % 2 === 1 ? sorted[mid]! : (sorted[mid - 1]! + sorted[mid]!) / 2;
}

const WARMUP = 3;
const ROUNDS = Number(process.env.ROUNDS ?? 11);
const TOTAL_ROUNDS = WARMUP + ROUNDS;

const baseCatalog: ModelCatalog = readModelCatalog(snapshotJson)!;
const snapshotEntries: Array<[string, ModelInfo]> = Object.entries(baseCatalog.models);

// Dataset for relevantModels
const settledRelModels = snapshotEntries.slice(0, 400).map(([id, info], idx) => ({
  id,
  name: idx % 4 === 0 ? `${info.name} · 1M context` : info.name,
  family: info.family ?? (idx % 3 === 0 ? "General" : undefined),
  unavailable: idx % 19 === 0 ? "update" : undefined,
  offers:
    idx % 5 === 0
      ? [
          { id, release: id },
          { id: `openrouter/${id}`, release: id },
        ]
      : undefined,
}));

const topIds = settledRelModels.filter((_, idx) => idx % 2 === 0).map((m) => m.id);

const allRelModels = snapshotEntries.map(([id, info], idx) => ({
  id,
  name: idx % 5 === 0 ? `${info.name} · 200k` : info.name,
  family: info.family,
}));

function buildColdRelBatch(round: number) {
  return settledRelModels.map((m, idx) => ({
    ...m,
    id: `${m.id}-r${round}-${idx}`,
  }));
}

// Dataset for modelVariants (843 snapshot models + 200 multi-provider duplicates)
const variantModels = [
  ...snapshotEntries.map(([id, info], idx) => ({
    id,
    name: idx % 6 === 0 ? `${info.name} [New]` : info.name,
    ...(idx % 17 === 0 ? { unavailable: "down" } : {}),
  })),
  ...snapshotEntries.slice(0, 200).map(([id, info], idx) => ({
    id: `openrouter/${id}`,
    name: `OpenRouter/${info.name}${idx % 4 === 0 ? " [Fast]" : ""}`,
  })),
];
const variantCurrent = variantModels[15]?.id;

// Dataset for modelTaxonomy
const taxInputs = snapshotEntries.map(([id, info]) => ({ id, name: info.name }));
const taxModels = taxInputs.slice(0, 200).map((m, idx) => {
  const c = classify(m, "Harness");
  return { id: m.id, name: m.name ?? m.id, provider: c.provider, family: c.family, version: versionOf(m), order: idx };
});
const taxRecents = Array.from({ length: 40 }, (_, i) => ({
  harness: "claude",
  model: `nonexistent-recent-${i}`,
}));

// Dataset for quickModelMenuModel
const quickRail: QuickFamily[] = baseCatalog.harnesses.map((h, hIdx) => {
  const models = snapshotEntries.slice(hIdx * 30, hIdx * 30 + 18).map(([id, info], idx) => ({
    id,
    name: info.name,
    family: h.id,
    harness: h.name,
    tag: idx % 4 === 0 ? "New" : undefined,
    provider: id.includes("/") ? id.slice(0, id.indexOf("/")) : undefined,
    match: idx % 3,
    tier: idx % 2,
    rank: hIdx > 8 ? 1 : 0,
    setupNote: hIdx > 8 && idx === 0 ? "Not installed" : undefined,
  }));
  const more = snapshotEntries.slice(hIdx * 30 + 18, hIdx * 30 + 40).map(([id, info]) => ({
    id,
    name: info.name,
    family: h.id,
    harness: h.name,
  }));
  return {
    id: h.id,
    name: h.name,
    models,
    more,
  };
});

const quickFound = quickRail.flatMap((f) => [...f.models, ...f.more.slice(0, 14)]);

// Dataset for modelCatalogData
const acpmuxSample = [
  {
    id: "claude",
    name: "Claude Code",
    family: "claude",
    kind: "claude-stdio",
    topModels: ["opus", "sonnet", "haiku"],
    models: [
      { id: "opus", name: "Claude Opus 4.5", isDefault: true, efforts: ["low", "medium", "high", "max"] },
      { id: "sonnet", name: "Claude Sonnet 4.5", efforts: ["low", "medium", "high"] },
      { id: "haiku", name: "Claude Haiku 4.5" },
    ],
  },
  {
    id: "codex",
    name: "Codex",
    family: "openai",
    topModels: ["gpt-5.4", "gpt-5.4-mini"],
    models: [
      { id: "gpt-5.4", name: "GPT-5.4", declared: true, efforts: ["low", "medium", "high", "xhigh"] },
      { id: "gpt-5.4-mini", name: "GPT-5.4 Mini", declared: true, efforts: ["low", "medium", "high"] },
    ],
  },
  {
    id: "claude-sr2",
    name: "Claude Code (SR2)",
    family: "claude",
    models: [
      { id: "opus", name: "Opus 4.5" },
      { id: "sonnet", name: "Sonnet 4.5" },
    ],
  },
];

const sampleSession = {
  harness: "claude",
  model: "opus",
  configOptions: [
    {
      id: "model",
      category: "model",
      currentValue: "opus",
      options: [
        { value: "opus", name: "Opus 4.5" },
        { value: "sonnet", name: "Sonnet 4.5" },
      ],
    },
    {
      id: "effort",
      category: "thought_level",
      currentValue: "high",
      options: [{ value: "low" }, { value: "medium" }, { value: "high" }, { value: "max" }],
    },
  ],
};

const effortLists: unknown[][] = Array.from({ length: 1000 }, (_, i) =>
  i % 3 === 0
    ? ["high", "low", "medium", "default", "xhigh", "high", "ultracode"]
    : i % 3 === 1
      ? ["thinking", "none", "max", "custom-mode", "off"]
      : ["medium", "low", "high", "minimal"],
);

// Pre-clone catalogs for cold buildPickerCatalog rounds so structuredClone isn't timed
const coldCatalogs = Array.from({ length: TOTAL_ROUNDS }, () => structuredClone(baseCatalog));

type BenchDef = {
  name: string;
  run: (round: number) => number;
};

const benches: BenchDef[] = [
  {
    name: "relevant.older_in_menu.cold",
    run: (round) => {
      const batch = buildColdRelBatch(round);
      const t0 = performance.now();
      const set = olderInMenu(batch, batch[10]!.id);
      void t0;
      let h = hashNum(2166136261, set.size);
      for (const m of set) h = hashStr(h, m.id);
      return h;
    },
  },
  {
    name: "relevant.older_in_menu.warm",
    run: () => {
      let h = 2166136261;
      for (let rep = 0; rep < 10; rep += 1) {
        const set = olderInMenu(settledRelModels, settledRelModels[10]!.id);
        h = hashNum(h, set.size);
      }
      return h;
    },
  },
  {
    name: "relevant.sections_top",
    run: () => {
      let h = 2166136261;
      for (let rep = 0; rep < 5; rep += 1) {
        const res = relevantModelSections(settledRelModels, topIds, settledRelModels[10]!.id);
        h = hashNum(hashNum(h, res.shown.length), res.more.length);
        for (let i = 0; i < res.shown.length; i += 1) h = hashStr(h, res.shown[i]!.id);
      }
      return h;
    },
  },
  {
    name: "relevant.sections_fallback",
    run: () => {
      let h = 2166136261;
      for (let rep = 0; rep < 3; rep += 1) {
        const res = relevantModelSections(allRelModels, undefined);
        h = hashNum(hashNum(h, res.shown.length), res.more.length);
        for (let i = 0; i < res.shown.length; i += 1) h = hashStr(h, res.shown[i]!.id);
      }
      return h;
    },
  },
  {
    name: "variants.group_843",
    run: () => {
      let h = 2166136261;
      for (let rep = 0; rep < 5; rep += 1) {
        const groups = groupVariants(variantModels, variantCurrent);
        h = hashNum(h, groups.length);
        for (let i = 0; i < groups.length; i += 1) {
          const g = groups[i]!;
          h = hashNum(hashStr(h, g.name), g.offers.length);
        }
      }
      return h;
    },
  },
  {
    name: "variants.provider_of",
    run: () => {
      let h = 2166136261;
      for (let rep = 0; rep < 10; rep += 1) {
        for (let i = 0; i < variantModels.length; i += 1) {
          const p = providerOf(variantModels[i]!);
          h = hashStr(hashStr(hashStr(h, p.provider), p.key), p.name);
        }
        h = hashStr(h, providerName("openrouter"));
      }
      return h;
    },
  },
  {
    name: "taxonomy.classify_version",
    run: () => {
      let h = 2166136261;
      for (let rep = 0; rep < 10; rep += 1) {
        for (let i = 0; i < taxInputs.length; i += 1) {
          const m = taxInputs[i]!;
          const c = classify(m, "OpenCode");
          const v = versionOf(m);
          h = hashNum(hashStr(hashStr(h, c.provider), c.family), v.length > 0 ? v[0] : 0);
        }
      }
      return h;
    },
  },
  {
    name: "taxonomy.default_model",
    run: () => {
      let h = 2166136261;
      for (let rep = 0; rep < 100; rep += 1) {
        const best = defaultModel(taxModels, taxRecents, {});
        h = hashStr(h, best?.id);
      }
      return h;
    },
  },
  {
    name: "quick_menu.search_groups",
    run: () => {
      let h = 2166136261;
      for (let rep = 0; rep < 10; rep += 1) {
        const groups = searchGroups(quickFound, quickRail, "claude");
        const twins = twinRows(groups);
        h = hashNum(hashNum(h, groups.length), twins.size);
        for (let i = 0; i < groups.length; i += 1) h = hashNum(hashStr(h, groups[i]!.id), groups[i]!.rows.length);
      }
      return h;
    },
  },
  {
    name: "quick_menu.size_names_tabs",
    run: () => {
      let h = 2166136261;
      for (let rep = 0; rep < 20; rep += 1) {
        const names = menuSizeNames(quickRail);
        const tabs = familyTabs(quickRail);
        h = hashNum(hashNum(h, names.length), tabs.length);
        for (let i = 0; i < tabs.length; i += 1) h = hashStr(h, leadRoute(tabs[i]!, "claude").id);
      }
      return h;
    },
  },
  {
    name: "catalog.build_picker.cold",
    run: (round) => {
      const cat = coldCatalogs[round]!;
      const res = buildPickerCatalog({ catalog: cat, acpmux: acpmuxSample, session: sampleSession, user: {} });
      let h = hashNum(2166136261, res.harnesses.length);
      for (let i = 0; i < res.harnesses.length; i += 1) {
        const hr = res.harnesses[i]!;
        h = hashNum(hashStr(h, hr.id), hr.models.length);
        if (hr.models.length > 0) h = hashStr(h, hr.models[0]!.searchText);
      }
      return h;
    },
  },
  {
    name: "catalog.build_picker.warm",
    run: () => {
      let h = 2166136261;
      for (let rep = 0; rep < 5; rep += 1) {
        const res = buildPickerCatalog({
          catalog: baseCatalog,
          acpmux: acpmuxSample,
          session: sampleSession,
          user: {},
        });
        h = hashNum(h, res.harnesses.length);
        for (let i = 0; i < res.harnesses.length; i += 1) {
          const hr = res.harnesses[i]!;
          h = hashNum(hashStr(h, hr.id), hr.models.length);
          if (hr.models.length > 0) h = hashStr(h, hr.models[0]!.searchText);
        }
      }
      return h;
    },
  },
  {
    name: "catalog.apply_user_empty",
    run: () => {
      let h = 2166136261;
      for (let rep = 0; rep < 200; rep += 1) {
        const layered = applyUserLayer(baseCatalog, {});
        h = hashNum(h, layered.harnesses.length);
      }
      return h;
    },
  },
  {
    name: "catalog.efforts_order",
    run: () => {
      let h = 2166136261;
      for (let i = 0; i < effortLists.length; i += 1) {
        const adv = advertisedEfforts(effortLists[i]!);
        const ord = orderedEfforts(effortLists[i]!);
        h = hashNum(hashNum(h, adv.length), ord.length);
        if (ord.length > 0) h = hashStr(h, ord[0]);
      }
      return h;
    },
  },
];

// For relevant.older_in_menu.cold, prebuild batches outside timing
const coldRelBatches = Array.from({ length: TOTAL_ROUNDS }, (_, r) => buildColdRelBatch(r));
benches[0] = {
  name: "relevant.older_in_menu.cold",
  run: (round) => {
    const batch = coldRelBatches[round]!;
    const set = olderInMenu(batch, batch[10]!.id);
    let h = hashNum(2166136261, set.size);
    for (const m of set) h = hashStr(h, m.id);
    return h;
  },
};

const results: Record<string, { medianMs: number; checksum: number }> = {};

for (const bench of benches) {
  const times: number[] = [];
  let checksum = 0;
  for (let r = 0; r < TOTAL_ROUNDS; r += 1) {
    const t0 = performance.now();
    const h = bench.run(r);
    const dt = performance.now() - t0;
    if (r >= WARMUP) {
      times.push(dt);
      checksum = h;
    }
  }
  results[bench.name] = { medianMs: Number(median(times).toFixed(4)), checksum };
}

console.log(JSON.stringify({ srcRoot, rounds: ROUNDS, results }, null, 2));
