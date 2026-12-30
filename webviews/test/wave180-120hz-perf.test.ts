import { describe, expect, test } from "bun:test";
import {
  agentMessage,
  commandMessage,
  messageDelivery,
  notDeliveredReason,
} from "../src/agent-session/acpmux/conversation/agentMessages";

describe("Wave 180: 120Hz hot-path allocation cuts", () => {
  test("agentMessages parses mailbox tee/redirect, inbox_reply, messageDelivery, and notDeliveredReason", () => {
    const cmd = commandMessage("echo -n 'hello world' | tee -a coordinator-inbox/alpha.jsonl");
    expect(cmd).toEqual({ channel: "mailbox", to: "alpha", text: "hello world" });
    expect(commandMessage("echo -n 'hello' | tee -a /tmp/out.txt")).toBeUndefined();

    const reply = agentMessage({
      id: "m1",
      title: "mcp__acpmux__inbox_reply",
      kind: "other",
      status: "completed",
      inputSummary: JSON.stringify({ thread: "from:worker-1/pr:42", text: "line1\nline2" }),
      output: JSON.stringify({ structuredContent: { sessionId: "sess-9" } }),
    });
    expect(reply).toEqual({ channel: "agent", to: "sess-9", text: "line1\nline2" });

    expect(messageDelivery({ status: "completed", output: JSON.stringify({ delivered: true }) })).toBe("delivered");
    expect(messageDelivery({ status: "completed", output: JSON.stringify({ message: "queued for next turn" }) })).toBe(
      "queued",
    );
    expect(notDeliveredReason({ output: JSON.stringify({ error: "No such agent alpha" }) })).toBe("noAgent");
    expect(notDeliveredReason({ output: JSON.stringify({ reason: "Agent was stopped" }) })).toBe("stopped");
    expect(notDeliveredReason({ output: "unknown failure" })).toBe("other");
  });
});
