import { describe, expect, test } from "bun:test";

import { TurnWindowCursors, windowReplyAsPage } from "./turnWindow";

describe("turn window cursors", () => {
  test("a read with no reply behind it names the seq in the daemon's form", () => {
    expect(new TurnWindowCursors().before("s", 4200)).toBe("w1.4200");
  });

  test("a reply's cursor chains the next read before its oldest record, per chat", () => {
    const cursors = new TurnWindowCursors();
    cursors.note("s", 3100, "w1.3099");
    expect(cursors.before("s", 3100)).toBe("w1.3099");
    expect(cursors.before("t", 3100)).toBe("w1.3100");
  });

  test("keeps a few cursors at most", () => {
    const cursors = new TurnWindowCursors();
    for (let seq = 1; seq <= 20; seq++) cursors.note("s", seq * 100, `c${seq}`);
    expect(cursors.before("s", 100)).toBe("w1.100");
    expect(cursors.before("s", 2000)).toBe("c20");
  });

  test("a null cursor ends older history; a string keeps the daemon's hasMore", () => {
    expect(windowReplyAsPage({ events: [], hasMore: true, cursor: null }).hasMore).toBe(false);
    expect(windowReplyAsPage({ events: [], hasMore: true, cursor: "w1.9" }).hasMore).toBe(true);
    const page = { events: [], hasMore: true };
    expect(windowReplyAsPage(page)).toBe(page);
  });
});
