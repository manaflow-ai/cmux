import { describe, expect, test } from "vitest";
import { linkedSessionIds, linkedSessions } from "./sessionLineage";
import type { AcpmuxSessionEntry } from "./sessionList";

const session = (sessionId: string, links: Partial<AcpmuxSessionEntry> = {}): AcpmuxSessionEntry => ({
  sessionId,
  ...links,
});

describe("linkedSessionIds", () => {
  test("walks ancestors and descendants through every lineage field", () => {
    const sessions = [
      session("sibling", { parentId: "root" }),
      session("root"),
      session("fork", { parentId: "root" }),
      session("worker", { spawnedBy: "fork" }),
      session("lane", { reportsTo: "worker" }),
      session("subsession", { startedBy: "lane" }),
      session("unrelated", { parentId: "other" }),
    ];

    expect(linkedSessionIds(sessions, "root")).toEqual(["root", "sibling", "fork", "worker", "lane", "subsession"]);
  });

  test("ignores missing links and terminates on cycles", () => {
    const sessions = [
      session("a", { parentId: "b", reportsTo: "missing" }),
      session("b", { startedBy: "a" }),
      session("c", { spawnedBy: "b" }),
    ];

    expect(linkedSessionIds(sessions, "a")).toEqual(["a", "b", "c"]);
    expect(linkedSessionIds(sessions, "missing")).toEqual([]);
  });

  test("returns no duplicate ids when a chat has multiple links to one peer", () => {
    const sessions = [session("root"), session("child", { parentId: "root", spawnedBy: "root" })];
    expect(linkedSessionIds(sessions, "root")).toEqual(["root", "child"]);
  });
});

test("linkedSessions returns entries in traversal order", () => {
  const sessions = [session("child", { parentId: "root" }), session("root")];
  expect(linkedSessions(sessions, "root").map((entry) => entry.sessionId)).toEqual(["root", "child"]);
});
