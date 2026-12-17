// Legacy Gemini CLI is never a harness of the composer's picker (Austin 2026-12-16: right after an
// update the Antigravity tab opened on Gemini CLI's bundled "Gemini 4 Neon" while `agy` was still
// being checked, "we never use gemini please").
import { expect, test } from "bun:test";
import { composerPickerEntries } from "./composerPickerEntries";
import type { AcpmuxSnapshot } from "./model";
import type { PickerCatalog } from "./modelCatalogData";

/// A launch moment: acpmux lists Gemini CLI (installed, its bundled models) and Antigravity, which is
/// still being checked and lists no model yet.
const snapshot = (harness?: string) =>
  ({
    type: "snapshot",
    protocolVersion: 1,
    rows: [],
    sessions: [],
    connection: "connected",
    origin: "local",
    isWorking: false,
    queue: [],
    catalog: [
      { id: "claude", name: "Claude Code", family: "claude", models: [{ id: "opus-5" }] },
      { id: "gemini", name: "Gemini CLI", family: "gemini", models: [{ id: "gemini-4-neon" }] },
      { id: "antigravity", name: "Antigravity", family: "gemini", models: [] },
    ],
    ...(harness ? { summary: { harness } } : {}),
    canLoadOlder: false,
  }) as unknown as AcpmuxSnapshot;

const catalog = {
  harnesses: [
    { id: "claude", name: "Claude Code", acpmuxHarness: "claude", models: [], pickable: true, installed: true },
    {
      id: "gemini",
      name: "Gemini CLI",
      acpmuxHarness: "gemini",
      models: [{ id: "gemini-4-neon", name: "Gemini 4 Neon" }],
      pickable: true,
      installed: true,
    },
    // The catalog's Gemini CLI row on a Mac without it: no acpmux harness behind it.
    { id: "gemini", name: "Gemini CLI", acpmuxHarness: null, models: [], pickable: true, installed: false },
    {
      id: "antigravity",
      name: "Antigravity",
      acpmuxHarness: "antigravity",
      models: [],
      pickable: true,
      installed: true,
      checking: true,
    },
  ],
} as unknown as PickerCatalog;

test("the picker never lists legacy Gemini CLI, before or after acpmux answers, on either catalog", () => {
  for (const listed of [false, true]) {
    const ids = composerPickerEntries(snapshot(), catalog, listed).map((entry) => entry.id);
    expect(ids).toEqual(["claude", "antigravity"]);
  }
  const fromAcpmux = composerPickerEntries(snapshot(), undefined).map((entry) => entry.id);
  expect(fromAcpmux).toEqual(["claude", "antigravity"]);
});

test("a chat left on Gemini CLI does not bring it back into the picker", () => {
  const ids = composerPickerEntries(snapshot("gemini"), catalog, true).map((entry) => entry.id);
  expect(ids).not.toContain("gemini");
});
