import { expect, test } from "bun:test";
import { mergeModelCatalog } from "./modelCatalog";

for (const olderHost of [false, true]) {
  test(`daemon fallback identities stay unverified through the wire join (older host: ${olderHost})`, async () => {
    const { buildPickerCatalog } = await import("./modelCatalogData");
    const { BUNDLED_MODEL_CATALOG } = await import("./bundledModelCatalog");
    const fallback = BUNDLED_MODEL_CATALOG.harnesses.find((harness) => harness.id === "codex")!.models;
    const hostCatalog = structuredClone(BUNDLED_MODEL_CATALOG);
    if (olderHost)
      for (const harness of hostCatalog.harnesses)
        harness.models = harness.models.filter((model) => !["gpt-6.1-terra", "gpt-6.1-luna"].includes(model.id));
    for (const id of ["codex", "codex-sr"]) {
      const join = (topModels?: string[], declared = false, current?: string) => {
        const acpmux = mergeModelCatalog(
          { harnesses: [{ id, family: id }] },
          {
            harnesses: [
              {
                harness: id,
                topModels,
                models: fallback.map((model) => ({ ...model, curated: true, declared })),
              },
            ],
          },
        );
        return buildPickerCatalog({
          catalog: hostCatalog,
          acpmux,
          session: { harness: id, model: current },
        })
          .harnesses.find((harness) => harness.id === id)!
          .models.map((model) => model.id);
      };
      // GPT-6.1 Luna has no feed row (identity-only); Terra joined the feed on 2026-11-19.
      expect(join()).not.toContain("gpt-6.1-luna");
      expect(join(["gpt-6.1-luna"])).toContain("gpt-6.1-luna");
      expect(join(undefined, true)).toContain("gpt-6.1-luna");
      expect(join(undefined, false, "gpt-6.1-luna")).toContain("gpt-6.1-luna");
    }
  });
}

test("model routers are not harness choices, while cmux-prefixed launchers remain available", async () => {
  const { buildPickerCatalog } = await import("./modelCatalogData");
  const { BUNDLED_MODEL_CATALOG } = await import("./bundledModelCatalog");
  const catalog = mergeModelCatalog(
    {
      harnesses: [
        { id: "cmux", name: "Cmux", kind: "cmux-router", family: "codex" },
        { id: "local-router", name: "Local router", kind: "local-coderouter" },
        { id: "cmux-codex", name: "cmux Codex", family: "codex", kind: "acp" },
      ],
    },
    {},
  );
  expect(catalog.filter((entry) => entry.pickable !== false).map((entry) => entry.id)).toEqual(["cmux-codex"]);
  const picker = buildPickerCatalog({ catalog: BUNDLED_MODEL_CATALOG, acpmux: catalog });
  expect(picker.harnesses.filter((entry) => entry.pickable).map((entry) => entry.id)).not.toContain("cmux");
  expect(picker.harnesses.find((entry) => entry.id === "codex")?.acpmuxHarness).toBe("cmux-codex");
});

test("the picker uses only this machine's harness list and ignores peer model probes", () => {
  const catalog = mergeModelCatalog(
    { harnesses: [{ id: "claude", name: "Claude Code" }] },
    {
      harnesses: [
        { harness: "claude", models: [{ id: "local-opus", name: "Opus" }] },
        { harness: "claude", peer: "other-machine", models: [{ id: "remote-opus" }] },
        { harness: "peer-only-codex", peer: "other-machine", models: [{ id: "remote-gpt" }] },
        { harness: "unlisted-profile", models: [{ id: "unlisted-model" }] },
      ],
    },
  );
  expect(catalog.map((entry) => entry.id)).toEqual(["claude"]);
  expect(catalog[0]!.models.map((model) => model.id)).toEqual(["local-opus"]);
});

test("a named local launch profile keeps its own declared models", () => {
  const catalog = mergeModelCatalog(
    { harnesses: [{ id: "claude-internal", family: "claude", models: [{ id: "declared" }] }] },
    { harnesses: [{ harness: "claude-internal", models: [{ id: "probed" }] }] },
  );
  expect(catalog[0]!.models.map((model) => model.id)).toEqual(["declared"]);
});

test("the local harness's reported picker order survives catalog and peer ordering", () => {
  const catalog = mergeModelCatalog(
    { harnesses: [{ id: "claude", name: "Claude Code" }] },
    {
      harnesses: [
        {
          harness: "claude",
          models: [{ id: "fable" }, { id: "opus" }, { id: "old" }],
          topModels: ["opus", "fable"],
        },
        { harness: "claude", peer: "remote", models: [{ id: "remote" }], topModels: ["remote"] },
      ],
    },
  );
  expect(catalog[0]!.topModels).toEqual(["opus", "fable"]);
  expect(catalog[0]!.models.map((model) => model.id)).toEqual(["fable", "opus", "old"]);
});

test("a folded release retains its harness menu position without promoting the running model", async () => {
  const { buildPickerCatalog } = await import("./modelCatalogData");
  const { BUNDLED_MODEL_CATALOG } = await import("./bundledModelCatalog");
  const result = buildPickerCatalog({
    catalog: BUNDLED_MODEL_CATALOG,
    acpmux: [
      {
        id: "claude",
        name: "Claude Code",
        family: "claude",
        topModels: ["opus", "sonnet"],
        models: [
          { id: "opus", name: "Opus 5.5" },
          { id: "sonnet", name: "Sonnet 5.5" },
          { id: "haiku", name: "Haiku 5.5" },
        ],
      },
    ],
    session: { harness: "claude", model: "claude-haiku-5-5" },
  });
  const harness = result.harnesses.find((entry) => entry.id === "claude")!;
  expect(harness.topModels).toEqual(["opus", "sonnet"]);
  expect(harness.topModels).not.toContain("claude-haiku-5-5");
});

test("a reported Prime family keeps its discovered model or one default entry", async () => {
  const { buildPickerCatalog } = await import("./modelCatalogData");
  const { BUNDLED_MODEL_CATALOG } = await import("./bundledModelCatalog");
  const discovered = buildPickerCatalog({
    catalog: BUNDLED_MODEL_CATALOG,
    acpmux: [{ id: "prime-agent", name: "Prime Agent", family: "prime", models: [{ id: "prime/x", name: "Prime X" }] }],
  });
  expect(discovered.harnesses.find((entry) => entry.family === "prime")?.models.map((model) => model.id)).toEqual([
    "prime/x",
  ]);

  const fallback = buildPickerCatalog({
    catalog: BUNDLED_MODEL_CATALOG,
    acpmux: [
      {
        id: "prime-agent",
        name: "Prime Agent",
        family: "prime",
        models: [{ id: "default", name: "default (agent's choice)" }],
      },
    ],
  });
  expect(fallback.harnesses.find((entry) => entry.family === "prime")?.models.map((model) => model.id)).toEqual([
    "default",
  ]);

  const absent = buildPickerCatalog({ catalog: BUNDLED_MODEL_CATALOG, acpmux: [] });
  expect(absent.harnesses.some((entry) => entry.family === "prime")).toBe(false);

  const unreportedFamily = buildPickerCatalog({
    catalog: BUNDLED_MODEL_CATALOG,
    acpmux: [{ id: "prime-agent", name: "Prime Agent", models: [{ id: "default", name: "default (agent's choice)" }] }],
  });
  expect(unreportedFamily.harnesses.find((entry) => entry.id === "prime-agent")?.family).toBeUndefined();

  const staticOnly = buildPickerCatalog({
    catalog: {
      ...BUNDLED_MODEL_CATALOG,
      harnesses: [
        {
          id: "prime",
          name: "Prime Intellect",
          brand: "prime",
          families: ["prime"],
          modelSource: "probe",
          models: [],
        },
      ],
    },
    acpmux: [],
  });
  expect(staticOnly.harnesses.find((entry) => entry.id === "prime")?.family).toBeUndefined();
});

test("an omitted model effort capability stays distinct from explicit no-effort", async () => {
  const { buildPickerCatalog } = await import("./modelCatalogData");
  const { BUNDLED_MODEL_CATALOG } = await import("./bundledModelCatalog");
  const result = buildPickerCatalog({
    catalog: BUNDLED_MODEL_CATALOG,
    acpmux: [
      {
        id: "custom-harness",
        name: "Custom",
        family: "custom",
        models: [
          { id: "live-custom", name: "Live custom" },
          { id: "declared-none", name: "Declared none", efforts: [] },
        ],
      },
    ],
    session: {
      harness: "custom-harness",
      model: "live-custom",
      configOptions: [
        {
          id: "thought_level",
          category: "thought_level",
          currentValue: "custom",
          options: [{ value: "custom", name: "Custom" }],
        },
      ],
    },
  });
  const models = result.harnesses.find((entry) => entry.id === "custom-harness")!.models;
  expect(models.find((model) => model.id === "live-custom")?.efforts).toEqual([]);
  expect(models.find((model) => model.id === "live-custom")?.effortsDeclared).toBe(false);
  expect(models.find((model) => model.id === "declared-none")?.efforts).toEqual([]);
  expect(models.find((model) => model.id === "declared-none")?.effortsDeclared).toBe(true);
});

test("a harness acpmux marks pickerHidden (the cmux router fallback) is not a choice", async () => {
  const { buildPickerCatalog } = await import("./modelCatalogData");
  const { BUNDLED_MODEL_CATALOG } = await import("./bundledModelCatalog");
  const catalog = mergeModelCatalog(
    {
      harnesses: {
        claude: { family: "claude", kind: "claude-stdio" },
        cmux: { family: "claude", kind: "claude-stdio", pickerHidden: true },
      },
    },
    { harnesses: [{ harness: "cmux", pickerHidden: true, models: [{ id: "deepseek/deepseek-v4-flash" }] }] },
  );
  expect(catalog.filter((entry) => entry.pickable !== false).map((entry) => entry.id)).toEqual(["claude"]);
  // The row stays, with its models, for a chat that already failed over to it.
  expect(catalog.find((entry) => entry.id === "cmux")?.models.map((m) => m.id)).toEqual(["deepseek/deepseek-v4-flash"]);
  const picker = buildPickerCatalog({ catalog: BUNDLED_MODEL_CATALOG, acpmux: catalog });
  expect(picker.harnesses.filter((entry) => entry.pickable).map((entry) => entry.acpmuxHarness)).not.toContain("cmux");
});

test("the feed's cmux catalog entry (the router's model list) draws no tab of its own", async () => {
  const { buildPickerCatalog } = await import("./modelCatalogData");
  const { BUNDLED_MODEL_CATALOG } = await import("./bundledModelCatalog");
  const acpmux = mergeModelCatalog(
    {
      harnesses: {
        claude: { family: "claude", kind: "claude-stdio" },
        cmux: { family: "claude", kind: "claude-stdio", pickerHidden: true },
      },
    },
    { harnesses: [{ harness: "cmux", pickerHidden: true, models: [{ id: "deepseek/deepseek-v4-flash" }] }] },
  );
  // The served catalog lists the router as its own harness (brand cmux, family cmux), after DeepSeek.
  const served = structuredClone(BUNDLED_MODEL_CATALOG);
  served.harnesses.push({
    id: "cmux",
    name: "cmux",
    brand: "cmux",
    families: ["cmux"],
    modelSource: "catalog",
    models: [{ id: "deepseek/deepseek-v4-flash", name: "DeepSeek V4 Flash", shortName: "DeepSeek V4 Flash" }],
  } as (typeof served.harnesses)[number]);
  const ids = buildPickerCatalog({ catalog: served, acpmux }).harnesses.map((entry) => entry.id);
  expect(ids).not.toContain("cmux");
  expect(ids).toContain("claude");
});

test("the feed's cmux catalog entry never shows as 'Cmux not installed' when acpmux has no cmux profile", async () => {
  const { buildPickerCatalog } = await import("./modelCatalogData");
  const { BUNDLED_MODEL_CATALOG } = await import("./bundledModelCatalog");
  const acpmux = mergeModelCatalog(
    { harnesses: { claude: { family: "claude", kind: "claude-stdio" } } },
    { harnesses: [] },
  );
  const served = structuredClone(BUNDLED_MODEL_CATALOG);
  served.harnesses.push({
    id: "cmux",
    name: "cmux",
    brand: "cmux",
    families: ["cmux"],
    modelSource: "catalog",
    models: [{ id: "deepseek/deepseek-v4-flash", name: "DeepSeek V4 Flash", shortName: "DeepSeek V4 Flash" }],
  } as (typeof served.harnesses)[number]);
  const ids = buildPickerCatalog({ catalog: served, acpmux }).harnesses.map((entry) => entry.id);
  expect(ids).not.toContain("cmux");
  expect(ids).toContain("claude");
});

test("an ACP harness that reported its menu lists only those catalog models; Claude Code keeps its catalog", async () => {
  const { buildPickerCatalog } = await import("./modelCatalogData");
  const { BUNDLED_MODEL_CATALOG } = await import("./bundledModelCatalog");
  const codexCatalog = BUNDLED_MODEL_CATALOG.harnesses.find((harness) => harness.id === "codex")!.models;
  // Codex on a ChatGPT account reports every catalog model but one, which it refuses at start
  // ("not supported when using Codex with a ChatGPT account").
  const refused = codexCatalog.at(-1)!.id;
  const reported = codexCatalog.filter((model) => model.id !== refused);
  const claudeCatalog = BUNDLED_MODEL_CATALOG.harnesses.find((harness) => harness.id === "claude")!.models;
  const acpmux = mergeModelCatalog(
    { harnesses: { codex: { family: "codex" }, claude: { family: "claude", kind: "claude-stdio" } } },
    {
      harnesses: [
        {
          harness: "codex",
          topModels: reported.map((model) => model.id),
          models: reported.map((model) => ({ id: model.id, name: model.name, curated: true })),
        },
        // Claude Code reports only its newest aliases; its older catalog releases still run.
        { harness: "claude", topModels: [claudeCatalog[0]!.id], models: [{ id: claudeCatalog[0]!.id, curated: true }] },
      ],
    },
  );
  const picker = buildPickerCatalog({ catalog: BUNDLED_MODEL_CATALOG, acpmux });
  const ids = (id: string) => picker.harnesses.find((harness) => harness.id === id)!.models.map((model) => model.id);
  expect(ids("codex")).not.toContain(refused);
  expect(ids("codex")).toEqual(expect.arrayContaining(reported.map((model) => model.id)));
  expect(ids("claude")).toEqual(expect.arrayContaining(claudeCatalog.map((model) => model.id)));
});

test("live releases absent from the bundled catalog reach the Claude Code picker", async () => {
  const { buildPickerCatalog } = await import("./modelCatalogData");
  const { BUNDLED_MODEL_CATALOG } = await import("./bundledModelCatalog");
  const live = [
    { id: "claude-fable-5-3", name: "Fable 5.3" },
    { id: "claude-opus-5-6", name: "Opus 5.6" },
    { id: "claude-new-family-1", name: "New Family 1" },
  ];
  const acpmux = mergeModelCatalog(
    { harnesses: [{ id: "claude", name: "Claude Code", family: "claude" }] },
    { harnesses: [{ harness: "claude", models: live, topModels: live.map(({ id }) => id) }] },
  );
  const result = buildPickerCatalog({ catalog: BUNDLED_MODEL_CATALOG, acpmux });
  const claude = result.harnesses.find(({ id }) => id === "claude")!;
  expect(claude.topModels).toEqual(live.map(({ id }) => id));
  for (const model of live) expect(claude.models).toContainEqual(expect.objectContaining(model));
});

test("saved endpoints retain their own models beside the base harness", async () => {
  const { buildPickerCatalog } = await import("./modelCatalogData");
  const { BUNDLED_MODEL_CATALOG } = await import("./bundledModelCatalog");
  const result = buildPickerCatalog({
    catalog: BUNDLED_MODEL_CATALOG,
    acpmux: [
      { id: "opencode", name: "OpenCode", family: "opencode", models: [] },
      { id: "deepseek", name: "DeepSeek", family: "opencode", endpoint: true, models: [{ id: "byo/one" }] },
      { id: "other", name: "Other", family: "opencode", endpoint: true, models: [{ id: "byo/two" }] },
    ],
  });
  expect(result.harnesses.find((entry) => entry.acpmuxHarness === "opencode")).toBeDefined();
  expect(result.harnesses.find((entry) => entry.acpmuxHarness === "deepseek")?.models.map((model) => model.id)).toEqual(
    ["byo/one"],
  );
  expect(result.harnesses.find((entry) => entry.acpmuxHarness === "other")?.models.map((model) => model.id)).toEqual([
    "byo/two",
  ]);
});

test("an older feed keeps every bundled CLI installable without inventing models", async () => {
  const { buildPickerCatalog, readModelCatalog } = await import("./modelCatalogData");
  const { BUNDLED_MODEL_CATALOG } = await import("./bundledModelCatalog");
  const { harnessRows } = await import("./harnesses/harnessRows");
  const older = structuredClone(BUNDLED_MODEL_CATALOG);
  older.harnesses = older.harnesses.filter(({ id }) => !["kiro", "pi", "openclaw", "deepseek"].includes(id));
  const picker = buildPickerCatalog({ catalog: readModelCatalog(older)!, acpmux: [] });
  const rows = harnessRows(picker, [], {});
  for (const harness of BUNDLED_MODEL_CATALOG.harnesses) {
    const row = rows.find((candidate) => candidate.harness === harness.id)!;
    expect(row.status).toBe("notInstalled");
    if (harness.id === "vercel-ai-gateway") {
      expect(row.install).toBeUndefined();
      expect(row.docsUrl).toBeTruthy();
    } else {
      expect({ id: harness.id, install: !!row.install }).toEqual({ id: harness.id, install: true });
    }
  }
  for (const id of ["kiro", "pi", "openclaw", "deepseek"]) {
    expect(picker.harnesses.find((entry) => entry.id === id)?.models).toEqual([]);
  }
});

test("Grok, Copilot and OpenRouter have picker models without a local installation", async () => {
  const { buildPickerCatalog, readModelCatalog } = await import("./modelCatalogData");
  const { BUNDLED_MODEL_CATALOG } = await import("./bundledModelCatalog");
  const older = structuredClone(BUNDLED_MODEL_CATALOG);
  older.harnesses = older.harnesses.filter(({ id }) => !["github-copilot", "openrouter"].includes(id));
  older.harnesses.find(({ id }) => id === "grok")!.models = [];
  const catalog = readModelCatalog(older)!;
  const picker = buildPickerCatalog({ catalog, acpmux: [] });
  const { harnessRows } = await import("./harnesses/harnessRows");
  const grok = harnessRows(picker, [], {}).find((row) => row.harness === "grok");
  expect(grok?.status).toBe("notInstalled");
  expect(grok?.install).toContain("https://x.ai/cli/unified/install.sh");
  for (const [id, model] of [
    ["grok", "grok-build-0.1"],
    ["github-copilot", "github-copilot/gpt-5-mini"],
    ["openrouter", "openrouter/openai/gpt-5.4-mini"],
  ]) {
    const harness = picker.harnesses.find((entry) => entry.id === id)!;
    expect(harness.installed).toBe(false);
    expect(harness.models.some((entry) => entry.id === model)).toBe(true);
  }
});

test("Codex release additions stay disabled until the running provider reports them", async () => {
  const { buildPickerCatalog } = await import("./modelCatalogData");
  const { BUNDLED_MODEL_CATALOG } = await import("./bundledModelCatalog");
  const model = "gpt-6.2-astra";
  const available = { id: "gpt-6-astra", name: "Installed" };
  const preview = { id: model, unavailable: "Included in Codex 0.171.0", codexUpdateVersion: "0.171.0" };
  const picker = (offer?: typeof preview | { id: string }, current?: string) => {
    const models = offer ? [available, offer] : [available];
    const acpmux = mergeModelCatalog(
      { harnesses: [{ id: "codex" }] },
      {
        harnesses: [{ harness: "codex", models, topModels: models.map((row) => row.id) }],
      },
    );
    return buildPickerCatalog({ catalog: BUNDLED_MODEL_CATALOG, acpmux, session: { harness: "codex", model: current } })
      .harnesses.find((h) => h.id === "codex")!
      .models.find((m) => m.id === model);
  };
  expect(picker()).toBeUndefined();
  expect(picker(preview)).toMatchObject(preview);
  expect(picker(preview, model)?.unavailable).toBeUndefined();
  expect(picker({ id: model })).toMatchObject({ id: model });
  expect(picker({ id: model })?.unavailable).toBeUndefined();

  // A greyed-out unavailable release preview must not fold the user's working model into "More models".
  const { olderInMenu } = await import("./relevantModels");
  const working = { id: "gpt-6.2-astra", name: "GPT-6.2 Astra", family: "Astra" };
  const greyedOut = {
    id: "gpt-6.3-astra",
    name: "GPT-6.3 Astra",
    family: "Astra",
    unavailable: "Included in Codex 0.177.3. Update Codex to check availability for this account.",
  };
  expect(olderInMenu([working, greyedOut]).has(working)).toBe(false);
});

// Antigravity is agy's own list (no catalog row adds or hides one) under the Antigravity mark,
// while Gemini CLI and Gemini models keep the Gemini mark.
test("the Antigravity picker shows agy's reported models with the Antigravity mark", async () => {
  const { buildPickerCatalog } = await import("./modelCatalogData");
  const { BUNDLED_MODEL_CATALOG } = await import("./bundledModelCatalog");
  const { agentBrand } = await import("../shared/agentBrand");
  const bundledAgy = BUNDLED_MODEL_CATALOG.harnesses.find(({ id }) => id === "antigravity");
  expect(bundledAgy?.modelSource).toBe("probe");
  expect(bundledAgy?.models).toEqual([]);
  // agy 1.5.16's `session/new` model option, in its order.
  const reported = [
    { id: "gemini-4-hydrogen", name: "Gemini 4 Hydrogen" },
    { id: "gemini-3.8-flash", name: "Gemini 3.8 Flash" },
    { id: "claude-sonnet-4-6", name: "Claude Sonnet 4.6 (Thinking)" },
    { id: "claude-opus-4-6-thinking", name: "Claude Opus 4.6 (Thinking)" },
    { id: "gpt-oss-120b-medium", name: "GPT-OSS 120B (Medium)" },
  ];
  const acpmux = mergeModelCatalog(
    { harnesses: [{ id: "antigravity", name: "Antigravity", icon: "antigravity" }] },
    { harnesses: [{ harness: "antigravity", models: reported }] },
  );
  const agy = buildPickerCatalog({ catalog: BUNDLED_MODEL_CATALOG, acpmux }).harnesses.find(
    ({ id }) => id === "antigravity",
  )!;
  expect(agy.brand).toBe("antigravity");
  expect(agy.models.map(({ id }) => id)).toEqual(reported.map(({ id }) => id));
  for (const id of ["antigravity", "agy", "antigravity-acp"]) expect(agentBrand(id)).toBe("antigravity");
  for (const id of ["gemini", "gemini-cli"]) expect(agentBrand(id)).toBe("gemini");
});

// 2026-12-16: acpmux serves the Antigravity list it ships (hub/bundled_models.rs) until `agy acp`
// answers; the tab lists it at once, and agy's answer replaces it whole: a shipped model agy no
// longer offers is no row at all, so it can never be picked (cmux#57125).
test("Antigravity's shipped list shows at once and agy's answer replaces it whole", async () => {
  const { buildPickerCatalog } = await import("./modelCatalogData");
  const { BUNDLED_MODEL_CATALOG } = await import("./bundledModelCatalog");
  const picker = (models: { id: string; name: string; efforts?: string[] }[]) =>
    buildPickerCatalog({
      catalog: BUNDLED_MODEL_CATALOG,
      acpmux: mergeModelCatalog(
        { harnesses: [{ id: "antigravity", name: "Antigravity", icon: "antigravity" }] },
        { harnesses: [{ harness: "antigravity", models, topModels: models.map(({ id }) => id) }] },
      ),
    }).harnesses.find(({ id }) => id === "antigravity")!;
  const shipped = [
    { id: "gemini-4-neon", name: "Gemini 4 Neon", efforts: ["low", "medium", "high", "xhigh"] },
    { id: "gemini-4-carbon", name: "Gemini 4 Carbon", efforts: ["low", "medium", "high"] },
    { id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5", efforts: ["low", "medium", "high"] },
  ];
  const before = picker(shipped);
  expect(before.pickable).toBe(true);
  expect(before.models.map(({ id }) => id)).toEqual(shipped.map(({ id }) => id));
  expect(before.models[0]?.efforts).toEqual(["low", "medium", "high", "xhigh"]);

  const answered = picker([
    { id: "gemini-4-neon", name: "Gemini 4 Neon" },
    { id: "gemini-5-flash", name: "Gemini 5 Flash" },
  ]);
  expect(answered.models.map(({ id }) => id)).toEqual(["gemini-4-neon", "gemini-5-flash"]);
  expect(answered.topModels).not.toContain("claude-sonnet-5-5");
});

// Issue 77108: Kiro Code (kiro-cli) is a first-class harness in the model picker both before and after install.
test("Kiro appears in the model picker with its mark, install guidance, and probed models", async () => {
  const { buildPickerCatalog } = await import("./modelCatalogData");
  const { BUNDLED_MODEL_CATALOG } = await import("./bundledModelCatalog");
  const { agentBrand } = await import("../shared/agentBrand");
  const { agentDisplayName } = await import("./agents");
  const { harnessRows, INSTALL_COMMANDS } = await import("./harnesses/harnessRows");

  expect(BUNDLED_MODEL_CATALOG.harnesses.some(({ id }) => id === "kiro")).toBe(true);
  expect(agentDisplayName("kiro")).toBe("Kiro");
  expect(agentDisplayName("kiro-cli")).toBe("Kiro");
  for (const id of ["kiro", "kiro-cli"]) expect(agentBrand(id)).toBe("kiro");

  // Uninstalled: still listed in the picker with docsUrl and in-place install command.
  const missing = buildPickerCatalog({ catalog: BUNDLED_MODEL_CATALOG, acpmux: [] });
  const kiroMissing = missing.harnesses.find(({ id }) => id === "kiro")!;
  expect(kiroMissing).toMatchObject({
    id: "kiro",
    name: "Kiro",
    brand: "kiro",
    installed: false,
    docsUrl: "https://kiro.dev/docs/cli/acp/",
  });
  const missingRow = harnessRows(missing, [], {}).find((row) => row.harness === "kiro")!;
  expect(missingRow.status).toBe("notInstalled");
  expect(missingRow.install).toBe(INSTALL_COMMANDS.kiro);
  expect(missingRow.install).toContain("https://cli.kiro.dev/install");

  // Installed: shows probed models from kiro-cli acp with the Kiro mark.
  const reported = [
    { id: "auto", name: "Auto" },
    { id: "claude-sonnet-4.5", name: "Claude Sonnet 4.5" },
  ];
  const acpmux = mergeModelCatalog(
    { harnesses: [{ id: "kiro", name: "Kiro", family: "kiro", auth: { login: "kiro-cli login" } }] },
    { harnesses: [{ harness: "kiro", models: reported }] },
  );
  const installed = buildPickerCatalog({ catalog: BUNDLED_MODEL_CATALOG, acpmux });
  const kiroInstalled = installed.harnesses.find(({ id }) => id === "kiro")!;
  expect(kiroInstalled).toMatchObject({
    id: "kiro",
    name: "Kiro",
    brand: "kiro",
    installed: true,
    acpmuxHarness: "kiro",
  });
  expect(kiroInstalled.models.map(({ id }) => id)).toEqual(["auto", "claude-sonnet-4.5"]);
});

test("OpenCode aliases keep provider-qualified models and their own reasoning choices", async () => {
  const { buildPickerCatalog } = await import("./modelCatalogData");
  const { BUNDLED_MODEL_CATALOG } = await import("./bundledModelCatalog");
  for (const id of ["github-copilot", "openrouter"]) {
    const model = id + "/vendor/a";
    const models = [
      { id: model, name: "A", efforts: ["low", "high"] },
      { id: "opencode/b", name: "B" },
    ];
    const picker = (own: typeof models) =>
      buildPickerCatalog({
        catalog: BUNDLED_MODEL_CATALOG,
        acpmux: [
          { id: "opencode", name: "OpenCode", models, topModels: models.map((m) => m.id) },
          { id, name: id, models: own, topModels: own.length ? own.map((m) => m.id) : undefined },
        ],
      }).harnesses.find((h) => h.id === id)!.models;
    expect(picker([]).map((m) => m.id)).toEqual([model]);
    expect(picker(models).map((m) => m.id)).toEqual([model]);
    expect(picker(models)[0]?.efforts).toEqual(["low", "high"]);
    expect(picker([{ id: id + "/limited", name: "limited" }]).map((m) => m.id)).toEqual([id + "/limited"]);
  }
});

test("a fresh provider menu replaces stale ids and preserves per-model reasoning", async () => {
  const { buildPickerCatalog } = await import("./modelCatalogData");
  const { BUNDLED_MODEL_CATALOG } = await import("./bundledModelCatalog");
  for (const id of ["openrouter", "github-copilot"]) {
    const old = id + "/removed",
      current = id + "/active",
      other = id + "/other";
    const result = buildPickerCatalog({
      catalog: BUNDLED_MODEL_CATALOG,
      acpmux: [{ id, name: id, models: [{ id: old }, { id: other, efforts: ["low"] }], topModels: [old, other] }],
      session: {
        harness: id,
        model: current,
        configOptions: [
          {
            id: "model",
            category: "model",
            currentValue: current,
            options: [current, other, "opencode/free"].map((value) => ({ value })),
          },
          { id: "effort", category: "thought_level", currentValue: "high", options: [{ value: "high" }] },
        ],
      },
    }).harnesses.find((h) => h.id === id)!;
    expect(result.models.map((m) => m.id).sort()).toEqual([current, other]);
    expect(result.models.find((m) => m.id === current)?.efforts).toEqual(["high"]);
    expect(result.models.find((m) => m.id === other)?.efforts).toEqual(["low"]);
  }
});

test("Grok keeps each live model's own reasoning levels on its bundled identity", async () => {
  const { buildPickerCatalog } = await import("./modelCatalogData");
  const { BUNDLED_MODEL_CATALOG } = await import("./bundledModelCatalog");
  const picker = buildPickerCatalog({
    catalog: BUNDLED_MODEL_CATALOG,
    acpmux: [
      {
        id: "grok",
        name: "Grok",
        models: [
          { id: "grok-build-0.1", name: "Grok Build", efforts: ["low", "high"] },
          { id: "grok-4.7", name: "Grok 4.7", efforts: ["medium"] },
        ],
      },
    ],
  });
  const models = picker.harnesses.find((entry) => entry.id === "grok")!.models;
  expect(models.find((model) => model.id === "grok-build-0.1")?.efforts).toEqual(["low", "high"]);
  expect(models.find((model) => model.id === "grok-4.7")?.efforts).toEqual(["medium"]);
});

test("a completed Grok model reply supersedes a checking placeholder from the parallel harness read", () => {
  const catalog = mergeModelCatalog(
    { harnesses: [{ id: "grok", probeChecking: true, models: [{ id: "default" }] }] },
    { harnesses: [{ harness: "grok", models: [{ id: "grok-4.7", efforts: ["high"] }] }] },
  );
  expect(catalog[0]?.models).toMatchObject([{ id: "grok-4.7", efforts: ["high"] }]);
  expect(catalog[0]?.checking).toBeUndefined();
});

test("the live Grok reasoning option applies to the selected model only", async () => {
  const { buildPickerCatalog } = await import("./modelCatalogData");
  const { BUNDLED_MODEL_CATALOG } = await import("./bundledModelCatalog");
  const picker = buildPickerCatalog({
    catalog: BUNDLED_MODEL_CATALOG,
    acpmux: [{ id: "grok", name: "Grok", models: [{ id: "grok-4.7" }, { id: "grok-build-0.1" }] }],
    session: {
      harness: "grok",
      model: "grok-4.7",
      configOptions: [
        {
          id: "reasoning",
          currentValue: "high",
          options: [
            { value: "low", name: "Low" },
            { value: "high", name: "High" },
          ],
        },
      ],
    },
  });
  const models = picker.harnesses.find((entry) => entry.id === "grok")!.models;
  expect(models.find((model) => model.id === "grok-4.7")?.efforts).toEqual(["low", "high"]);
  expect(models.find((model) => model.id === "grok-build-0.1")?.efforts).toEqual([]);
});

test("a profile's current default follows its menu and an explicit choice takes priority", async () => {
  const { buildPickerCatalog } = await import("./modelCatalogData");
  const { BUNDLED_MODEL_CATALOG } = await import("./bundledModelCatalog");
  const astra = "gpt-6.3-astra";
  const sol = "gpt-6.2-sol";
  const start = {
    model: sol,
    effort: "high",
    newTab: { model: astra, modelSource: "harness" as const, effort: "ultra" },
  };
  const acpmux = mergeModelCatalog(
    { harnesses: { codex: { family: "codex", start }, grok: { family: "grok" } } },
    {
      harnesses: [
        {
          harness: "codex",
          topModels: [sol, astra],
          models: [
            { id: sol },
            {
              id: astra,
              isDefault: true,
              efforts: ["low", "ultra", "persistent"],
              defaultEffort: "low",
            },
          ],
        },
        { harness: "grok", topModels: ["grok-4.7"], models: [{ id: "grok-4.7" }] },
      ],
    },
  );
  expect(acpmux.find((entry) => entry.id === "codex")?.start).toEqual(start);
  const picker = (user?: unknown) => buildPickerCatalog({ catalog: BUNDLED_MODEL_CATALOG, acpmux, user });
  const codex = picker().harnesses.find((h) => h.id === "codex")!;
  expect(codex.defaultModel).toBe(astra);
  expect(codex.models.find((model) => model.id === astra)?.efforts).toEqual(["low", "ultra", "persistent"]);
  expect(picker().harnesses.find((h) => h.id === "grok")?.defaultModel).toBe("grok-4.7");
  const overridden = picker({ harnesses: { codex: { defaultModel: sol } } });
  expect(overridden.harnesses.find((h) => h.id === "codex")?.defaultModel).toBe(sol);
});
