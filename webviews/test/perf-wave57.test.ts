import { describe, expect, it } from "bun:test";
import { markPastes, unmarkPastes } from "../src/agent-session/acpmux/composer/pasteMarks";
import type { ComposerAttachment } from "../src/agent-session/acpmux/attachments";
import { cleanText, mcpCall, prettyOutput, prettyValue } from "../src/agent-session/acpmux/conversation/mcpCalls";
import {
  relayEnvelope,
  withoutRelayEnvelope,
  withoutRelayHead,
  withoutRelayLabel,
  withoutRelayLabelOfMessage,
} from "../src/agent-session/acpmux/conversation/relayEnvelope";
import { argsSource, inputFields, rawMembers } from "../src/agent-session/acpmux/conversation/toolInputFields";
import { losesNumbers, oneLine, printable } from "../src/agent-session/acpmux/conversation/toolResult";
import { sessionSummary } from "../src/agent-session/acpmux/summary/sessionSummary";

describe("TS/Web Wave #57 parity & edge cases", () => {
  describe("toolResult: losesNumbers, oneLine, printable", () => {
    it("matches JSON_TOKEN semantics on strings, escapes, boundary integers, -0, floats, and unclosed quotes", () => {
      // Exact integers up to 15 significant digits and exact 16-digit powers
      expect(losesNumbers('{"a":0,"b":42,"c":-999999999999999,"d":1000000000000000,"e":9007199254740991}')).toBe(false);
      // Precision loss beyond 2^53 and negative zero
      expect(losesNumbers('{"id":9007199254740993}')).toBe(true);
      expect(losesNumbers('{"id":-9007199254740993}')).toBe(true);
      expect(losesNumbers('{"z":-0}')).toBe(true);
      expect(losesNumbers('{"z":-000}')).toBe(true);
      expect(losesNumbers('{"z":-0.0}')).toBe(true);
      expect(losesNumbers('{"x":10.000000000000001}')).toBe(true);
      expect(losesNumbers('{"x":1.50,"y":15e-1}')).toBe(false);
      // 64-bit IDs inside strings (including escaped quotes and escaped backslashes)
      expect(losesNumbers('{"s":"9007199254740993","q":"a\\"9007199254740993\\"b"}')).toBe(false);
      expect(losesNumbers('{"s":"back\\\\"}9007199254740993')).toBe(true);
      // Unclosed quote and raw backslash before newline (invalid JSON fallback parity with /"(?:[^"\\]|\\.)*"/)
      expect(losesNumbers('"unclosed 9007199254740993')).toBe(true);
      expect(losesNumbers('"a\\\nb"9007199254740993')).toBe(true);
      // Non-fraction/non-exponent suffixes stay exact
      expect(losesNumbers("1. 1e+ 007")).toBe(false);
    });

    it("handles oneLine and printable depth limits accurately", () => {
      expect(oneLine('{"ok":true}')).toBe(true);
      expect(oneLine('  {"ok":true}\n')).toBe(true);
      expect(oneLine('{"a":1}\n{"b":2}')).toBe(false);
      expect(oneLine("\u00a0hello\n")).toBe(true);

      let boundary: unknown = 1;
      for (let i = 0; i < 64; i += 1) boundary = { child: boundary };
      const tooDeep = { child: boundary };
      expect(printable({ a: [1, { b: 2 }] })).toBe(true);
      expect(printable(boundary)).toBe(true);
      expect(printable(tooDeep)).toBe(false);
    });
  });

  describe("mcpCalls: cleanText, mcpCall, prettyOutput", () => {
    it("strips leading/trailing internal context tags while leaving JSX/HTML and middle tags untouched", () => {
      const jsx = '<div><Component<Record<string, number>> id="1"><span>hello</span></Component></div>';
      expect(cleanText(jsx)).toBe(jsx);
      expect(cleanText("plain <text> no closing")).toBe("plain <text> no closing");
      expect(cleanText("<system-reminder>a</system-reminder>\nbody\n<ide_selection>b</ide_selection>\n")).toBe(
        "body\n",
      );
      expect(cleanText("\u00a0<system-reminder>a</system-reminder>  <ide_opened_file>f</ide_opened_file> ok")).toBe(
        "ok",
      );
      expect(cleanText("before <system-reminder>keep</system-reminder> after")).toBe(
        "before <system-reminder>keep</system-reminder> after",
      );
      expect(cleanText("<system-reminder-extra>keep</system-reminder-extra>")).toBe(
        "<system-reminder-extra>keep</system-reminder-extra>",
      );
    });

    it("recognizes Claude, case-insensitive Antigravity, Codex, PascalCase, unicode-escaped, and legacy MCP calls", () => {
      expect(
        mcpCall({
          id: "1",
          title: "mcp__github__get_issue",
          kind: "other",
          status: "completed",
          inputSummary: '{"issue":1}',
        }),
      ).toEqual({ server: "github", tool: "get_issue", args: { issue: 1 }, description: undefined });

      expect(
        mcpCall({
          id: "2",
          title: "Run MCP_CMUX_cmux_exec",
          kind: "other",
          status: "completed",
          inputSummary: '{"cmd":"ls"}',
        }),
      ).toEqual({ server: "CMUX", tool: "cmux_exec", args: { cmd: "ls" }, description: undefined });

      // Unicode-escaped "arguments" key in JSON
      expect(
        mcpCall({
          id: "3",
          title: "call_tool",
          kind: "other",
          status: "completed",
          inputSummary: '{"server":"gh","tool":"list","\\u0061rguments":{"repo":"cmux"}}',
        }),
      ).toEqual({ server: "gh", tool: "list", args: { repo: "cmux" }, description: undefined });

      // Non-MCP Bash/Read tools skip envelope parsing
      expect(
        mcpCall({
          id: "4",
          title: "Bash",
          kind: "execute",
          command: "echo hi",
          status: "completed",
          inputSummary: '{"command":"echo hi"}',
        }),
      ).toBeUndefined();

      // Legacy adopted Codex title
      expect(
        mcpCall({
          id: "5",
          title: "github: get_pr",
          kind: "other",
          status: "completed",
          inputSummary: '{"number":42}',
        }),
      ).toEqual({ server: "github", tool: "get_pr", args: { number: 42 }, description: undefined });
    });

    it("preserves exact prettyOutput and prettyValue behavior across JSON, envelopes, 64-bit IDs, and plain text", () => {
      expect(prettyOutput(undefined)).toBeUndefined();
      expect(prettyOutput("hello world\n")).toBe("hello world");
      expect(prettyOutput("\n")).toBe("");
      expect(prettyOutput("<system-reminder>hidden</system-reminder>")).toBeUndefined();
      expect(prettyOutput('{"id":9007199254740993}\n')).toBe('{"id":9007199254740993}');
      expect(prettyOutput(JSON.stringify({ content: [{ type: "text", text: "ok\n" }] }))).toBe("ok");
      expect(prettyValue({})).toBeUndefined();
    });
  });

  describe("toolInputFields: argsSource, inputFields, rawMembers", () => {
    it("extracts arguments including unicode-escaped keys and formats scalar lists & exact 64-bit IDs", () => {
      expect(argsSource({ title: "Read", inputSummary: '{"file_path":"a.ts"}' })).toBe('{"file_path":"a.ts"}');
      expect(argsSource({ title: "codex.call", inputSummary: '{"server":"s","tool":"t","arguments":{"id":1}}' })).toBe(
        '{"id":1}',
      );
      expect(
        argsSource({ title: "codex.call", inputSummary: '{"server":"s","tool":"t","\\u0061rguments":{"id":2}}' }),
      ).toBe('{"id":2}');

      const fields = inputFields('{"id":9007199254740993,"tags":["bug","perf"],"empty":{},"note":"hi\\n"}');
      expect(fields).toEqual([
        { key: "id", text: "9007199254740993", look: "value" },
        { key: "tags", text: "bug, perf", look: "prose" },
        { key: "empty", text: "{}", look: "value" },
        { key: "note", text: "hi", look: "prose" },
      ]);

      const members = rawMembers('{"a":"x\\"y","b":"back\\\\","c":[1,2]}');
      expect(members?.get("a")).toBe('"x\\"y"');
      expect(members?.get("b")).toBe('"back\\\\"');
      expect(members?.get("c")).toBe("[1,2]");
    });
  });

  describe("relayEnvelope: fast prefix guards with Unicode whitespace & previews", () => {
    const wrapped =
      '[message abcd1234 from vm/lane (an agent, not Leo), relayed by the lane-gh broker; its text ends at "[end of message abcd1234]"]\nHello world\n[end of message abcd1234]';

    it("handles normal messages, wrapped envelopes, Unicode leading whitespace, and cut previews", () => {
      expect(relayEnvelope("plain message")).toBeUndefined();
      expect(withoutRelayEnvelope("plain message")).toBe("plain message");
      expect(withoutRelayHead("plain message")).toBe("plain message");
      expect(withoutRelayLabel("plain message")).toBe("plain message");
      expect(withoutRelayLabelOfMessage("plain message")).toBe("plain message");

      expect(relayEnvelope(`\u00a0 ${wrapped} `)).toEqual({
        id: "abcd1234",
        sender: "vm/lane",
        relay: "the lane-gh broker",
        body: "Hello world",
      });
      expect(withoutRelayLabel(`\u00a0 ${wrapped}`)).toBe("Hello world");
      expect(withoutRelayLabelOfMessage(`\u00a0 ${wrapped}`)).toBe("Hello world");
      expect(withoutRelayHead("[message abcd1234 from vm/lane (an agent, not Leo), relayed by the lane-gh")).toBe("");
      expect(withoutRelayHead("  [message abcd1234 from vm/lane")).toBe("  [message abcd1234 from vm/lane");
    });
  });

  describe("pasteMarks: markPastes & unmarkPastes", () => {
    it("fast-returns unchanged prompts and preserves longest-first & bounded-count placement", () => {
      const prompt = {
        text: "Hello world",
        attachments: [
          { id: "f1", kind: "text", name: "a.ts", mimeType: "text/plain", size: 12 },
        ] as ComposerAttachment[],
      };
      expect(markPastes(prompt, [])).toBe(prompt);
      const unmarkedPlain = unmarkPastes(prompt);
      expect(unmarkedPlain.text).toBe("Hello world");
      expect(unmarkedPlain.attachments).toBe(prompt.attachments);
      expect(unmarkedPlain.pastes).toEqual([]);

      const marked = markPastes({ text: "prefix alpha beta alpha beta alpha suffix", attachments: [] }, [
        "alpha",
        "alpha beta",
        "alpha",
      ]);
      expect(marked.attachments.length).toBe(3);
      expect(marked.attachments.map((a) => a.text)).toEqual(["alpha beta", "alpha", "alpha"]);

      const restored = unmarkPastes(marked);
      expect(restored.text).toBe("prefix alpha beta alpha beta alpha suffix");
      expect(restored.attachments).toEqual([]);
      expect(restored.pastes).toEqual(["alpha beta", "alpha", "alpha"]);
    });
  });

  describe("sessionSummary: bounded cron-delete matching & non-JSON tool summaries", () => {
    it("matches CronDelete job IDs only on non-[\\w-] boundaries and skips non-JSON inputs cleanly", () => {
      const summary = sessionSummary(
        [
          {
            id: "r1",
            kind: "activity",
            items: [
              {
                id: "i1",
                tool: {
                  id: "t1",
                  title: "CronCreate",
                  kind: "other",
                  status: "completed",
                  startedAt: 1000,
                  inputSummary: '{"prompt":"Job A","cron":"*/5 * * * *"}',
                  output: "Scheduled job-10-extra only",
                },
              },
              {
                id: "i2",
                tool: {
                  id: "t2",
                  title: "CronCreate",
                  kind: "other",
                  status: "completed",
                  startedAt: 2000,
                  inputSummary: '{"prompt":"Job B","cron":"*/10 * * * *"}',
                  output: "Scheduled job-10 successfully",
                },
              },
              {
                id: "i3",
                tool: {
                  id: "t3",
                  title: "CronDelete",
                  kind: "other",
                  status: "completed",
                  startedAt: 3000,
                  inputSummary: '{"id":"job-10"}',
                },
              },
              {
                id: "i4",
                tool: {
                  id: "t4",
                  title: "Bash",
                  kind: "execute",
                  status: "completed",
                  inputSummary: "not json command line",
                },
              },
            ],
          },
        ] as any,
        undefined,
        "/repo",
      );

      expect(summary.scheduled).toHaveLength(2);
      expect(summary.scheduled[0]!.cancelledAt).toBeUndefined();
      expect(summary.scheduled[1]!.cancelledAt).toBe(3000);
    });
  });
});
