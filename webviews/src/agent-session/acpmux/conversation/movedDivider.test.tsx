// l10n-allow-file: test fixture move lines (acpmux writes them), not shipped UI.
// A chat acpmux moved to another machine shows one divider where the move happened (Leo,
// 2026-12-01: "thsi is the handoff state we need"); before, its `moved` record drew nothing.
import { expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { AcpmuxDirectClient, movedOf, type EventRecord } from "../direct";
import type { AcpmuxSnapshot } from "../model";
import { MovedDivider } from "./MovedDivider";

const SESSION = "moved-chat";

function replay(events: EventRecord[]): AcpmuxSnapshot {
  let snapshot: AcpmuxSnapshot | undefined;
  const client = AcpmuxDirectClient.replay(SESSION, events, (next) => (snapshot = next));
  try {
    client.seekReplay(events.at(-1)!.seq);
  } finally {
    client.close();
  }
  return snapshot!;
}

test("a moved record draws one divider row between the turns, in acpmux's words", () => {
  const events: EventRecord[] = [
    {
      seq: 1,
      at: 1_000,
      sessionId: SESSION,
      dir: "in",
      kind: "user_message",
      msg: { promptId: "p1", turnId: "t1", text: "hello" },
    },
    {
      seq: 2,
      at: 2_000,
      sessionId: SESSION,
      dir: "mux",
      kind: "turn_result",
      msg: { turnId: "t1", stopReason: "end_turn" },
    },
    {
      seq: 3,
      at: 3_000,
      sessionId: SESSION,
      dir: "mux",
      kind: "moved",
      msg: {
        text: "Moved to Cloud · Mac went to sleep",
        to: "Cloud",
        from: "cosmic-gray",
        why: "Mac went to sleep",
        moveId: "m1",
      },
    },
    {
      seq: 4,
      at: 4_000,
      sessionId: SESSION,
      dir: "in",
      kind: "user_message",
      msg: { promptId: "p2", turnId: "t2", text: "where are we" },
    },
  ];
  const rows = replay(events).rows;
  const moved = rows.filter((row) => row.kind === "moved");
  expect(moved).toHaveLength(1);
  expect(moved[0]!.moved).toEqual({ text: "Moved to Cloud · Mac went to sleep", to: "Cloud" });
  const at = rows.indexOf(moved[0]!);
  const users = rows.flatMap((row, index) => (row.kind === "user" ? [index] : []));
  expect(users.length).toBe(2);
  expect(users[0]! < at && at < users[1]!).toBe(true);
});

test("a record with no line draws nothing; a failed move keeps its failure", () => {
  expect(movedOf({})).toBeUndefined();
  expect(movedOf({ text: "  " })).toBeUndefined();
  expect(movedOf({ text: "Couldn't move to Cloud · no machine", to: "Cloud", failed: true })).toEqual({
    text: "Couldn't move to Cloud · no machine",
    to: "Cloud",
    failed: true,
  });
});

test("the divider is a separator with a cloud for Cloud and the failure mark for a failed move", () => {
  const cloud = renderToStaticMarkup(
    <MovedDivider moved={{ text: "Moved to Cloud · Mac went to sleep", to: "Cloud" }} />,
  );
  expect(cloud).toContain('role="separator"');
  expect(cloud).toContain("Moved to Cloud · Mac went to sleep");
  expect(cloud).not.toContain("data-failed");
  const failed = renderToStaticMarkup(<MovedDivider moved={{ text: "Couldn't move", to: "Cloud", failed: true }} />);
  expect(failed).toContain("data-failed");
});
