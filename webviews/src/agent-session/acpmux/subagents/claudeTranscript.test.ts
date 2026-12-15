import { describe, expect, test } from "bun:test";
import { WorkflowTranscript } from "../summary/workflowTranscript";
import { claudeTranscriptRequest, type ClaudeTranscriptRequest } from "./claudeTranscript";
import { drawsNothing, missingSubagentView } from "./subagentOwnLog";

describe("a Claude subagent's transcript by its Agent call", () => {
  test("names the Agent call of a Claude subagent id, and nothing else", () => {
    expect(claudeTranscriptRequest("chat-1/toolu_01GXyXTD0E7QaeamXQDVNzOw", "chat-1", "a0a9c2a310e4ed870")).toEqual({
      sessionId: "chat-1",
      toolUseId: "toolu_01GXyXTD0E7QaeamXQDVNzOw",
      agentId: "a0a9c2a310e4ed870",
    });
    expect(claudeTranscriptRequest("toolu_x", "chat-1")).toEqual({ sessionId: "chat-1", toolUseId: "toolu_x" });
    expect(claudeTranscriptRequest("chat-1/toolu_x", "chat-1", "../a")).toEqual({
      sessionId: "chat-1",
      toolUseId: "toolu_x",
    });
    for (const id of ["chat-1/child-session", "chat-1/toolu_a/b.c", "workflow:[]", ""])
      expect(claudeTranscriptRequest(id, "chat-1")).toBeUndefined();
    expect(claudeTranscriptRequest("chat-1/toolu_x", undefined)).toBeUndefined();
  });

  test("an empty pane is what asks for the file", () => {
    expect(drawsNothing(missingSubagentView("chat-1/toolu_x"))).toBe(true);
    expect(drawsNothing([])).toBe(false);
  });

  test("the daemon's pages draw as the subagent's rows and follow it as it runs", async () => {
    const page = (updates: unknown[], start: number, lines: number) => ({
      updates,
      start,
      end: lines,
      lines,
      truncated: false,
    });
    const said = (text: string) => ({ sessionUpdate: "agent_message_chunk", content: { type: "text", text } });
    const reads: unknown[] = [];
    let file = [said("Reviewing PR #1.")];
    const request: ClaudeTranscriptRequest = { sessionId: "chat-1", toolUseId: "toolu_x" };
    const reader = new WorkflowTranscript<ClaudeTranscriptRequest>(
      request,
      async (params) => {
        reads.push(params);
        const after = params.after ?? 0;
        return page(file.slice(after), after, file.length);
      },
      () => {},
    );
    await reader.refresh();
    expect(reads[0]).toEqual(request);
    expect(reader.rows.map((row) => row.text).join("")).toContain("Reviewing PR #1.");
    expect(reader.rows[0]!.id.startsWith('transcript:["chat-1","toolu_x"]')).toBe(true);
    file = [...file, said(" Done.")];
    await reader.refresh();
    expect(reads.at(-1)).toMatchObject({ toolUseId: "toolu_x", after: 0 });
    expect(reader.rows.map((row) => row.text).join("")).toContain("Done.");
  });
});
