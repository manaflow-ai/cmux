// A Claude Code chat's model picker lists what the New Tab composer listed for the same harness
// (2026-12-01: the composer's Opus 5.5, Fable 5.2, Sonnet 5.5, Haiku 5.5 turned into twenty-two rows
// once the chat started, with "Opus", "Opus · 1M context" and "Opus plan · Sonnet execute" beside
// them, and the running Fable 5.2 drawn as its id "claude-fable-5-2[1m]"). Claude Code's session
// lists a fixed fallback menu; once acpmux has Claude Code's own list (`topModels`), that list is
// the menu in both places.
import { expect, test } from "bun:test";
import { buildPickerCatalog } from "../src/agent-session/acpmux/modelCatalogData";
import { BUNDLED_MODEL_CATALOG } from "../src/agent-session/acpmux/bundledModelCatalog";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";

// Claude Code's `list_models`, as acpmux cached it on this Mac.
const live = [
  { id: "claude-opus-5-5", name: "Opus 5.5" },
  { id: "claude-fable-5-2[1m]", name: "Fable 5.2 · 1M context" },
  { id: "claude-sonnet-5-5", name: "Sonnet 5.5" },
  { id: "claude-haiku-5-5", name: "Haiku 5.5" },
];
// The claude-stdio translator's fixed model option (claude_stdio/mod.rs `MODELS`).
const fallback = [
  ["default", "Default (Claude Code's choice)"],
  ["opus", "Opus"],
  ["opus[1m]", "Opus · 1M context"],
  ["opusplan", "Opus plan · Sonnet execute"],
  ["sonnet", "Sonnet"],
  ["sonnet[1m]", "Sonnet · 1M context"],
  ["haiku", "Haiku"],
  ...BUNDLED_MODEL_CATALOG.harnesses.find((harness) => harness.id === "claude")!.models.map((m) => [m.id, m.shortName]),
].map(([value, name]) => ({ value: value!, name: name! }));

for (const harness of ["claude", "claude-sr2"]) {
  const acpmux = [
    {
      id: harness,
      name: "Claude Code",
      family: harness,
      kind: "claude-stdio",
      models: live,
      topModels: live.map((m) => m.id),
    },
  ] as unknown as AcpmuxSnapshot["catalog"];
  const menu = (session?: Parameters<typeof buildPickerCatalog>[0]["session"]) => {
    const entry = buildPickerCatalog({ catalog: BUNDLED_MODEL_CATALOG, acpmux, session }).harnesses.find(
      (candidate) => candidate.id === harness,
    )!;
    return { top: entry.topModels, ids: entry.models.map((model) => model.id) };
  };
  const chat = (running: string) =>
    menu({
      harness,
      model: running,
      configOptions: [{ id: "model", name: "Model", category: "model", currentValue: running, options: fallback }],
    } as Parameters<typeof buildPickerCatalog>[0]["session"]);

  test(`a started ${harness} chat lists the composer's models, not the session's fallback menu`, () => {
    const composer = menu();
    const started = chat("claude-fable-5-2[1m]");
    expect(started.top).toEqual(composer.top);
    expect(new Set(started.ids)).toEqual(new Set(composer.ids));
    for (const alias of ["opus", "opus[1m]", "opusplan", "sonnet[1m]", "haiku"])
      expect(started.ids).not.toContain(alias);
  });

  test(`a ${harness} chat whose session reports Fable 5.2 without [1m] keeps it in the top four`, () => {
    const composer = menu();
    const started = chat("claude-fable-5-2");
    expect(started.top).toEqual(["claude-opus-5-5", "claude-fable-5-2", "claude-sonnet-5-5", "claude-haiku-5-5"]);
    // The one Fable 5.2 row runs under the id the session reports; nothing else changes.
    expect(new Set(started.ids)).toEqual(
      new Set(composer.ids.map((id) => (id === "claude-fable-5-2[1m]" ? "claude-fable-5-2" : id))),
    );
  });

  test(`a ${harness} chat running opusplan keeps its friendly name without adding other fallback aliases`, () => {
    const entry = buildPickerCatalog({
      catalog: BUNDLED_MODEL_CATALOG,
      acpmux,
      session: {
        harness,
        model: "opusplan",
        configOptions: [{ id: "model", name: "Model", category: "model", currentValue: "opusplan", options: fallback }],
      } as Parameters<typeof buildPickerCatalog>[0]["session"],
    }).harnesses.find((candidate) => candidate.id === harness)!;
    const row = entry.models.find((model) => model.id === "opusplan");
    expect(row?.name).toBe("Opus plan · Sonnet execute");
    for (const alias of ["opus", "opus[1m]", "sonnet", "sonnet[1m]", "haiku"])
      expect(entry.models.map((model) => model.id)).not.toContain(alias);
  });
}

test("a Claude Code session with no live list yet still offers its own menu", () => {
  const acpmux = [
    { id: "claude", name: "Claude Code", family: "claude", kind: "claude-stdio", models: [] },
  ] as unknown as AcpmuxSnapshot["catalog"];
  const entry = buildPickerCatalog({
    catalog: BUNDLED_MODEL_CATALOG,
    acpmux,
    session: {
      harness: "claude",
      model: "opusplan",
      configOptions: [{ id: "model", name: "Model", category: "model", currentValue: "opusplan", options: fallback }],
    } as Parameters<typeof buildPickerCatalog>[0]["session"],
  }).harnesses.find((candidate) => candidate.id === "claude")!;
  expect(entry.models.map((model) => model.id)).toContain("opusplan");
});
