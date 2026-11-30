// A snapshot the direct client sends again with nothing the pane draws changed redraws nothing
// (restart-to-chat goal, Leo: "after a relaunch of Leo's NEXT nightly, the open chat is drawn live
// within 600 ms"). The restored chat's open sent seven snapshots after the first; two held the same data
// as the one drawn (an unchanged emit, a status read listing the same peers) and each redrew the whole
// pane. Members that hold the same data keep the drawn objects, so a redraw rebuilds only what changed.
import { expect, test } from "bun:test";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import { keepDrawnMembers } from "../src/agent-session/acpmux/paneSnapshotLane";

const drawn = {
  sessionId: "s",
  connection: "connected",
  rows: [{ id: "a", kind: "assistant", text: "Done." }],
  peers: ["mac"],
  peerStates: { mac: "up" },
  queue: [],
} as unknown as AcpmuxSnapshot;
const copy = () => structuredClone(drawn) as AcpmuxSnapshot;

test("a snapshot that holds the same data as the drawn one is the drawn one", () => {
  expect(keepDrawnMembers(drawn, copy())).toBe(drawn);
  expect(keepDrawnMembers(drawn, { ...drawn })).toBe(drawn);
});

test("a changed member redraws and the unchanged ones keep the drawn objects", () => {
  const next = { ...copy(), connection: "attached" } as AcpmuxSnapshot;
  const kept = keepDrawnMembers(drawn, next);
  expect(kept).not.toBe(drawn);
  expect(kept.connection).toBe("attached");
  expect(kept.rows).toBe(drawn.rows);
  expect(kept.peers).toBe(drawn.peers);
  expect((kept as unknown as { peerStates: unknown }).peerStates).toBe(
    (drawn as unknown as { peerStates: unknown }).peerStates,
  );
});

test("a row's text that changed is a change", () => {
  const next = copy();
  (next.rows[0] as { text: string }).text = "Done!";
  const kept = keepDrawnMembers(drawn, next);
  expect(kept).not.toBe(drawn);
  expect(kept.rows).toBe(next.rows);
  expect(kept.peers).toBe(drawn.peers);
});

test("a member the next snapshot drops is a change", () => {
  const { peers: _gone, ...rest } = copy() as unknown as Record<string, unknown>;
  expect(keepDrawnMembers(drawn, rest as unknown as AcpmuxSnapshot)).not.toBe(drawn);
});
