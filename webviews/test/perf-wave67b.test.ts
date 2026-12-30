import { describe, expect, test } from "bun:test";
import {
  changedByTools,
  namesCheckpointFile,
  outsideRepository,
  readTurnCheckpoint,
  turnCounts,
  turnDisplay,
} from "../src/agent-session/acpmux/changes/turnCheckpoint";
import { laneNotice } from "../src/agent-session/acpmux/conversation/laneReport";
import { dedupeReferences, fenceStep } from "../src/agent-session/acpmux/conversation/messageRefs";
import { anchorAt, applyDictation } from "../src/agent-session/acpmux/dictationText";
import type { TurnFile } from "../src/agent-session/acpmux/diff";
import { classifyNewTabInput, containsPairingLink, newTabURL } from "../src/agent-session/acpmux/newTabIntent";
import {
  customRecency,
  liveMatches,
  plainWords,
  recencyOf,
  recencyOnly,
  withRecency,
} from "../src/agent-session/acpmux/newtab/chatQueryTerms";
import { isPullRequestCommand, shellCommands } from "../src/agent-session/acpmux/summary/shellCommands";

describe("wave 67b: pure-TS acpmux hot-path parity", () => {
  describe("newTabIntent", () => {
    test("containsPairingLink matches case-insensitively with or without //", () => {
      expect(containsPairingLink("cmux-vnc://pair?room=a&secret=b")).toBe(true);
      expect(containsPairingLink("CMUX-VNC:PAIR?room=a")).toBe(true);
      expect(containsPairingLink("prefix cmux-vnc://Pair?x=1 suffix")).toBe(true);
      expect(containsPairingLink("https://github.com/manaflow-ai/cmux")).toBe(false);
      expect(containsPairingLink("localhost:3000")).toBe(false);
      expect(containsPairingLink("cmux-vnc://other")).toBe(false);
      expect(containsPairingLink("short:pair")).toBe(false);
    });

    test("classifies URLs, IPv4/IPv6, intranet names, file paths, commands, and prompts", () => {
      const commands = new Set(["resume", "model", "cmux:chat"]);
      expect(classifyNewTabInput("")).toEqual({ kind: "none" });
      expect(classifyNewTabInput("  !git status  ")).toEqual({ kind: "terminal", command: "git status" });
      expect(classifyNewTabInput("https://example.com/a b")).toEqual({
        kind: "url",
        url: "https://example.com/a%20b",
      });
      expect(classifyNewTabInput("https://example.com/a\u00a0b")).toEqual({
        kind: "prompt",
        text: "https://example.com/a\u00a0b",
      });
      expect(classifyNewTabInput("127.0.0.1:8080")).toEqual({ kind: "url", url: "http://127.0.0.1:8080" });
      expect(classifyNewTabInput("127.0.0.256:8080")).toEqual({ kind: "url", url: "https://127.0.0.256:8080" });
      expect(classifyNewTabInput("192.168.1.10")).toEqual({ kind: "url", url: "http://192.168.1.10" });
      expect(classifyNewTabInput("172.16.0.1")).toEqual({ kind: "url", url: "http://172.16.0.1" });
      expect(classifyNewTabInput("100.64.1.2")).toEqual({ kind: "url", url: "http://100.64.1.2" });
      expect(classifyNewTabInput("[fc00::1]:8080")).toEqual({ kind: "url", url: "http://[fc00::1]:8080" });
      expect(classifyNewTabInput("[fe80::1]/status")).toEqual({ kind: "url", url: "http://[fe80::1]/status" });
      expect(classifyNewTabInput("devbox.local/app")).toEqual({ kind: "url", url: "http://devbox.local/app" });
      expect(classifyNewTabInput("xn--nxasmq6b.com")).toEqual({ kind: "url", url: "https://xn--nxasmq6b.com" });
      expect(classifyNewTabInput("münchen.de")).toEqual({ kind: "url", url: "https://münchen.de" });
      expect(classifyNewTabInput("README.md")).toEqual({ kind: "prompt", text: "README.md" });
      expect(classifyNewTabInput("WWW.readme.md")).toEqual({ kind: "url", url: "https://WWW.readme.md" });
      expect(classifyNewTabInput("/Users/alice/My Notes.txt")).toEqual({
        kind: "url",
        url: "file:///Users/alice/My%20Notes.txt",
      });
      expect(classifyNewTabInput("/Users/alice/notes.txt")).toEqual({
        kind: "url",
        url: "file:///Users/alice/notes.txt",
      });
      expect(classifyNewTabInput("~/docs/plan.md", { home: "/Users/alice" })).toEqual({
        kind: "url",
        url: "file:///Users/alice/docs/plan.md",
      });
      expect(classifyNewTabInput("/model", { commands })).toEqual({ kind: "prompt", text: "/model" });
      expect(classifyNewTabInput("/cmux:chat hi", { commands })).toEqual({ kind: "prompt", text: "/cmux:chat hi" });
      expect(newTabURL("ABOUT:Version")).toBe("chrome://version/");
      expect(newTabURL("about:blank")).toBe("about:blank");
      expect(newTabURL("about:srcdoc")).toBeUndefined();
      expect(newTabURL("CHROME://Extensions?id=abc")).toBe("chrome://extensions/?id=abc");
      expect(newTabURL("https://user@example.com:8443/path")).toBe("https://user@example.com:8443/path");
      expect(newTabURL("https://user@:8443/path")).toBeUndefined();
    });
  });

  describe("laneReport", () => {
    test("parses modern and legacy lane reports with deduplicated body and plain details", () => {
      const modern = laneNotice({
        name: "worker-1",
        text: "[worker-1] Finished refactor · turn 3, blocked: waiting on schema\nFinished refactor\nAdded full test coverage.\nSession: s1\nCommits named: abcdef123456\n(acpmux sends this automatically)",
        raw: "",
        details: { session: "s1", commits: ["abcdef123456", "123456abcdef"], empty: [], flag: false, count: 2 },
        sessionId: "s1",
        report: true,
      });
      expect(modern).toEqual({
        kind: "report",
        preview: "Finished refactor",
        body: "Blocked: waiting on schema.\nAdded full test coverage.",
        details: "Commits: abcdef123456 123456abcdef\ncount: 2",
      });

      const legacy = laneNotice({
        name: "reviewer",
        text: "[reviewer] Lane report: turn 2 ended, completed.\nReview (strict): FIX at 0123456789abcdef0123456789abcdef01234567\n[P1] Null dereference\n[P2] Missing cache eviction\n[P2] Extra allocation\nSession: s2",
        raw: "",
      });
      expect(legacy?.kind).toBe("report");
      expect(legacy?.verdict).toBe("FIX");
      expect(legacy?.preview).toBe("FIX at 0123456789ab · 1 P1, 2 P2");
      expect(legacy?.details).toBe("Session: s2");
    });

    test("parses multi-line quoted inbox threads and preserves structured senders", () => {
      const inbox = laneNotice({
        name: "inbox",
        text: [
          "New messages from other agents in 2 threads.",
          "- 2 new in topic:perf from alice, bob (self-declared, unauthenticated) (thread topic:perf)",
          "  > alice: First line",
          "  > continued line",
          "  >",
          "  > bob (self-declared, unauthenticated): Looks good",
          "- 1 new in pr:99 from carol: Rebased cleanly (thread from:carol/pr:99)",
        ].join("\n"),
        raw: "",
        noticeThreads: [{ id: "from:carol/pr:99", sender: "carol-verified" }],
      });
      expect(inbox?.kind).toBe("inbox");
      expect(inbox?.preview).toBe("carol-verified, bob");
      expect(inbox?.threads?.length).toBe(2);
      expect(inbox?.threads?.[0]?.sender).toBe("carol-verified");
      expect(inbox?.threads?.[1]?.messages).toEqual([
        { sender: "alice", text: "First line\ncontinued line\n" },
        { sender: "bob", text: "Looks good", unverified: true },
      ]);
      expect(inbox?.threads?.[1]?.unverified).toBe(true);
    });
  });

  describe("chatQueryTerms", () => {
    test("recency, plainWords, withRecency, recencyOnly, and liveMatches parity", () => {
      expect(recencyOf("hello since:1d since:30d")).toBe("month");
      expect(recencyOf("hello SINCE:7D")).toBe("week");
      expect(recencyOf("hello after:2026-01-01")).toBe("any");
      expect(customRecency("hello after:2026-01-01")).toBe(true);
      expect(customRecency("hello since:7d")).toBe(false);
      expect(withRecency("fix  bug  since:1d  auth", "week")).toBe("fix bug auth since:7d");
      expect(withRecency("since:7d", "any")).toBe("");
      expect(plainWords('harness:claude "Auth Flow" -wip --keep title:x')).toBe("auth flow --keep");
      expect(recencyOnly("  since:7d  after:2d ")).toBe(true);
      expect(recencyOnly("since:7d fix")).toBe(false);
      expect(recencyOnly("")).toBe(false);

      const chat = { title: "Fix Auth Flow on Safari", harness: "claude-code" };
      expect(liveMatches(chat, "")).toBe(true);
      expect(liveMatches(chat, 'harness:claude "auth flow" -wip since:7d')).toBe(true);
      expect(liveMatches(chat, "harness:claude -safari")).toBe(false);
      expect(liveMatches(chat, "in:webviews auth")).toBe(false);
      expect(liveMatches(chat, "before:2026-01-01 auth")).toBe(false);
      // Exercise bounded cache across > 64 distinct queries
      for (let i = 0; i < 80; i += 1) {
        expect(liveMatches({ title: `Item ${i}`, harness: "codex" }, `item ${i} harness:codex`)).toBe(true);
      }
    });
  });

  describe("messageRefs", () => {
    test("dedupes repeated refs with SHAs/brackets, respects code fences, and avoids backtracking", () => {
      expect(dedupeReferences("MERGED #23825 (4c656ea8) manaflow-ai/cmux#23825 — done", "manaflow-ai/cmux")).toBe(
        "MERGED #23825 (4c656ea8) — done",
      );
      expect(dedupeReferences("See #5 (manaflow-ai/cmux#5, abc1234, #5) next", "manaflow-ai/cmux")).toBe(
        "See #5 (abc1234) next",
      );
      expect(dedupeReferences("See #5 (#5 broke main)", "manaflow-ai/cmux")).toBe("See #5 (#5 broke main)");
      expect(dedupeReferences("```md\n#1 (#1)\n```\n#2 (#2)", "o/r")).toBe("```md\n#1 (#1)\n```\n#2");
      expect(fenceStep("plain text", undefined)).toEqual({ open: undefined, fenced: false });
      expect(fenceStep("  ```ts", undefined)).toEqual({ open: "```", fenced: true });
      expect(fenceStep("  ````  ", "```")).toEqual({ open: undefined, fenced: true });
      expect(fenceStep("  ``` extra", "```")).toEqual({ open: "```", fenced: true });

      // Adversarial long hex chain that used to trigger regex backtracking
      const adversarial = `#1 ${"abcdef01 ".repeat(60)}${"a".repeat(45)} #1`;
      expect(dedupeReferences(adversarial, "o/r")).toBe(adversarial);
    });
  });

  describe("dictationText", () => {
    test("handles streaming splice, cancel restore, edits before/after, handover, and CJK scripts", () => {
      const p0 = { value: "Hello world", selectionStart: 5, selectionEnd: 5 };
      const s1 = applyDictation(p0, null, { state: "listening", text: "dear", level: 0.5, cancelled: false })!;
      expect(s1.value).toBe("Hello dear world");
      expect(s1.selectionStart).toBe(10);
      expect(s1.anchor?.tail).toBe(0);

      // Edit before the session words moves anchor cleanly
      const editedBefore = { value: "Hey, Hello dear world", selectionStart: 15, selectionEnd: 15 };
      const s2 = applyDictation(editedBefore, s1.anchor, {
        state: "listening",
        text: "dear friend",
        level: 0.5,
        cancelled: false,
      })!;
      expect(s2.value).toBe("Hey, Hello dear friend world");

      // Cancel restores original text
      const cancelled = applyDictation(
        { value: s2.value, selectionStart: s2.selectionStart, selectionEnd: s2.selectionEnd },
        s2.anchor,
        { state: "idle", text: "", level: 0, cancelled: true },
      )!;
      expect(cancelled.value).toBe("Hey, Hello world");
      expect(cancelled.anchor).toBeNull();

      // Handover revision matching ("I'm" -> "I am")
      const aHanded = anchorAt({ value: "I'm going", selectionStart: 9, selectionEnd: 9 }, "I'm going");
      const revised = applyDictation({ value: "I'm going", selectionStart: 9, selectionEnd: 9 }, aHanded, {
        state: "listening",
        text: "I am going home now",
        level: 0.4,
        cancelled: false,
      })!;
      expect(revised.value).toBe("I'm going home now");

      // CJK unspaced grapheme handover
      const cjkAnchor = anchorAt({ value: "今日は天気", selectionStart: 5, selectionEnd: 5 }, "今日は天気");
      const cjkRev = applyDictation({ value: "今日は天気", selectionStart: 5, selectionEnd: 5 }, cjkAnchor, {
        state: "listening",
        text: "きょうは天気がいい",
        level: 0.4,
        cancelled: false,
      })!;
      expect(cjkRev.value).toBe("今日は天気がいい");
    });
  });

  describe("turnCheckpoint", () => {
    test("maps review keys, outside files, namesCheckpointFile, and turnCounts accurately", () => {
      expect(readTurnCheckpoint(null)).toEqual({ state: "missing" });
      expect(readTurnCheckpoint({ unsupported: true })).toEqual({ state: "unsupported" });

      const toolFiles: TurnFile[] = [
        {
          path: "/repo/src/a.ts",
          displayPath: "src/a.ts",
          canonical: "/repo/src/a.ts",
          edits: [
            {
              toolId: "tool-1",
              numbered: true,
              hunks: [
                {
                  lines: [
                    { type: "del", text: "const x = 1;", oldLine: 2 },
                    { type: "add", text: "const x = 2;", newLine: 2 },
                  ],
                },
              ],
            },
          ],
          additions: 1,
          deletions: 1,
          created: false,
          deleted: false,
        },
        {
          path: "/tmp/external.txt",
          displayPath: "/tmp/external.txt",
          canonical: "/tmp/external.txt",
          edits: [],
          additions: 3,
          deletions: 0,
          created: true,
          deleted: false,
        },
      ];

      const load = readTurnCheckpoint({
        checkpoint_id: "cp-42",
        complete: true,
        diff: {
          root: "/repo",
          files: [
            {
              path: "src/a.ts",
              status: "modified",
              additions: 1,
              deletions: 1,
              patch: "@@ -2,1 +2,1 @@\n-const x = 1;\n+const x = 2;\n",
            },
            {
              path: "src/formatted.ts",
              status: "modified",
              additions: 2,
              deletions: 0,
              patch: "@@ -1,0 +1,2 @@\n+a\n+b\n",
            },
          ],
        },
      });
      expect(load.state).toBe("loaded");

      const display = turnDisplay(((k: string) => k) as never, toolFiles, load, false);
      expect(display.source).toBe("checkpoint");
      expect(display.files.length).toBe(3);
      expect(display.files[0]?.edits[0]?.toolId).toBe("checkpoint:cp-42");
      expect(display.files[0]?.edits[0]?.hunks[0]?.reviewKeys?.length).toBe(1);
      expect(display.files[0]?.outside).toBeUndefined();
      expect(display.files[1]?.outside).toBe(true);
      expect(display.files[2]?.path).toBe("/tmp/external.txt");

      const counts = turnCounts(toolFiles, load);
      expect(counts.additions).toBe(6);
      expect(counts.deletions).toBe(1);
      expect(counts.outside).toBe(true);

      expect(
        namesCheckpointFile(
          { path: "/private/tmp/repo/src/a.ts" },
          { path: "/tmp/repo/src/a.ts", displayPath: "src/a.ts" },
          "/tmp/repo/",
        ),
      ).toBe(true);
      expect(
        namesCheckpointFile(
          { path: "/other/src/a.ts" },
          { path: "/tmp/repo/src/a.ts", displayPath: "src/a.ts" },
          "/tmp/repo",
        ),
      ).toBe(false);
      expect(
        changedByTools({ path: "src/a.ts", displayPath: "src/a.ts" }, [{ path: "/Users/alice/repo/src/a.ts" }]),
      ).toBe(true);
      expect(outsideRepository(toolFiles, "/repo", display.files.slice(0, 2)).map((f) => f.path)).toEqual([
        "/tmp/external.txt",
      ]);
    });
  });

  describe("shellCommands", () => {
    test("extracts reachable commands across control flow and detects wrapped PR commands", () => {
      expect(shellCommands("false && echo skipped || echo ran")).toEqual(["false", "echo ran"]);
      expect(shellCommands("if true; then echo yes; else echo no; fi")).toEqual(["true", "echo yes"]);
      expect(shellCommands("for x in; do echo never; done; echo after")).toEqual(["echo after"]);
      expect(shellCommands("FOO=$(echo hi) && echo ok")).toEqual(["echo hi", "FOO= $()", "echo ok"]);
      expect(shellCommands("! false && echo ok")).toEqual(["! false", "echo ok"]);

      expect(isPullRequestCommand("gh pr create --title test")).toBe(true);
      expect(isPullRequestCommand("timeout --signal=TERM 30s env -u DEBUG FOO=1 /usr/local/bin/gh pr merge 1")).toBe(
        true,
      );
      expect(isPullRequestCommand("command -p -- glaeda-gh pr view")).toBe(true);
      expect(isPullRequestCommand("nohup -- gh-merge-green 123")).toBe(true);
      expect(isPullRequestCommand("timeout 60 echo gh pr create")).toBe(false);
      expect(isPullRequestCommand("timeout --bad-flag 60 gh pr create")).toBe(false);
      expect(isPullRequestCommand("env --bad-flag gh pr create")).toBe(false);
      expect(isPullRequestCommand("timeout notaduration gh pr create")).toBe(false);
    });
  });
});
