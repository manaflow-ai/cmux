import { expect, test } from "bun:test";
import path from "node:path";
import { holds } from "../src/gallery/frame/pendingCalls";
import { loadEntryRoots, touchedEntries } from "../scripts/gallery/touched";

// The UI preview worker shoots the entries touched.ts ranks first for a push. A change to the chat's loading
// mark used to rank no entry that holds a loading state (a warm reload answers at once), so an agent had to
// patch the product by hand to picture it (2026-12-16). The chat-loading scene covers those files: it ranks
// first, as the change's own entry, ahead of every other agent-pane entry the change reaches.
const SRC = path.resolve(import.meta.dir, "../src");
const acpmux = (file: string) => path.join(SRC, "agent-session/acpmux", file);

test.each([
  "PaneLoadingMark.tsx",
  "PaneMark.tsx",
  "paneMarkGeometry.ts",
  "paneLoadingTiming.ts",
  "transcript/transcriptLoading.ts",
])("a change to %s ranks the chat-loading scene first", async (file) => {
  const { entries, unloaded } = await loadEntryRoots([
    acpmux("ChatLoading.gallery.ts"),
    acpmux("PeerCopyBanner.gallery.ts"),
    acpmux("composer.gallery.ts"),
  ]);
  expect(unloaded).toEqual([]);
  // No host stylesheets: the ranking under test is the entry's own covers, and deriving the pane's sheets
  // bundles the whole pane (seconds), which is the host-stylesheet tier's business, not this.
  const { ranked } = touchedEntries(entries, [`webviews/src/agent-session/acpmux/${file}`], {
    paneStylesheets: () => [],
  });
  expect(ranked[0]).toMatchObject({ id: "agent-pane.chat-loading", tier: 0, why: "own" });
});

test("a held call never answers; the rest of the page's calls do", () => {
  expect(holds({ pendingCalls: ["ready"] }, "ready")).toBe(true);
  expect(holds({ pendingCalls: ["ready"] }, "project.list")).toBe(false);
  expect(holds({}, "ready")).toBe(false);
  expect(holds({ pendingCalls: ["ready"] }, undefined)).toBe(false);
});

test("the scene holds each loading state it pictures", async () => {
  const { default: entry } = await import("../src/agent-session/acpmux/ChatLoading.gallery");
  expect(entry.variants.connecting!.pendingCalls).toEqual(["ready"]);
  expect(entry.variants.reading!.snapshot.chatRead).toBeUndefined();
  expect(entry.variants.reading!.snapshot.rows).toEqual([]);
  expect(entry.variants.loaded!.snapshot.chatRead).toBe(true);
});
