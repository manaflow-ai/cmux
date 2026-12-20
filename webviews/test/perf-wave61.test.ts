import { describe, expect, it } from "bun:test";
import { deeplinks, spacedAfterDeeplink } from "../src/agent-session/acpmux/composer/deeplinks";
import {
  execWrapUp,
  isWrapUp,
  lastWrapUp,
  withoutWrapUp,
  wrapUpAsk,
} from "../src/agent-session/acpmux/conversation/wrapUp";
import type { AcpmuxPermission, AcpmuxRow } from "../src/agent-session/acpmux/model";
import {
  alwaysAllowScope,
  commandPreview,
  permissionAnswers,
  permissionCommand,
  permissionOptionKind,
  permissionTitle,
  unwrapShell,
} from "../src/agent-session/acpmux/permissions/prompt";
import {
  arriveProcesses,
  backgroundCommands,
  mergeProcess,
  serverOf,
  servesCommand,
  sessionInfoLists,
  splitCommands,
  type SessionInfoProcess,
} from "../src/agent-session/acpmux/session-info/processes";
import { parseRecords, sanitizeRecords, scrubText } from "../src/agent-session/acpmux/sim/sanitize";
import { mergeSubagentReplies, unwrapTruncatedJsonString } from "../src/agent-session/acpmux/subagents/subagent";

describe("TS/Web Wave #61 parity & edge cases", () => {
  describe("session-info/processes: O(N+M) arriveProcesses, single-pass serverOf & sessionInfoLists", () => {
    const proc = (overrides: Partial<SessionInfoProcess> & { id: string }): SessionInfoProcess => ({
      command: "echo hi",
      state: "running",
      startedAt: 1000,
      ...overrides,
    });

    it("preserves reference equality on no-op arriveProcesses and handles updates, additions, and partial omitted", () => {
      const p1 = proc({ id: "p1", startedAt: 1000 });
      const p2 = proc({ id: "p2", startedAt: 2000 });
      const state = { processes: [p1, p2], listed: true, partial: true, omitted: 3, endedBefore: 5000 };

      expect(arriveProcesses(state, [])).toBe(state);
      expect(arriveProcesses(state, [p1, p2])).toBe(state);

      const p1Updated = proc({ id: "p1", state: "exited", endedAt: 6000 });
      const pOld = proc({ id: "p3", state: "exited", endedAt: 4000 });
      const pOldV2 = proc({ id: "p3", state: "exited", endedAt: 4100 });
      const next = arriveProcesses(state, [p1Updated, pOld, pOldV2]);
      expect(next).not.toBe(state);
      expect(next.processes.map((p) => `${p.id}:${p.endedAt}`)).toEqual(["p1:6000", "p2:undefined", "p3:4100"]);
      expect(next.omitted).toBe(2);
    });

    it("detects servers, deduplicates ports in order, and separates servers from background tasks once", () => {
      const s1 = proc({
        id: "srv1",
        command: "PORT=3000 vite --port=5173 --port 3000 -p 8080",
        preview: { port: 5173, url: "http://localhost:5173/app" },
        toolCallId: "tc1",
      });
      const s2 = proc({
        id: "srv2",
        command: "python3 -m http.server 9000",
        state: "exited",
        endedAt: 2000,
      });
      const t1 = proc({
        id: "task1",
        command: "cargo test -p acpmux",
        toolCallId: "tc2",
      });

      expect(servesCommand(s1.command)).toBe(true);
      expect(servesCommand("python3 -m http.server 8000")).toBe(true);
      expect(servesCommand("curl http://127.0.0.1:4321/health")).toBe(true);
      expect(servesCommand("cargo test -p acpmux")).toBe(false);

      expect(serverOf(s1)?.ports).toEqual([5173, 3000, 8080]);
      expect(serverOf(t1)).toBeUndefined();

      const lists = sessionInfoLists(
        [s1, s2, t1],
        [
          { id: "tc1", command: "vite", description: "Dev server", state: "running", startedAt: 1000 },
          { id: "tc2", command: "cargo test", description: "Unit tests", state: "running", startedAt: 1100 },
          { id: "tc3", command: "old job", state: "completed", startedAt: 500 },
        ],
        true,
      );
      expect(lists.servers.map((s) => s.id)).toEqual(["srv1"]);
      expect(lists.tasks.map((t) => `${t.id}:${t.description ?? ""}`)).toEqual(["srv2:", "task1:Unit tests", "tc3:"]);

      const merged = mergeProcess([s1, t1], { ...t1, sessionId: "s1", state: "exited", endedAt: 3000 }, "s1");
      expect(merged[1]?.state).toBe("exited");
      const split = splitCommands(backgroundCommands(merged, [], true));
      expect(split.running.map((c) => c.id)).toEqual(["srv1"]);
      expect(split.finished.map((c) => c.id)).toEqual(["task1"]);
    });
  });

  describe("conversation/wrapUp: single-pass execWrapUp, early-exit askOf & withoutWrapUp", () => {
    it("reads aliases, caps unique actions at 4, and filters completed wrap-up rows without double-scanning", () => {
      const execTool = {
        id: "t1",
        title: "mcp__cmux__cmux_exec",
        status: "completed" as const,
        inputSummary: '{"script":"await cmux.acpmux_wrap_up(...)"}',
        output: JSON.stringify({
          calls: 2,
          call_log: [
            { name: "acpmux_wrap_up", ok: true, shown: { question: "Earlier?" } },
            {
              name: "acpmux_wrap_up",
              ok: true,
              shown: {
                question: "[ship] Merge now?",
                options: ["Yes", "Yes", "No", "Wait", "Diff", "Extra5"],
              },
            },
          ],
        }),
      };
      const directTool = {
        id: "t2",
        title: "mcp__acpmux__wrap_up",
        status: "completed" as const,
        inputSummary: '  {"summary":"Done!"}',
      };
      const otherTool = { id: "t3", title: "Read", status: "completed" as const, command: "ls" };

      expect(isWrapUp(directTool)).toBe(true);
      expect(isWrapUp(otherTool)).toBe(false);
      expect(execWrapUp(execTool)?.only).toBe(true);

      const ask = wrapUpAsk(execTool);
      expect(ask?.label).toBe("ship");
      expect(ask?.options.map((o) => o.label)).toEqual(["Yes", "No", "Wait", "Diff"]);

      const recapOnly = wrapUpAsk(directTool);
      expect(recapOnly).toEqual({ tag: "wrap_up", question: "", options: [], rest: "" });

      const rows: AcpmuxRow[] = [
        {
          id: "r1",
          version: 1,
          at: 1000,
          kind: "activity",
          items: [
            { kind: "tool", text: "i1", tool: otherTool },
            { kind: "tool", text: "i2", tool: execTool },
          ],
        },
        {
          id: "r2",
          version: 1,
          at: 2000,
          kind: "activity",
          items: [{ kind: "tool", text: "i3", tool: directTool }],
        },
      ];
      expect(lastWrapUp(rows)).toEqual(recapOnly);
      const stripped = withoutWrapUp(rows);
      expect(stripped).toHaveLength(1);
      expect(stripped[0]?.kind === "activity" && stripped[0].items?.map((i) => i.text)).toEqual(["i1"]);
    });
  });

  describe("composer/deeplinks: fast guard, Unicode whitespace & trailing punctuation", () => {
    it("extracts cmux app and web deeplinks while skipping nested URLs and preserving Unicode boundaries", () => {
      const sample =
        "Open\u00A0cmux://workspace/ws_1, and\uFFFChttps://cmux.com/en-US/deeplink/session/s_2! Skip https://example.com/?next=cmux://session/s3";
      const found = deeplinks(sample);
      expect(found.map((d) => d.href)).toEqual([
        "cmux://workspace/ws_1",
        "https://cmux.com/en-US/deeplink/session/s_2",
      ]);
      expect(deeplinks("https://github.com/manaflow-ai/repo/pull/1")).toEqual([]);
      expect(spacedAfterDeeplink("cmux://workspace/ws_1", "")).toBe("cmux://workspace/ws_1 ");
      expect(spacedAfterDeeplink("cmux://workspace/ws_1.", "")).toBe("cmux://workspace/ws_1.");
      expect(spacedAfterDeeplink("https://github.com/a/b", "")).toBe("https://github.com/a/b");
    });
  });

  describe("permissions/prompt: streaming commandPreview & single-pass permissionAnswers", () => {
    it("unwraps shell wrappers, skips comments/set lines, and prioritizes reject_once over reject_always", () => {
      expect(unwrapShell("git status")).toBe("git status");
      expect(unwrapShell("bash -lc 'set -euo pipefail\n# comment\necho '\\''hi'\\'''")).toBe(
        "set -euo pipefail\n# comment\necho 'hi'",
      );
      expect(commandPreview("bash -lc '#!/bin/sh\n# note\nset -euo pipefail\n  bun test\necho done'")).toEqual({
        line: "bun test",
        more: true,
      });
      expect(commandPreview("# only comment\nset -e")).toEqual({ line: "# only comment", more: true });

      const perm: AcpmuxPermission = {
        permissionId: "perm1",
        pending: true,
        title: "  `Run tests`  \nsecond line",
        description: "\n  `Inspect repo`  \nmore",
        options: [
          { id: "1", name: "Allow for chat", kind: "allow_chat", allow: true },
          { id: "2", name: "Always allow", kind: "allow_always", allow: true },
          { id: "3", name: "Always deny", kind: "reject_always", allow: false },
          { id: "4", name: "Deny once", kind: "reject_once", allow: false },
          { id: "5", name: "Allow once", kind: "allow_once", allow: true },
          { id: "6", name: "Ask later", kind: "custom", allow: false },
        ],
      };
      expect(permissionTitle(perm, (k) => k)).toBe("Inspect repo");
      expect(permissionCommand({ permissionId: "p2", pending: true, title: "Run npm test", options: [] })).toBe(
        "npm test",
      );
      expect(permissionOptionKind(perm.options[1]!)).toBe("allow_always");
      expect(alwaysAllowScope(perm, perm.options[1]!)).toBeUndefined();

      const answers = permissionAnswers(perm.options);
      expect(answers.allowOnce?.id).toBe("5");
      expect(answers.allowAlways?.id).toBe("2");
      expect(answers.deny?.id).toBe("4");
      expect(answers.others.map((o) => o.id)).toEqual(["1", "3", "6"]);
    });
  });

  describe("sim/sanitize: deterministic cached standIn, scrubText, sanitizeRecords & parseRecords", () => {
    it("scrubs consistently, preserves structure tags, and parses NDJSON cleanly", () => {
      const text = 'From <system-reminder attr="k">SecretWord 12345</system-reminder> SecretWord';
      const scrubbed = scrubText(text);
      expect(scrubbed).toContain('From <system-reminder attr="');
      expect(scrubbed).toContain("</system-reminder>");
      const words = scrubbed
        .replace(/<[^>]+>/g, "")
        .trim()
        .split(/\s+/);
      // Same word maps to identical stand-in with preserved capitalization & length
      expect(words[1]).toBe(words[3]);
      expect(words[1]?.length).toBe("SecretWord".length);
      expect(words[2]?.length).toBe(5);
      expect(/^\d{5}$/.test(words[2]!)).toBe(true);

      const ndjson = [
        JSON.stringify({ sessionId: "s", seq: 2, at: 200, dir: "in", kind: "msg", msg: { text: "Hello" } }),
        "not json",
        "",
        JSON.stringify({ sessionId: "s", seq: 1, at: 100, dir: "in", kind: "msg", msg: { text: "World" } }),
        JSON.stringify({ sessionId: "s", seq: 3, at: 300, dir: "out", kind: "msg", msg: { text: "Drop" } }),
      ].join("\n");
      const parsed = parseRecords(ndjson);
      expect(parsed).toHaveLength(3);
      const sanitized = sanitizeRecords(parsed, { limit: 1 });
      expect(sanitized).toHaveLength(1);
      expect(sanitized[0]?.seq).toBe(1);
    });
  });

  describe("subagents/subagent: chunk-slicing unwrapTruncatedJsonString & mergeSubagentReplies", () => {
    it("handles escapes, surrogate pairs, lone surrogates, unescaped quotes, and truncation markers", () => {
      expect(unwrapTruncatedJsonString("plain prose")).toBe("plain prose");
      expect(unwrapTruncatedJsonString('"Hello" he said')).toBe('"Hello" he said');
      expect(unwrapTruncatedJsonString('"line 1\\nline 2 \\"q\\" \\uD83D\\uDE00\\n<truncated 10 bytes>')).toBe(
        'line 1\nline 2 "q" 😀\n\n<truncated 10 bytes>',
      );
      // High surrogate followed by non-low surrogate still unescapes the following escape
      expect(unwrapTruncatedJsonString('"\\uD83D\\u0041')).toBe("\uFFFDA");
      // Unescaped quote after valid escape rejects the whole literal
      expect(unwrapTruncatedJsonString('"foo\\"bar"baz')).toBe('"foo\\"bar"baz');
      // Truncated trailing escape drops incomplete tail
      expect(unwrapTruncatedJsonString('"hello\\uD83D\\')).toBe("hello");
      // No escapes with explicit truncation marker
      expect(unwrapTruncatedJsonString('"plain body\n<truncated 5 bytes>')).toBe("plain body\n\n<truncated 5 bytes>");

      const merged = mergeSubagentReplies(undefined, [{ id: " r1 ", text: '"done\\nline2', at: 100 }], 50);
      expect(merged).toEqual([{ id: "r1", at: 100, text: "done\nline2" }]);
      // No-op returns exact existing reference
      expect(mergeSubagentReplies(merged, [{ id: "r1", text: '"done\\nline2', at: 100 }], 50)).toBe(merged);
    });
  });
});
