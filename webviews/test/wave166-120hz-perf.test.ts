import { describe, expect, test } from "bun:test";
import { renderInline, restoreCodes } from "../src/agent-session/acpmux/conversation/inlineMarkdown";
import {
  spawnedSessions,
  splitMentions,
  startedSessions,
  withStartedSessions,
} from "../src/agent-session/acpmux/started/startedSessions";
import { sourcePillTooltip, toggleViewedItem } from "../src/viewed-files";
import type { AcpmuxSessionEntry } from "../src/agent-session/acpmux/sessionList";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";

describe("Wave 166: 120Hz hot-path allocation cuts", () => {
  test("inlineMarkdown restoreCodes and renderInline preserve plain prose and code spans", () => {
    expect(restoreCodes("plain", {})).toBe("plain");
    expect(restoreCodes("a \uE0000\uE001 b \uE0001\uE001", { codes: ["foo", "bar"] })).toBe("a foo b bar");
    expect(renderInline("plain sentence")).toEqual(["plain sentence"]);
    const withCode = renderInline("use `alpha` here");
    expect(withCode.length).toBe(3);
  });

  test("startedSessions, spawnedSessions, withStartedSessions, and splitMentions stay exact", () => {
    const parentId = "parent-chat-0001";
    const entries: AcpmuxSessionEntry[] = [
      {
        sessionId: "child-2",
        title: "Second task",
        spawnedBy: parentId,
        startedBy: parentId,
        createdAt: 200,
        status: "idle",
        unread: true,
        stoppedAt: 300,
      },
      {
        sessionId: "child-1",
        title: "First task",
        spawnedBy: parentId,
        createdAt: 100,
        status: "running",
        doing: "Testing",
        doingTool: "bash",
        harness: "codex",
      },
      {
        sessionId: "child-archived",
        title: "Old",
        spawnedBy: parentId,
        archived: true,
        createdAt: 50,
        status: "idle",
      },
    ];

    const started = startedSessions(entries, parentId, { doing: true });
    expect(started.map((s) => s.sessionId)).toEqual(["child-1", "child-2"]);
    expect(started[0]!.doing).toBe("Testing");
    expect(started[0]!.doingTool).toBe("bash");
    expect(started[1]!.subsession).toBe(true);
    expect(started[1]!.unread).toBe(true);
    expect(started[1]!.stoppedAt).toBe(300);

    expect(spawnedSessions(entries, parentId).map((e) => e.sessionId)).toEqual(["child-2", "child-1"]);

    const rows: AcpmuxRow[] = [{ id: "u1", kind: "user", text: "hi", at: 50, version: 1 }];
    expect(withStartedSessions(rows, [])).toBe(rows);

    const parts = splitMentions("See First task and Second task.", [
      { text: "First task", sessionId: "child-1", title: "First task", state: "running" },
      { text: "Second task", sessionId: "child-2", title: "Second task", state: "idle" },
    ]);
    expect(parts.filter((p) => typeof p !== "string").length).toBe(2);
  });

  test("viewed-files sourcePillTooltip and toggleViewedItem handle stats and missing items cleanly", () => {
    expect(
      sourcePillTooltip({
        source: "Branch",
        stats: { added: "+10", deleted: "-4" },
        progress: { viewed: 1, total: 3 },
        template: "{viewed} of {total}",
      }),
    ).toBe("Branch: +10 -4 · 1 of 3");
    expect(
      sourcePillTooltip({
        source: "Branch",
        stats: { added: "+10" },
        progress: { viewed: 1, total: 3 },
        template: "{viewed} of {total}",
      }),
    ).toBe("Branch: +10 · 1 of 3");
    expect(
      sourcePillTooltip({
        source: "Branch",
        stats: null,
        progress: { viewed: 1, total: 3 },
        template: "{viewed} of {total}",
      }),
    ).toBe("Branch · 1 of 3");

    const toggledMissing = toggleViewedItem(
      [{ id: "f1", fileDiff: { name: "a.ts", hunks: [] }, collapsed: false, version: 1 }],
      new Map(),
      "missing",
    );
    expect(toggledMissing.change).toBeNull();
  });
});
