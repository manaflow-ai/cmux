// l10n-allow-file: gallery fixtures (a prompt and the agent's replies), not shipped UI.
// One reply a background subagent's tool call streamed into mid-sentence. Leo, 2026-12-04: "wtf
// happened to the chat rendering?" and "wtf happened with chat rendering HERE!?", on one paragraph
// drawn as several blocks: `- **The alarm** names the reason...` as an empty bullet `**` and a
// paragraph `The alarm** names...`, and "...takes this case" | "on directly: ...". The subagent's
// update (`<chat>/<toolu>`, its spawn not seen yet) read as the chat's own, so acpmux stamped a new
// reply segment after it (hub/stream.rs `cuts_reply`) and the pane cut the row there. The variants
// replay acpmux's events through the pane's own client (fixtures/recording.ts), each with the stamps
// acpmux wrote before the fix and the ones it writes now (subagents.rs `is_child_session`).
// Synthetic data. Tests: acpmux rows/tests.rs, hub/reply_segment_tests.rs.
import { agentPaneEntry } from "../../../gallery/format";
import { minutesAgo } from "../../../gallery/clock";
import { chat } from "../../../gallery/fixtures/acpmux";

const CHAT = "0190a000-0000-7000-8000-0000000000f8";

type Step = [string, string, Record<string, unknown>];

const say = (text: string, segment: string): Step => [
  "in",
  "agent_message_chunk",
  {
    method: "session/update",
    params: {
      _meta: { acpmux: { segment } },
      update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text } },
    },
  },
];

/// A background subagent's tool call, under its own session, before its spawn record.
const childCall: Step = [
  "in",
  "tool_call",
  {
    method: "session/update",
    params: {
      sessionId: `${CHAT}/toolu_01B0`,
      update: {
        sessionUpdate: "tool_call",
        toolCallId: "toolu_c1",
        title: "repo_diff",
        kind: "read",
        status: "pending",
      },
    },
  },
];

const hookRun: Step = [
  "in",
  "hook_run",
  { method: "session/update", params: { update: { sessionUpdate: "hook_run", event: "PreToolUse", exitCode: 0 } } },
];

const SPLITS = {
  bullet: [
    "Here is what the change does.\n\nWhat's changing:\n\n- **",
    "The alarm** names the reason and has an owner.\n- **The gate** compiles the candidate itself, skip, preflight or fast.",
  ],
  sentence: [
    "The gate fix it's opening next takes this case ",
    "on directly: it compiles the candidate itself, so nothing new waits on the tip of that commit.",
  ],
} as const;

/// The turn as acpmux logs it: `segments` are the stamps on the reply's two chunks.
export function splitReplyEvents(split: keyof typeof SPLITS, segments: [string, string]) {
  const [before, after] = SPLITS[split];
  const steps: Step[] = [
    ["mux", "user_message", { text: "What does the gate change do?", turnId: "t1" }],
    ["mux", "turn_started", { turnId: "t1" }],
    say(before, segments[0]),
    childCall,
    hookRun,
    say(after, segments[1]),
    ["mux", "turn_result", { turnId: "t1", status: "completed" }],
  ];
  const start = minutesAgo(5);
  return steps.map(([dir, kind, msg], index) => ({
    sessionId: CHAT,
    seq: index + 1,
    at: start + index * 2_000,
    dir,
    kind,
    msg,
  }));
}

const recordingOf = (split: keyof typeof SPLITS, segments: [string, string]) => ({
  events: async () =>
    `${splitReplyEvents(split, segments)
      .map((event) => JSON.stringify(event))
      .join("\n")}\n`,
  harness: "claude" as const,
});

export default agentPaneEntry({
  id: "agent-pane.split-reply",
  title: "A reply a subagent's tool call streamed into mid-sentence",
  area: "Agent pane",
  height: 420,
  covers: ["agent-session/acpmux/direct/records.ts#replySegment"],
  variants: {
    bullet: {
      note: "Shipped: one segment across the subagent's call and the hook run, so the list item draws whole.",
      snapshot: chat([]),
      recording: recordingOf("bullet", ["t1.1", "t1.1"]),
    },
    "bullet-before": {
      note: "Before: acpmux read the subagent's call as the chat's own and started segment t1.2, so `- **` drew as an empty bullet and `The alarm**` as a paragraph.",
      snapshot: chat([]),
      recording: recordingOf("bullet", ["t1.1", "t1.2"]),
    },
    sentence: {
      note: "Shipped: the sentence stays one paragraph.",
      snapshot: chat([]),
      recording: recordingOf("sentence", ["t1.1", "t1.1"]),
    },
    "sentence-before": {
      note: 'Before: a gap mid-sentence, after "takes this case".',
      snapshot: chat([]),
      recording: recordingOf("sentence", ["t1.1", "t1.2"]),
    },
  },
});
