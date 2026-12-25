import { describe, expect, test } from "bun:test";
import { messagePreview } from "../src/agent-session/acpmux/conversation/incomingMessage";
import { decisionIds, nextStepAsk } from "../src/agent-session/acpmux/conversation/nextStepAsk";
import { treeText, valueTree } from "../src/agent-session/acpmux/conversation/valueTree";
import { recentSessions, recentTop, recentTopBySort } from "../src/agent-session/acpmux/newTabModel";
import { isQuietReply } from "../src/agent-session/acpmux/conversation/backgroundTurns";
import { laneNotice } from "../src/agent-session/acpmux/conversation/laneReport";
import type { AcpmuxSessionEntry } from "../src/agent-session/acpmux/sessionList";

describe("wave 56: incomingMessage.messagePreview streaming & lazy defs parity", () => {
  test("handles mark-only first lines before reference links, fenced defs, autolinks, and GitHub URLs", () => {
    // Mark-only line 0 must NOT poison lazy `defined` collection for line 1's `[docs]` reference!
    const markFirst =
      "**   **\nSee [the guide][docs] for details.\n```md\n[fenced]: https://ignored.example\n```\n[docs]: https://example.com/docs\n";
    expect(messagePreview(markFirst)).toBe("See the guide for details.");

    // Fenced reference definition is ignored; undefined reference stays literal
    const fencedDef = "See [fenced] link\n```\n[fenced]: https://example.com\n```";
    expect(messagePreview(fencedDef)).toBe("See [fenced] link");

    // Autolinks, GitHub URLs, and inline emphasis
    expect(
      messagePreview("## **Shipped** https://github.com/manaflow-ai/cmux/pull/87395 and <https://example.com>"),
    ).toBe("Shipped manaflow-ai/cmux#87395 and https://example.com");

    // Code block first line
    expect(messagePreview("```ts\n\nconst x = 42;\n```")).toBe("const x = 42;");
  });
});

describe("wave 56: nextStepAsk & decisionIds prefilter parity", () => {
  test("rejects untagged prose with brackets and parses tagged asks with options or yes/no", () => {
    expect(nextStepAsk("Updated [file.ts](https://example.com) and arr[0]. Looks good?")).toBeUndefined();
    expect(decisionIds("no decision ids here")).toEqual([]);
    expect(decisionIds("Approved D-ABCDEF12 and d-012345")).toEqual(["d-abcdef12", "d-012345"]);

    const ask = nextStepAsk("Summary line.\n\n[outward] Should I publish this?\n- Ship now\n- Wait\n");
    expect(ask).toMatchObject({
      tag: "outward",
      question: "Should I publish this?",
      options: [{ label: "Ship now" }, { label: "Wait" }],
      rest: "Summary line.",
    });

    // Tagged line inside a code fence is ignored
    expect(nextStepAsk("```\n[outward] Should I publish?\n```")).toBeUndefined();
  });
});

describe("wave 56: valueTree & treeText streaming parity", () => {
  test("formats scalars, empty records/arrays, nested objects, multiline strings, and respects MAX_LINES", () => {
    const tree = valueTree({
      ok: true,
      emptyObj: {},
      emptyArr: [],
      list: [{ id: "a", count: 1 }, "plain"],
      multi: "line1\nline2\n",
    });
    expect(treeText(tree)).toBe(
      [
        "ok: true",
        "emptyObj: {}",
        "emptyArr: []",
        "list:",
        "  - id: a",
        "    count: 1",
        "  - plain",
        "multi:",
        "  line1",
        "  line2",
      ].join("\n"),
    );

    // Huge multiline string stops cleanly at MAX_LINES with ellipsis
    const huge = valueTree({ log: Array.from({ length: 2500 }, (_, i) => `row ${i}`).join("\n") });
    expect(huge.at(-1)).toEqual([{ text: "…" }]);
  });
});

describe("wave 56: newTabModel single-pass recentSessions & recentTop parity", () => {
  test("matches recentTopBySort oracle and preserves parent-folding and arrival tie-breaks", () => {
    const sessions: AcpmuxSessionEntry[] = [
      {
        sessionId: "p1",
        title: "P1",
        status: "idle",
        indicator: "idle",
        updatedAt: 200,
        archived: false,
        side: false,
        unsent: false,
      } as unknown as AcpmuxSessionEntry,
      {
        sessionId: "c1",
        title: "C1",
        status: "idle",
        indicator: "idle",
        updatedAt: 250,
        spawnedBy: "p1",
        archived: false,
        side: false,
        unsent: false,
      } as unknown as AcpmuxSessionEntry,
      {
        sessionId: "c2",
        title: "C2",
        status: "waiting",
        indicator: "input",
        updatedAt: 150,
        spawnedBy: "p1",
        archived: false,
        side: false,
        unsent: false,
      } as unknown as AcpmuxSessionEntry,
      {
        sessionId: "p2",
        title: "P2",
        status: "idle",
        indicator: "idle",
        updatedAt: 180,
        archived: false,
        side: false,
        unsent: false,
      } as unknown as AcpmuxSessionEntry,
      {
        sessionId: "orphan",
        title: "Orphan",
        status: "idle",
        indicator: "idle",
        updatedAt: 300,
        spawnedBy: "missing",
        archived: false,
        side: false,
        unsent: false,
      } as unknown as AcpmuxSessionEntry,
    ];

    expect(recentTop(sessions, 3)).toEqual(recentTopBySort(sessions, 3));
    expect(recentTop(sessions, 10)).toEqual(recentTopBySort(sessions, 10));
    expect(recentTop(sessions, 0)).toEqual(recentTopBySort(sessions, 0));

    // c2 waits for input (unfolded -> first), orphan's parent is absent (unfolded -> second), p1 (third), c1 is folded under p1!
    expect(recentSessions(sessions, 3, true).map((s) => s.sessionId)).toEqual(["c2", "orphan", "p1"]);
    expect(recentSessions(sessions, 3, false).map((s) => s.sessionId)).toEqual(["c2", "orphan", "c1"]);
  });
});

describe("wave 56: backgroundTurns.isQuietReply code-point & newline parity", () => {
  test("counts astral code points accurately and rejects questions, links, and multi-line replies", () => {
    expect(isQuietReply("")).toBe(true);
    expect(isQuietReply("   \n  ")).toBe(true);
    expect(isQuietReply("  All checks passed.  ")).toBe(true);
    expect(isQuietReply("Done?\n")).toBe(false);
    expect(isQuietReply("See https://example.com")).toBe(false);
    expect(isQuietReply("Line 1\nLine 2")).toBe(false);
    expect(isQuietReply("Line 1\n\nLine 2")).toBe(false);
    expect(isQuietReply("😀".repeat(160))).toBe(true);
    expect(isQuietReply("😀".repeat(161))).toBe(false);
    expect(isQuietReply("a".repeat(160))).toBe(true);
    expect(isQuietReply("a".repeat(161))).toBe(false);
  });
});

describe("wave 56: laneReport single-pass reportNotice parity", () => {
  test("parses legacy verdict with P1/P2/P3 counts and new-format turn reports identically", () => {
    const legacy = [
      "[reviewer] lane report: turn 2 ended, idle.",
      "Review (check): BLOCK at 0123456789abcdef0123456789abcdef01234567",
      "[P1] First bug",
      "[P1] Second bug",
      "[P3] Minor note",
      "Session: sess_1",
    ].join("\n");
    expect(laneNotice({ name: "reviewer", text: legacy, raw: legacy })).toMatchObject({
      kind: "report",
      verdict: "BLOCK",
      preview: "BLOCK at 0123456789ab · 2 P1, 1 P3",
      details: "Session: sess_1",
    });

    const modern =
      "[worker] Shipped wave 56 · turn 3, blocked: waiting on CI\nShipped wave 56\nDetails line\nSession: sess_2";
    expect(laneNotice({ name: "worker", text: modern, raw: modern, report: true })).toMatchObject({
      kind: "report",
      preview: "Shipped wave 56",
      body: "Blocked: waiting on CI.\nDetails line",
      details: "Session: sess_2",
    });
  });
});
