import { describe, expect, it } from "bun:test";
import { readCloudConfirms } from "../src/agent-session/acpmux/cloudErgonomics/confirms";
import { cmuxLinkTarget } from "../src/agent-session/acpmux/conversation/cmuxLinks";
import {
  commonDirectory,
  diffHunks,
  diffLines,
  editPatch,
  hunkKey,
  hunkPatch,
  lastChange,
  splitLines,
  toolFiles,
  turnFiles,
  turnPathsOnly,
  turnRows,
} from "../src/agent-session/acpmux/diff";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import {
  customRecency,
  liveMatches,
  plainWords,
  recencyOf,
  recencyOnly,
  withRecency,
} from "../src/agent-session/acpmux/newtab/chatQueryTerms";
import {
  foldedScore,
  omnibarActions,
  omnibarContext,
  omnibarProfiles,
  omnibarRows,
} from "../src/agent-session/acpmux/omnibar";
import { contextBreakdown } from "../src/agent-session/acpmux/session-info/contextSectionModel";

describe("TS/Web Wave #62 parity & edge cases", () => {
  describe("acpmux/diff: O(D^2) myers trace, zero-split commonDirectory & single-pass helpers", () => {
    it("handles CRLF/LF splitLines, identical files, multi-hunk diffs, and unified patches", () => {
      expect(splitLines("a\r\nb\r\n")).toEqual(["a", "b"]);
      expect(splitLines("a\nb\n")).toEqual(["a", "b"]);
      expect(diffHunks(diffLines("same\nline\n", "same\nline\n"))).toEqual([]);

      const oldText = Array.from({ length: 20 }, (_, i) => `line ${i + 1}`).join("\n") + "\n";
      const newText =
        Array.from({ length: 20 }, (_, i) =>
          i === 2 ? "line 3 edited" : i === 15 ? "line 16 edited" : `line ${i + 1}`,
        ).join("\n") + "\n";
      const hunks = diffHunks(diffLines(oldText, newText));
      expect(hunks).toHaveLength(2);
      expect(hunks[0]!.lines.some((l) => l.type === "del" && l.text === "line 3")).toBe(true);
      expect(hunks[1]!.lines.some((l) => l.type === "add" && l.text === "line 16 edited")).toBe(true);

      const files = toolFiles([
        {
          id: "tool_1",
          title: "Edit",
          kind: "edit",
          status: "completed",
          diffs: [{ path: "/repo/src/a.ts", oldText, newText }],
        },
        {
          id: "tool_1",
          title: "Edit",
          kind: "edit",
          status: "completed",
          diffs: [{ path: "/repo/src/a.ts", oldText: "x\n", newText: "y\n", line: 10 }],
        },
      ]);
      expect(files).toHaveLength(1);
      expect(files[0]!.displayPath).toBe("a.ts");
      expect(hunkKey(files[0]!, 1, 0)).toBe("tool_1\u0000/repo/src/a.ts\u00001\u00000");
      expect(editPatch(files[0]!, files[0]!.edits[0]!)).toContain("diff --git a/a.ts b/a.ts");
      expect(hunkPatch(files[0]!, files[0]!.edits[1]!, files[0]!.edits[1]!.hunks[0]!)).toContain("@@ -10,1 +10,1 @@");
    });

    it("computes commonDirectory across root, nested, partial-segment, and flat paths", () => {
      expect(commonDirectory([])).toBe("");
      expect(commonDirectory(["a.ts", "b.ts"])).toBe("");
      expect(commonDirectory(["/a.ts", "/b.ts"])).toBe("/");
      expect(commonDirectory(["/a/b.ts", "/a/c.ts"])).toBe("/a/");
      expect(commonDirectory(["src/a/x.ts", "src/ab/y.ts"])).toBe("src/");
      expect(commonDirectory(["src/a/x.ts", "src/a"])).toBe("src/");
      expect(commonDirectory(["a//b.ts", "a//c.ts"])).toBe("a//");
    });

    it("locates lastChange, turnRows, turnFiles, and turnPathsOnly without array copies", () => {
      const rows: AcpmuxRow[] = [
        { id: "u1", version: 1, at: 1, kind: "user", text: "go" },
        {
          id: "a1",
          version: 1,
          at: 2,
          kind: "activity",
          items: [
            {
              kind: "tool",
              text: "edit",
              tool: {
                id: "t1",
                title: "Edit",
                kind: "edit",
                status: "completed",
                diffs: [{ path: "src/foo.ts", canonical: "/repo/src/foo.ts", oldText: "a\n", newText: "b\n" }],
              },
            },
          ],
        },
        { id: "u2", version: 1, at: 3, kind: "user", text: "again" },
        {
          id: "a2",
          version: 1,
          at: 4,
          kind: "activity",
          items: [
            {
              kind: "tool",
              text: "edit",
              tool: {
                id: "t2",
                title: "Edit",
                kind: "edit",
                status: "completed",
                diffs: [{ path: "./src/foo.ts", canonical: "/repo/src/foo.ts", oldText: "b\n", newText: "c\n" }],
              },
            },
          ],
        },
      ];
      expect(turnRows(rows, "a2").map((r) => r.id)).toEqual(["u2", "a2"]);
      expect(turnFiles(turnRows(rows, "a2")).map((f) => f.path)).toEqual(["./src/foo.ts"]);
      expect(lastChange(rows, "src/foo.ts")).toEqual({ rowId: "a2", path: "./src/foo.ts" });
      expect(turnPathsOnly(rows)).toEqual([]);
    });
  });

  describe("acpmux/omnibar: ASCII foldedScore, lazy omnibarRows & capped omnibarContext", () => {
    it("matches word boundaries across ASCII and Unicode whitespace and scores/caps omnibar rows", () => {
      expect(foldedScore("bar", "bar baz")).toBe(3);
      expect(foldedScore("bar", "foo/bar")).toBe(2);
      expect(foldedScore("bar", "foo\u00A0bar")).toBe(2);
      expect(foldedScore("bar", "foobar")).toBe(1);
      expect(foldedScore("zzz", "foobar")).toBe(0);

      const ctx = omnibarContext({
        tabs: [
          { id: "t1", kind: "browser", title: "about:blank" },
          {
            id: "t2",
            kind: "agent",
            title: "Perf Wave",
            workspace: "main",
            detail: "cmux",
            icon: "data:image/png;base64,x",
          },
          { id: "t2", kind: "agent", title: "Duplicate" },
        ],
        workspaces: [{ id: "w1", name: "Main Workspace", detail: "/repo" }],
        folders: ["/Users/dev/perf-repo"],
        commands: ["bun test"],
        history: [{ url: "https://www.example.com/perf", title: "Example" }],
        uses: { "tab:t2": 5, bad: -1 },
        profiles: [
          { id: "p1", name: "Work", color: "blue" },
          { id: "p1", name: "Dup" },
        ],
        actions: [{ id: "a1", title: "Open", keywords: ["go"], keycaps: ["⌘", "O"] }],
      })!;
      expect(ctx.tabs).toHaveLength(1);
      expect(ctx.uses).toEqual({ "tab:t2": 5 });
      expect(omnibarProfiles(ctx.profiles)).toHaveLength(1);
      expect(omnibarActions(ctx.actions)).toHaveLength(1);

      const emptyRows = omnibarRows("", "agent", ctx);
      expect(emptyRows[0]).toMatchObject({ type: "tab", id: "t2", detail: "main · cmux" });

      const typedRows = omnibarRows("perf", "browser", ctx);
      expect(typedRows[0]).toEqual({ type: "open", text: "perf" });
      expect(typedRows[typedRows.length - 1]).toEqual({ type: "ask", text: "perf" });
      expect(typedRows.some((r) => r.type === "tab" && r.id === "t2")).toBe(true);
      expect(typedRows.some((r) => r.type === "history" && r.url === "https://www.example.com/perf")).toBe(true);
    });
  });

  describe("newtab/chatQueryTerms: compiled liveMatches & single-pass recency helpers", () => {
    it("handles recency precedence, custom recency, operator filtering, and quoted liveMatches", () => {
      expect(recencyOf("foo since:2d since:7d")).toBe("week");
      expect(customRecency("foo since:2d since:7d")).toBe(false);
      expect(customRecency("foo since:7d since:2d")).toBe(true);
      expect(withRecency("bug since:1d fix", "month")).toBe("bug fix since:30d");
      expect(plainWords('title:abc "Fix Bug" -noise since:7d')).toBe("fix bug");
      expect(recencyOnly("  since:7d  ")).toBe(true);
      expect(recencyOnly("since:7d bug")).toBe(false);

      const chat = { title: "Fix renderer bug #42", harness: "claude-code" };
      expect(liveMatches(chat, 'title:"renderer bug" harness:claude -broken since:7d')).toBe(true);
      expect(liveMatches(chat, "renderer -bug")).toBe(false);
      expect(liveMatches(chat, "renderer before:2026")).toBe(false);
      expect(liveMatches(chat, "renderer harness:codex")).toBe(false);
    });
  });

  describe("conversation/cmuxLinks: zero-regex split & deferred URLSearchParams", () => {
    it("parses app and web links including fragments, encoded ampersands, and rejects invalid forms", () => {
      expect(cmuxLinkTarget("cmux://workspace/ws_0123456789abcdef0123456789abcdef")).toEqual({
        kind: "workspace",
        id: "ws_0123456789abcdef0123456789abcdef",
      });
      expect(cmuxLinkTarget("cmux://session/abc?#turn-t1")).toEqual({
        kind: "session",
        session: "abc",
        turn: "t1",
      });
      expect(cmuxLinkTarget("cmux://session/abc#turn-1?foo=bar")).toBeUndefined();
      expect(cmuxLinkTarget("cmux://agent/claude/sess-1?host=mac1&amp;name=worker")).toEqual({
        kind: "agent",
        harness: "claude",
        session: "sess-1",
        host: "mac1",
        name: "worker",
        web: false,
      });
      expect(cmuxLinkTarget("https://cmux.com/en-US/deeplink/agent?session=s1&name=box#frag")).toEqual({
        kind: "agent",
        session: "s1",
        name: "box",
        web: true,
      });
      expect(cmuxLinkTarget("https://cmux.com/deeplink/agent")).toBeUndefined();
      expect(cmuxLinkTarget("https://github.com/org/repo")).toBeUndefined();
    });
  });

  describe("session-info/contextSectionModel: single-pass bucketing & zero-split tail", () => {
    it("orders used descending with hues/tones, preserves trailing-slash tail edge cases, and strips MCP prefixes", () => {
      const res = contextBreakdown({
        maxTokens: 100,
        categories: [
          { name: "Free", kind: "free", tokens: 20 },
          { name: "Skills", kind: "used", tokens: 10 },
          { id: "messages", name: "Messages", kind: "used", tokens: 60 },
          { name: "Deferred", kind: "deferred", tokens: 5 },
          { name: "Buffer", kind: "buffer", tokens: 10 },
        ],
        mcpTools: [{ name: "mcp__cmux__click", serverName: "cmux", tokens: 5 }],
        memoryFiles: [
          { path: "/a/b/note.md///", tokens: 3 },
          { path: "///", tokens: 1 },
        ],
        skills: [{ name: "review", tokens: 2 }],
      })!;
      expect(res.rows.map((r) => `${r.kind}:${r.name}:${r.tone ?? ""}:${r.hue ?? ""}`)).toEqual([
        "used:Messages:0:messages",
        "used:Skills:1:skills",
        "buffer:Buffer::",
        "free:Free::",
        "deferred:Deferred::",
      ]);
      expect(res.lists).toEqual([
        { id: "mcpTools", items: [{ name: "click", detail: "cmux", tokens: 5 }] },
        {
          id: "memoryFiles",
          items: [
            { name: "note.md", detail: "/a/b/note.md///", tokens: 3 },
            { name: "///", detail: "///", tokens: 1 },
          ],
        },
        { id: "skills", items: [{ name: "review", tokens: 2 }] },
      ]);
    });
  });

  describe("cloudErgonomics/confirms: precompiled patterns & O(N) Set lookup", () => {
    it("reads confirmedOps, clickRunsOps, and confirmGuards while ignoring line comments", () => {
      const swift = `
        static let cloud = PageDescriptor(
          // comment with (parens)
          confirmedOps: ["op.a": .sheet, "op.b": .sheet, "op.c": .sheet],
          clickRunsOps: ["op.b", "op.unknown"],
          confirmGuards: ["op.a": .irreversible, "op.c": .unknown]
        )
      `;
      expect(readCloudConfirms(swift)).toEqual({
        confirms_total: 2,
        confirms_guarding_nothing: 1,
        confirms_click_runs: 1,
        confirms: [
          { op: "op.a", guard: "irreversible" },
          { op: "op.c", guard: null },
        ],
      });
    });
  });
});
