import { describe, expect, test } from "bun:test";
import {
  footnoteOrder,
  footnotePiece,
  inlineImages,
  parseMarkdown,
} from "../src/agent-session/acpmux/conversation/markdownModel";
import {
  createHelperLinkIndex,
  descendantSessions,
  helperReferences,
  type HelperLinkTarget,
} from "../src/agent-session/acpmux/conversation/helperLinks";
import { safeTail } from "../src/agent-session/acpmux/conversation/safeTail";
import { formatToolText } from "../src/agent-session/acpmux/conversation/toolResult";
import { heredocBodies, heredocMarkers, mainStep } from "../src/agent-session/acpmux/conversation/shellSteps";
import { IdleTracker, loadIdle } from "../src/agent-session/acpmux/jumpUp";
import type { AcpmuxSessionEntry } from "../src/agent-session/acpmux/sessionList";

describe("TS/Web Wave #50 parity & regressions", () => {
  test("markdownModel.parseMarkdown handles fences, tables, math, lists, footnotes, and wrapped refs", () => {
    const doc = [
      "# Title",
      "",
      "Wrapped ref cmux#",
      "87371 stays joined.",
      "01. Leading-zero ordered item interrupts paragraph",
      "2. Next ordered item",
      "  - [x] Nested done task",
      "\t- [ ] Tab-indented open task",
      "",
      "````md",
      "```ts",
      "const x = 1;",
      "```",
      "```` \u00a0",
      "",
      "| Col A | Col B |",
      "| :--- | ---: |",
      "| a\\|b | plain |",
      "",
      "> Quote 1",
      "  > Quote 2",
      "",
      "\\[",
      "x^2 + y^2 = z^2",
      "\\]",
      "",
      "[^note]: First line",
      "  continued line",
      "",
      "---",
    ].join("\r\n");

    const blocks = parseMarkdown(doc);
    expect(blocks.map((b) => b.type)).toEqual([
      "heading",
      "paragraph",
      "list",
      "code",
      "table",
      "blockquote",
      "math",
      "footnote",
      "hr",
    ]);
    expect(blocks[1]).toEqual({ type: "paragraph", text: "Wrapped ref cmux#87371 stays joined." });
    expect(blocks[3]).toEqual({ type: "code", lang: "md", code: "```ts\nconst x = 1;\n```" });
    expect(blocks[4]).toEqual({
      type: "table",
      align: ["left", "right"],
      header: ["Col A", "Col B"],
      rows: [["a|b", "plain"]],
    });
    expect(blocks[6]).toEqual({ type: "math", tex: "x^2 + y^2 = z^2" });
    expect(blocks[7]).toEqual({ type: "footnote", id: "note", text: "First line continued line" });

    // CommonMark tilde fence parity
    const cmBlocks = parseMarkdown("~~~py\nprint(1)\n~~~\n", { commonmark: true });
    expect(cmBlocks).toEqual([{ type: "code", lang: "py", code: "print(1)" }]);

    // Non-1 numbered line does not interrupt paragraph
    const paraNum = parseMarkdown("See card cmux#\n29613) for details");
    expect(paraNum).toEqual([{ type: "paragraph", text: "See card cmux#29613) for details" }]);
  });

  test("markdownModel.inlineImages and footnoteOrder/footnotePiece preserve exact semantics", () => {
    expect(inlineImages("Plain **bold** and [link](https://example.com) with `code`")).toEqual([]);
    const dataUrl = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAAB";
    expect(inlineImages(`Before **![dot](${dataUrl})** after`)).toEqual([{ src: dataUrl, alt: "dot" }]);
    expect(footnoteOrder("One [^a] then [^b] then [^a] and regex [^a-z] and `[^code]`")).toEqual(["a", "b"]);
    expect(footnotePiece("Closed `span` with [^x]\n")).toEqual({ ids: ["x"], sealed: true });
    expect(footnotePiece("Open `span with [^x]\n")).toEqual({ ids: [], sealed: false });
  });

  test("helperLinks prefix buckets preserve exact, compact UUID, ambiguity, and descendant BFS semantics", () => {
    const targets: HelperLinkTarget[] = [
      {
        id: "a1b2c3d4-1111-2222-3333-444444444444",
        kind: "subagent",
        label: "Worker A",
        ids: ["a1b2c3d4-1111-2222-3333-444444444444", "worker-alpha-1"],
        open: () => {},
      },
      {
        id: "a1b2c3d5-1111-2222-3333-555555555555",
        kind: "subagent",
        label: "Worker B",
        ids: ["a1b2c3d5-1111-2222-3333-555555555555", "worker-alpha-2"],
        open: () => {},
      },
      {
        id: "dead-beef-cafe-0001",
        kind: "subsession",
        label: "Session C",
        ids: ["dead-beef-cafe-0001", "short"],
        open: () => {},
      },
    ];
    const index = createHelperLinkIndex(targets);
    // Ambiguous 7-char prefix returns undefined; 8-char resolves uniquely
    expect(index.resolve("a1b2c3d")).toBeUndefined();
    expect(index.resolve("a1b2c3d4")?.label).toBe("Worker A");
    expect(index.resolve("a1b2c3d5")?.label).toBe("Worker B");
    // Compact hyphen-stripped UUID prefix resolves
    expect(index.resolve("deadbeefcafe")?.label).toBe("Session C");
    expect(index.resolve("deadbee")?.label).toBe("Session C");
    // Short exact match requires exactAnyLength
    expect(index.resolve("short")).toBeUndefined();
    expect(index.resolve("short", { exactAnyLength: true })?.label).toBe("Session C");
    // Short prose fast path
    expect(helperReferences("short", index)).toEqual([]);
    const refs = helperReferences("Check a1b2c3d4, deadbeefcafe, and worker-alpha-2 now.", index);
    expect(refs.map((r) => r.helper.label)).toEqual(["Worker A", "Session C", "Worker B"]);

    const sessions = [
      { sessionId: "root" },
      { sessionId: "c1", startedBy: "root", spawnedBy: "root" },
      { sessionId: "c2", spawnedBy: "root" },
      { sessionId: "g1", startedBy: "c1" },
      { sessionId: "cycle", startedBy: "g1" },
      { sessionId: "root", startedBy: "cycle" },
    ] as unknown as AcpmuxSessionEntry[];
    expect(descendantSessions(sessions, "root").map((s) => s.sessionId)).toEqual(["c1", "c2", "g1", "cycle"]);
  });

  test("safeTail holds partial fences, math, tables, links, <br, and closes open emphasis", () => {
    expect(safeTail("```ts\nconst x = 1;\n``")).toBe("```ts\nconst x = 1;");
    expect(safeTail("```ts\nconst x = 1;\n````")).toBe("```ts\nconst x = 1;\n");
    expect(safeTail("```ts\nconst x = 1;\n`code`")).toBe("```ts\nconst x = 1;\n`code`");
    expect(safeTail("```ts\nconst x = 1;\n  \u00a0")).toBe("```ts\nconst x = 1;");
    expect(safeTail("Hello **world")).toBe("Hello **world**");
    expect(safeTail("Hello `code")).toBe("Hello `code`");
    expect(safeTail("Hello *ital")).toBe("Hello *ital*");
    expect(safeTail("Line <br")).toBe("Line ");
    expect(safeTail("See [link](https://ex")).toBe("See ");
    expect(safeTail("Plain line*")).toBe("Plain line");
    expect(safeTail("Before\n$$\nx + y")).toBe("Before\n");
  });

  test("toolResult.formatToolText classifies logs, fenced markdown, and code identically", () => {
    const logOut = [
      "2026-12-20T12:00:00Z INFO starting server",
      "  at listen (server.ts:10:2)",
      "2026-12-20T12:00:01Z INFO ready",
    ].join("\n");
    expect(formatToolText(logOut).lang).toBe("text");

    const mdWithCodeFence = [
      "# Report",
      "",
      "```ts \u00a0",
      "export const x = 1;",
      "``` \u00a0",
      "",
      "- All green",
    ].join("\n");
    expect(formatToolText(mdWithCodeFence).lang).toBe("markdown");

    const rawCode = "export function add(a: number, b: number) {\n  return a + b;\n}";
    expect(formatToolText(rawCode).lang).toBe("text");
  });

  test("shellSteps skips heredoc re-parse when absent and preserves heredoc bodies when present", () => {
    const simple = mainStep("cd /repo && git status --short");
    expect(simple.step).toBe("git status --short");
    expect(simple.bodies).toEqual([]);
    expect(heredocBodies("echo hello <<< world")).toEqual([]);
    expect(heredocMarkers("echo hello <<< world")).toBe(0);

    const withDoc = mainStep("cat <<EOF\nline one\nEOF\necho done");
    expect(withDoc.step).toBe("cat <<EOF");
    expect(withDoc.bodies).toEqual(["line one"]);
    expect(withDoc.more).toBe(true);
    expect(heredocMarkers("cat <<EOF")).toBe(1);
  });

  test("jumpUp.IdleTracker deduplicates unchanged snapshots and persists actual transitions", () => {
    let writes = 0;
    const bag = new Map<string, string>();
    const store = {
      getItem: (k: string) => bag.get(k) ?? null,
      setItem: (k: string, v: string) => {
        writes += 1;
        bag.set(k, v);
      },
    };
    const tracker = new IdleTracker(() => store);
    tracker.open("chat-1", true);
    tracker.keepNow();
    expect(writes).toBe(0);

    tracker.scrolled({ rowId: "r1", offset: 12 });
    tracker.keepNow();
    expect(writes).toBe(1);

    // Repeating same scroll state does not write again
    tracker.scrolled({ rowId: "r1", offset: 12 });
    tracker.keepNow();
    expect(writes).toBe(1);

    // Changing offset writes again
    tracker.scrolled({ rowId: "r1", offset: 24 });
    tracker.keepNow();
    expect(writes).toBe(2);
    expect(loadIdle(store, "chat-1").read?.place).toEqual({ rowId: "r1", offset: 24 });

    // Non-finite numbers match JSON.stringify parity (both serialize to null)
    tracker.scrolled({ rowId: "r2", offset: Number.NaN });
    tracker.keepNow();
    expect(writes).toBe(3);
    tracker.scrolled({ rowId: "r2", offset: Number.POSITIVE_INFINITY });
    tracker.keepNow();
    expect(writes).toBe(3);
  });
});
