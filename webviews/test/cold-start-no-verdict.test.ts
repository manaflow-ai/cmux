// l10n-allow-file: test fixtures, not shipped UI.
// Regression check 7 (before-you-ship item 19): a cold start with partial data shows no verdict.
// Right after an update acpmux has not listed its harnesses yet. The composer then read the bundled
// catalog's first harness (plain `claude`) and asked acpmux about ITS sign-in, so a person on a wrapper
// profile was told "Your Claude Code sign-in expired" until the list arrived (cmux#72434; causes
// cmux#27927, cmux#39080). Before the list, a new chat's harness is unknown: no health read, no
// sign-in check, no card. Runs in under a second; no browser, no daemon.
import { describe, expect, test } from "bun:test";
import { composerHealthHarness } from "../src/agent-session/acpmux/composerPickerEntries";

const harness = (id: string) => ({
  id,
  name: id,
  brand: id,
  acpmuxHarness: id,
  installed: true,
  pickable: true,
  models: [{ id: `${id}-model`, name: `${id} model`, shortName: `${id} model` }],
});
// Every shape of partial data a cold start can hold: a bundled catalog only, one carrying a stale
// expired sign-in for the guessed harness, and a catalog the probe has not filled.
const expired = { state: "expired", source: "authCheck", evidenceAt: 1, harness: "claude", host: null };
const cold = [
  ["bundled catalog only", { catalog: [], summary: undefined }],
  ["a stale expired sign-in for the guess", { catalog: [{ id: "claude", auth: expired }], summary: undefined }],
  ["a catalog entry with no harness list", { catalog: [{ id: "claude" }], summary: undefined }],
] as const;
const bundled = { harnesses: [harness("claude"), harness("codex")], provisional: true };

describe("cold start with partial data shows no verdict", () => {
  for (const [name, snapshot] of cold) {
    test(`a new chat before acpmux lists harnesses reads no health: ${name}`, () => {
      expect(composerHealthHarness(snapshot as never, bundled as never, false)).toBeUndefined();
    });
  }

  test("once acpmux has listed, a new chat reads its face harness again", () => {
    expect(composerHealthHarness({ catalog: [], summary: undefined } as never, bundled as never, true)).toBe("claude");
  });

  test("a started chat checks its own harness, listed or not", () => {
    const started = { catalog: [], summary: { harness: "codex" }, sessionId: "s1" };
    expect(composerHealthHarness(started as never, bundled as never, false)).toBe("codex");
    expect(composerHealthHarness(started as never, bundled as never, true)).toBe("codex");
  });
});
