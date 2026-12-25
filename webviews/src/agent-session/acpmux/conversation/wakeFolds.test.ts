// A hidden chat's page let go (agents.hiddenChats.discard) keeps its open folds and says whether its
// composer holds a draft, through the wake state the host keeps (AgentPaneWakeState.swift).
import { expect, test } from "bun:test";
import {
  FOLD_AWAY_RESET_MS,
  foldsAfterTimeAway,
  readWakeFolds,
  WAKE_FOLD_LIMIT,
  wakeFolds,
  type PaneFolds,
} from "./wakeFolds";

/// The host keeps the answer as JSON (Codable) and hands it back with the next page's handshake.
const throughHost = (value: unknown): unknown => JSON.parse(JSON.stringify({ folds: value })).folds;

test("open folds come back on the page built again for the same chat", () => {
  const left: PaneFolds = {
    expanded: new Set(["worked-r1", "tool-r7", "subagents-2"]),
    opened: new Set(["subagents-2"]),
    viewToggles: new Map([
      ["thinking", new Set(["worked-r1"])],
      ["verbose", new Set<string>()],
    ]),
  };
  const back = readWakeFolds(throughHost(wakeFolds("s-1", left)), "s-1");
  expect(back).toBeDefined();
  expect([...(back?.expanded ?? [])]).toEqual(["worked-r1", "tool-r7", "subagents-2"]);
  expect([...(back?.opened ?? [])]).toEqual(["subagents-2"]);
  expect([...(back?.viewToggles.get("thinking") ?? [])]).toEqual(["worked-r1"]);
  expect(back?.viewToggles.has("verbose")).toBe(false);
});

test("another chat's folds, nothing open and malformed values give nothing back", () => {
  const folds = wakeFolds("s-1", { expanded: new Set(["tool-r1"]), opened: new Set(), viewToggles: new Map() });
  expect(readWakeFolds(throughHost(folds), "s-2")).toBeUndefined();
  expect(wakeFolds("s-1", { expanded: new Set(), opened: new Set(), viewToggles: new Map() })).toBeUndefined();
  expect(
    wakeFolds(undefined, { expanded: new Set(["tool-r1"]), opened: new Set(), viewToggles: new Map() }),
  ).toBeUndefined();
  expect(readWakeFolds("folds", "s-1")).toBeUndefined();
  const odd = readWakeFolds(
    { session: "s-1", expanded: ["tool-r1", 4, null], viewToggles: { sideways: ["x"] } },
    "s-1",
  );
  expect([...(odd?.expanded ?? [])]).toEqual(["tool-r1"]);
  expect(odd?.viewToggles.size).toBe(0);
});

test("a long chat keeps only its newest folds", () => {
  const many = Array.from({ length: WAKE_FOLD_LIMIT + 50 }, (_, index) => `tool-r${index}`);
  const folds = wakeFolds("s-1", { expanded: new Set(many), opened: new Set(), viewToggles: new Map() });
  expect(folds?.expanded?.length).toBe(WAKE_FOLD_LIMIT);
  expect(folds?.expanded?.[0]).toBe("tool-r50");
  expect(folds?.expanded?.at(-1)).toBe(`tool-r${WAKE_FOLD_LIMIT + 49}`);
  // A longer list from the host is bounded on the way back too.
  expect(readWakeFolds({ session: "s-1", expanded: many }, "s-1")?.expanded.size).toBe(WAKE_FOLD_LIMIT);
});

test("time away past FOLD_AWAY_RESET_MS closes stale expanded folds while keeping opened and viewToggles", () => {
  const leftAt = 1_000_000;
  const left: PaneFolds = {
    expanded: new Set(["worked-r1", "tool-r7"]),
    opened: new Set(["subagents-2"]),
    viewToggles: new Map([["thinking", new Set(["worked-r1"])]]),
  };
  const saved = throughHost(wakeFolds("s-1", left, leftAt));
  // Before the threshold, expanded folds stay open.
  const soon = readWakeFolds(saved, "s-1", leftAt + FOLD_AWAY_RESET_MS - 1);
  expect([...(soon?.expanded ?? [])]).toEqual(["worked-r1", "tool-r7"]);
  expect([...(soon?.opened ?? [])]).toEqual(["subagents-2"]);
  expect([...(soon?.viewToggles.get("thinking") ?? [])]).toEqual(["worked-r1"]);

  // At or after the threshold, manually-opened expanded folds close, while opened & viewToggles survive.
  const later = readWakeFolds(saved, "s-1", leftAt + FOLD_AWAY_RESET_MS);
  expect([...(later?.expanded ?? [])]).toEqual([]);
  expect([...(later?.opened ?? [])]).toEqual(["subagents-2"]);
  expect([...(later?.viewToggles.get("thinking") ?? [])]).toEqual(["worked-r1"]);

  // If only expanded folds were saved and they expired, nothing remains to restore.
  const expandedOnly = throughHost(
    wakeFolds("s-1", { expanded: new Set(["tool-r1"]), opened: new Set(), viewToggles: new Map() }, leftAt),
  );
  expect(readWakeFolds(expandedOnly, "s-1", leftAt + FOLD_AWAY_RESET_MS)).toBeUndefined();

  // Direct foldsAfterTimeAway helper respects threshold and undefined leftAt.
  expect(foldsAfterTimeAway(left, undefined, leftAt + FOLD_AWAY_RESET_MS * 2)).toBe(left);
  expect(foldsAfterTimeAway(left, leftAt, leftAt + FOLD_AWAY_RESET_MS - 10)).toBe(left);
  const reset = foldsAfterTimeAway(left, leftAt, leftAt + FOLD_AWAY_RESET_MS);
  expect(reset.expanded.size).toBe(0);
  expect(reset.opened).toBe(left.opened);
  expect(reset.viewToggles).toBe(left.viewToggles);
});
