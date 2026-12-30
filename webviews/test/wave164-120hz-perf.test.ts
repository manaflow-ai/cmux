import { describe, expect, test } from "bun:test";
import {
  mcpAction,
  mcpDescription,
  mcpIsObservational,
  mcpNames,
  mcpPlainName,
  mcpUsing,
  prettyOutput,
  prettyValue,
  type McpCall,
} from "../src/agent-session/acpmux/conversation/mcpCalls";
import {
  decorateTimes,
  nextTimestampHover,
  resolveTimestamp,
  splitTimeTokens,
  timestampHoverLabel,
} from "../src/agent-session/acpmux/conversation/timeHoverModel";
import {
  callDisclosureKey,
  disclosureOpen,
  forgetInsideTurn,
  resetTranscriptDisclosure,
} from "../src/agent-session/acpmux/conversation/transcriptDisclosureModel";
import { changeArea, pastTense, plainChange, readableChange, titleTail } from "../src/pages/changelog/readableChange";
import {
  chiefState,
  conversationName,
  lastEditable,
  mentionsMe,
  messageText,
  questionText,
  threadTitle,
} from "../src/pages/home-channels/model";
import type { HomeConversation, HomeMessage, HomeQuestion } from "../src/pages/home-channels/types";
import type { AcpmuxActivity } from "../src/agent-session/acpmux/model";

describe("Wave 164: 120Hz hot-path allocation cuts", () => {
  describe("mcpCalls", () => {
    test("camelCase, separator, Unicode whitespace, and prototype-safe verbs", () => {
      const call = (tool: string): McpCall => ({ server: "repo_tools", tool, args: undefined });
      expect(mcpAction(call("getHTMLDoc"))).toBe("read");
      expect(mcpAction(call("v2SendNotice"))).toBe("call");
      expect(mcpAction(call("__read\u3000Item"))).toBe("read");
      expect(mcpAction(call("toString"))).toBe("call");
      expect(mcpAction(call("constructor"))).toBe("call");

      expect(mcpIsObservational(call("read_item"))).toBe(true);
      expect(mcpIsObservational(call("readAndWrite"))).toBe(false);
      expect(mcpIsObservational(call("list_then_delete"))).toBe(false);
      expect(mcpIsObservational(call("search_toString"))).toBe(true);
      expect(mcpPlainName(call("getHTMLDoc"))).toBe("repo tools · get htmldoc");
    });

    test("mcpNames returns stable empty map for empty/non-MCP inputs and extracts nested names", () => {
      const emptyA = mcpNames(undefined);
      const emptyB = mcpNames([]);
      expect(emptyA).toBe(emptyB);
      expect(emptyA.size).toBe(0);

      const nonMcp: AcpmuxActivity[] = [
        {
          kind: "tool",
          text: "Bash",
          tool: { id: "t1", kind: "execute", title: "Bash", status: "completed", command: "ls" },
        },
      ];
      expect(mcpNames(nonMcp)).toBe(emptyA);

      const mcpActivities: AcpmuxActivity[] = [
        {
          kind: "tool",
          text: "mcp__forum__list_threads",
          tool: {
            id: "t2",
            kind: "other",
            title: "mcp__forum__list_threads",
            status: "completed",
            inputSummary: JSON.stringify({ id: "th-1", title: "Alpha" }),
            output: JSON.stringify({ items: [{ thread_id: "th-2", name: "Beta" }] }),
          },
        },
      ];
      const names1 = mcpNames(mcpActivities);
      const names2 = mcpNames(mcpActivities);
      expect(names1).toBe(names2);
      expect(names1.get("th-1")).toBe("Alpha");
      expect(names1.get("th-2")).toBe("Beta");
    });

    test("mcpUsing default map, mcpDescription whitespace collapse, and prettyValue/prettyOutput", () => {
      const t = (key: string, vars?: Record<string, string | number>) => `${key}:${JSON.stringify(vars ?? {})}`;
      const call: McpCall = {
        server: "repo",
        tool: "repo_grep",
        args: { query: "foo" },
        description: "  Search   for   symbol  ",
      };
      expect(mcpUsing(t, call, false)).toContain("repo grep");
      expect(mcpDescription(call)).toBe("Search for symbol");
      expect(prettyValue({ a: 1, nested: [1, "ok"] })).toBe(JSON.stringify({ a: 1, nested: [1, "ok"] }, null, 2));
      expect(
        prettyOutput(
          JSON.stringify({
            content: [
              { type: "text", text: "   " },
              { type: "text", text: "hello" },
            ],
          }),
        ),
      ).toBe("hello");
    });
  });

  describe("timeHoverModel", () => {
    const baseMs = Date.UTC(2026, 10, 7, 15, 0, 0);

    test("decorates clock lists, single timestamps, and splits tokens accurately", () => {
      const decorated = decorateTimes("Window 14:15 and 14:45 UTC finished at 2026-11-07T15:00:00Z", baseMs);
      const parts = splitTimeTokens(decorated);
      const tokens = parts.filter((part) => typeof part !== "string");
      expect(tokens.length).toBe(3);
      expect(resolveTimestamp("2026-11-07T15:00:00Z", baseMs)).toBe(baseMs);
      expect(resolveTimestamp("14:30 UTC+02:00", baseMs)).toBe(Date.UTC(2026, 10, 7, 12, 30, 0));
    });

    test("hover labels and next-change timestamps stay consistent across horizons", () => {
      const ahead = baseMs + 15 * 60_000;
      const past = baseMs - 2 * 3_600_000;
      const labelAhead = timestampHoverLabel(ahead, baseMs, "en-US", baseMs, "message", "date");
      const labelPast = timestampHoverLabel(past, baseMs, "en-US", past, "message", "other-day");
      const labelTimeOnly = timestampHoverLabel(past, baseMs, "en-US", past, "now", "time");
      expect(labelAhead).toContain("in 15");
      expect(labelPast).toContain("2");
      expect(labelTimeOnly.length).toBeGreaterThan(0);
      expect(nextTimestampHover(ahead, baseMs, baseMs, "message", "date")).toBeGreaterThan(baseMs);
      expect(nextTimestampHover(past, baseMs, past, "message", "other-day")).toBeGreaterThan(baseMs);
    });
  });

  describe("transcriptDisclosureModel", () => {
    test("defaults, forgetInsideTurn, and resetTranscriptDisclosure stay exact", () => {
      const session = "wave164-session";
      resetTranscriptDisclosure(session);
      expect(disclosureOpen(session, callDisclosureKey("c1"), false)).toBe(false);
      expect(disclosureOpen(session, callDisclosureKey("c1"), true)).toBe(true);
      forgetInsideTurn(session, new Set(["c1"]));
      resetTranscriptDisclosure(session);
      expect(disclosureOpen(session, callDisclosureKey("c1"), false)).toBe(false);
    });
  });

  describe("readableChange", () => {
    test("changeArea, titleTail, readableChange, plainChange, and pastTense parity", () => {
      expect(changeArea("fix(sidebar, tabs):   tighten   spacing")).toBe("sidebar");
      expect(changeArea("cmux-next agent pane: smoother scrolling")).toBe("agent pane");
      expect(changeArea("cmux-next: plain subject")).toBeUndefined();
      expect(titleTail("Faster startup — less waiting", "Faster startup")).toBe("less waiting");
      expect(readableChange("feat(sidebar): add keyboard shortcut for quick switch")).toEqual({
        title: "Add keyboard shortcut for quick switch",
        internal: false,
        group: "new",
      });
      expect(plainChange("Fix tab bar alignment", undefined, "en-US")).toEqual({
        title: "Fixed tab bar alignment",
      });
      expect(pastTense("add dark icons")).toBe("Added dark icons");
      expect(pastTense("toString helper")).toBe("toString helper");
    });
  });

  describe("home-channels/model", () => {
    const conv: HomeConversation = {
      id: "c1",
      owner: "local",
      title: "",
      kind: "chief",
      participants: [
        { id: "me", kind: "human", name: "Me", chief: false },
        { id: "chief-1", kind: "agent", name: "Chief", chief: true },
      ],
      lastSeq: 2,
      rev: 1,
      updatedAt: 1000,
      unread: 0,
      mentions: 0,
      muted: false,
      pinned: false,
      lastAuthor: "chief-1",
      lastWork: "waiting",
    };

    const msg: HomeMessage = {
      id: "m1",
      conversation: "c1",
      seq: 1,
      author: "me",
      createdAt: 1000,
      retracted: false,
      parts: [
        {
          type: "text",
          text: "\n\n## **Ship** `fast` mode:\nSecond line",
          mentions: [{ start: 0, length: 2, participant: "me" }],
        },
      ],
      reactions: [],
    };

    test("single-pass conversationName, chiefState, threadTitle, messageText, mentionsMe, lastEditable, questionText", () => {
      expect(conversationName(conv, "me")).toBe("Chief");
      expect(chiefState(conv, "me", undefined)).toBe("waiting");
      expect(chiefState(conv, "me", new Set(["chief-1"]))).toBe("working");
      expect(threadTitle(msg)).toBe("Ship fast mode");
      expect(messageText(msg)).toBe("\n\n## **Ship** `fast` mode:\nSecond line");
      expect(mentionsMe(msg, "me")).toBe(true);
      expect(mentionsMe(msg, "other")).toBe(false);
      expect(lastEditable([msg], "me")).toBe(msg);

      const pendingQ: HomeQuestion = {
        type: "question",
        harness: "chief",
        session: "s1",
        items: [
          {
            id: "q1",
            prompt: "Deploy now?",
            options: [
              { id: "y", label: "Yes" },
              { id: "n", label: "No" },
            ],
            multiSelect: false,
            allowsOther: true,
          },
        ],
        state: { kind: "pending" },
      };
      expect(questionText(pendingQ)).toBe("Deploy now?\n1. Yes\n2. No");

      const answeredQ: HomeQuestion = {
        ...pendingQ,
        state: { kind: "answered", selections: { q1: { optionIds: ["y"], other: "right away" } } },
      };
      expect(questionText(answeredQ)).toBe("Deploy now?\n✓ Yes, right away");

      const emptyLabelQ: HomeQuestion = {
        ...pendingQ,
        items: [
          {
            ...pendingQ.items[0]!,
            options: [
              { id: "blank", label: "" },
              { id: "y", label: "Yes" },
            ],
          },
        ],
        state: { kind: "answered", selections: { q1: { optionIds: ["blank", "y"], other: "extra" } } },
      };
      expect(questionText(emptyLabelQ)).toBe("Deploy now?\n✓ , Yes, extra");
    });
  });
});
