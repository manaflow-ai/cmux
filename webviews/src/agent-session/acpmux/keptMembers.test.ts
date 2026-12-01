// l10n-allow-file: fixture reply text, not shipped UI.
// A member the client republishes with equal data keeps the drawn object (paneSnapshotLane.ts
// `keepDrawnMembers`); the client's later snapshots read as that object (`KeptMembers`), so a streamed
// chunk still takes the one-row path. Without it, every chunk after such a republish differed from the
// drawn snapshot by identity and redrew the whole pane: 86 of 161 pane draws in the composer typing
// bench's WebKit L1 window. Leo: "especially the fucking typing-related speed ones".
import { expect, test } from "bun:test";
import type { AcpmuxRow, AcpmuxSnapshot } from "../../chat/transcript/model";
import { KeptMembers, keepDrawnMembers } from "./paneSnapshotLane";
import { drewStreamingRow } from "../../chat/transcript/streamingRow";
import { streamedOnly } from "./streamedOnly";

const prompt: AcpmuxRow = { id: "user-1", version: 1, at: 0, kind: "user", text: "run the tests" };
const reply = (text: string, version = 1): AcpmuxRow => ({
  id: "assistant-1",
  version,
  at: 2,
  kind: "assistant",
  text,
  streaming: true,
});
const snapshot = (rows: AcpmuxRow[], members: { queue: unknown[]; permissionGroups: unknown }): AcpmuxSnapshot =>
  ({ type: "snapshot", protocolVersion: 1, rows, ...members }) as unknown as AcpmuxSnapshot;
const groups = () => ({ supported: true, groups: [], chatAllowance: false });

test("a chunk after the client republished equal members takes the one-row path", () => {
  const kept = new KeptMembers();
  const first = snapshot([prompt, reply("Running")], { queue: [], permissionGroups: groups() });
  // The client publishes new objects with the same data along with another change (a new row).
  const republished = snapshot([prompt, reply("Running", 2), { ...prompt, id: "user-2" }], {
    queue: [],
    permissionGroups: groups(),
  });
  const drawn = keepDrawnMembers(first, kept.adopt(republished), kept);
  expect(drawn.queue).toBe(first.queue);
  expect(drawn.permissionGroups).toBe(first.permissionGroups);
  drewStreamingRow("assistant-1", "Running");
  // The next chunk holds the client's objects, not the drawn ones.
  const chunk = { ...republished, rows: [prompt, reply("Running the", 3), republished.rows[2]!] } as AcpmuxSnapshot;
  expect(streamedOnly(drawn, chunk)).toBe(-1);
  expect(streamedOnly(drawn, kept.adopt(chunk))).toBe(1);
});

test("a member the client changed since reads as the client's", () => {
  const kept = new KeptMembers();
  const first = snapshot([prompt], { queue: [], permissionGroups: groups() });
  const again = snapshot([prompt], { queue: [], permissionGroups: groups() });
  keepDrawnMembers(first, again, kept);
  const changed = snapshot([prompt], { queue: [{ id: "q1", prompt: "next" }], permissionGroups: groups() });
  const read = kept.adopt(changed);
  expect(read.queue).toBe(changed.queue);
  expect(read.permissionGroups).toBe(changed.permissionGroups);
  // An unchanged snapshot is returned as is.
  expect(kept.adopt(first)).toBe(first);
});
