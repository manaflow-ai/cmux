// Calls as a harness reports them, whole, for the chats of the app's Metal rows.
import type { SimBuilder } from "../../src/agent-session/acpmux/sim/script";

/** One call: what it is, then how it ended. */
export const call = (b: SimBuilder, id: string, first: Record<string, unknown>, end: Record<string, unknown>) => {
  const update = (sessionUpdate: string, fields: Record<string, unknown>) => ({
    jsonrpc: "2.0",
    method: "session/update",
    params: { sessionId: "agent-1", update: { sessionUpdate, toolCallId: id, ...fields } },
  });
  b.record("in", "tool_call", update("tool_call", { status: "in_progress", ...first }), 200);
  b.record("in", "tool_call_update", update("tool_call_update", { status: "completed", ...end }), 900);
};

/** What a call answers. */
export const says = (text: string) => ({ content: [{ type: "content", content: { type: "text", text } }] });

export const diff = (path: string, oldText: string | null, newText: string) => ({
  type: "diff",
  path,
  oldText,
  newText,
});
