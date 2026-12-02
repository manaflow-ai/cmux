import { describe, expect, test } from "bun:test";

// Leo 2026-11-08 (a video of the composer's model menu opening with no models): "why is there no
// models … this shouldn't be so slow to load in. we know what the models are." Before acpmux listed
// its harnesses, every bundled catalog harness read as Not installed and none of its models was
// pickable; OpenCode's probed list was lost to its `default` placeholder on every fetch.

const harness = (id: string, installed: boolean) => ({
  id,
  name: id,
  brand: id,
  acpmuxHarness: installed ? id : null,
  installed,
  pickable: true,
  models: [{ id: `${id}-model`, name: `${id} model`, shortName: `${id} model` }],
});

describe("the model menu before acpmux lists its harnesses", () => {
  test("bundled catalog harnesses are pickable, none Not installed", async () => {
    const { composerPickerEntries } = await import("../src/agent-session/acpmux/composerPickerEntries");
    const catalog = { harnesses: [harness("claude", false), harness("codex", false)], provisional: true };
    const before = composerPickerEntries({ catalog: [], summary: undefined } as never, catalog as never, false);
    expect(before.map((entry) => [entry.id, entry.pickable, entry.notInstalled])).toEqual([
      ["claude", true, undefined],
      ["codex", true, undefined],
    ]);
    // Once acpmux has answered, a harness it does not run is Not installed, as before.
    const after = composerPickerEntries({ catalog: [], summary: undefined } as never, catalog as never, true);
    expect(after.map((entry) => [entry.id, entry.pickable, entry.notInstalled])).toEqual([
      ["claude", false, true],
      ["codex", false, true],
    ]);
  });

  // cmux#57125: the Gemini tab listed the bundled Gemini CLI list (Gemini 4 Neon, Carbon, Argon) until
  // acpmux answered, then flipped to the models Antigravity (`agy acp`) reports. Its tab now waits.
  test("the Gemini tab lists no bundled models before acpmux names its installed route", async () => {
    const { composerPickerEntries } = await import("../src/agent-session/acpmux/composerPickerEntries");
    const gemini = { ...harness("gemini", false), models: [{ id: "gemini-4-neon", name: "Gemini 4 Neon" }] };
    const catalog = { harnesses: [harness("claude", false), gemini], provisional: true };
    const before = composerPickerEntries({ catalog: [], summary: undefined } as never, catalog as never, false);
    expect(before.map((entry) => [entry.id, entry.models.map((model) => model.id)])).toEqual([
      ["claude", ["claude-model"]],
      ["gemini", []],
    ]);
    const after = composerPickerEntries({ catalog: [], summary: undefined } as never, catalog as never, true);
    expect(after.find((entry) => entry.id === "gemini")?.notInstalled).toBe(true);
  });

  // 2026-12-01, right after an update: a new chat whose person runs a Claude Code wrapper profile
  // (only acpmux lists those) asked about the bundled catalog's first harness, plain `claude`, whose
  // own login had expired. The chip, banner and picker said "Your Claude Code sign-in expired" until
  // acpmux listed harnesses. Before the list, the composer's harness is unknown: nothing is checked.
  test("a new chat checks no harness's health or sign-in before acpmux lists harnesses", async () => {
    const { composerHealthHarness } = await import("../src/agent-session/acpmux/composerPickerEntries");
    const catalog = { harnesses: [harness("claude", false)], provisional: true };
    expect(
      composerHealthHarness({ catalog: [], summary: undefined } as never, catalog as never, false),
    ).toBeUndefined();
    expect(composerHealthHarness({ catalog: [], summary: undefined } as never, catalog as never, true)).toBe("claude");
    // A started chat names its own harness either way.
    expect(
      composerHealthHarness(
        { catalog: [], sessionId: "s", summary: { harness: "claude-work" } } as never,
        catalog as never,
        false,
      ),
    ).toBe("claude-work");
  });

  test("a harness reporting only its default placeholder keeps its cached models", async () => {
    const { HarnessCatalogCache } = await import("../src/agent-session/acpmux/catalog");
    const store = new Map<string, string>();
    const storage = {
      getItem: (key: string) => store.get(key) ?? null,
      setItem: (key: string, value: string) => void store.set(key, value),
    } as unknown as Storage;
    const probed = [{ id: "opencode/gpt-6", name: "GPT-6" }];
    new HarnessCatalogCache(() => storage).merge([{ id: "opencode", name: "OpenCode", models: probed }] as never, 1);
    const merged = new HarnessCatalogCache(() => storage).merge(
      [{ id: "opencode", name: "OpenCode", models: [{ id: "default", name: "Default" }] }] as never,
      2,
    );
    expect(merged[0]!.models).toEqual(probed);
  });
});
