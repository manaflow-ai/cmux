// Built-in slim-ui fast-check & `--dev` scenarios plus generic `.ndjson` replay builder.
// Every scenario speaks real `acpmux` wire events through `AcpmuxDirectClient` (`direct.ts`).
import type { LoadedNdjson, SlimEventRecord, SlimSessionSummary } from "./ndjson";
import { summarizeEvents } from "./ndjson";

export type SlimScenarioId =
  | "steer-send"
  | "markdown-emphasis"
  | "annotation-newlines"
  | "narrow-hat"
  | "subagent-stream";

export type SlimScenarioEventStep = {
  dir: string;
  kind: string;
  msg: Record<string, unknown>;
};

export type SlimScenarioSpec = {
  id: string;
  label: string;
  description: string;
  viewport: { width: number; height: number };
  session: SlimSessionSummary;
  /** Hydrated on `_acpmux/attach` before `before.png`. */
  initialEvents: SlimEventRecord[];
  /** Pushed live over `_acpmux/event` between `before.png` and `during.png`. */
  duringEvents: SlimScenarioEventStep[];
  /** Pushed live over `_acpmux/event` between `during.png` and `after.png`. */
  afterEvents: SlimScenarioEventStep[];
  /** Interactive browser action to execute during the `during` / `after` phase. */
  interaction: "steer-send" | "markdown-emphasis" | "annotation-newlines" | "narrow-hat" | "subagent-stream" | "replay";
  /** Text expected to appear in the DOM once initial hydration finishes. */
  readyText: string;
  /** Optional text expected after `during` completes. */
  duringReadyText?: string;
  /** Optional text expected after `after` completes. */
  afterReadyText?: string;
};

const BASE_AT = Date.UTC(2026, 11, 18, 4, 0, 0);

function sessionUpdate(update: Record<string, unknown>): Record<string, unknown> {
  return {
    jsonrpc: "2.0",
    method: "session/update",
    params: { sessionId: "agent-1", update },
  };
}

function makeEvents(sessionId: string, steps: SlimScenarioEventStep[]): SlimEventRecord[] {
  return steps.map((step, index) => ({
    sessionId,
    seq: index + 1,
    at: BASE_AT + index * 250,
    dir: step.dir,
    kind: step.kind,
    msg: step.msg,
  }));
}

function completedTurn(index: number, prompt: string, answer: string): SlimScenarioEventStep[] {
  const turnId = `turn-${index}`;
  const promptId = `p-${index}`;
  return [
    { dir: "mux", kind: "user_message", msg: { text: prompt, promptId, turnId } },
    { dir: "mux", kind: "turn_started", msg: { prompt, promptId, turnId } },
    {
      dir: "in",
      kind: "agent_message_chunk",
      msg: sessionUpdate({
        sessionUpdate: "agent_message_chunk",
        content: { type: "text", text: answer },
      }),
    },
    { dir: "mux", kind: "turn_end", msg: { stopReason: "end_turn", turnId } },
    { dir: "mux", kind: "turn_result", msg: { status: "completed", stopReason: "end_turn", turnId } },
  ];
}

function steerSendScenario(): SlimScenarioSpec {
  const sessionId = "0190a000-0000-7000-8000-00000000aa01";
  const initialSteps: SlimScenarioEventStep[] = [
    ...completedTurn(
      1,
      "Inspect the transcript virtualization bounds",
      "Checked row bounds: all visible rows keep stable heights across scroll.",
    ),
    ...completedTurn(
      2,
      "Audit the composer dock height",
      "Composer dock pins cleanly under the transcript with zero overlap.",
    ),
    {
      dir: "mux",
      kind: "user_message",
      msg: { text: "Refactor the retry loop in fetchClient.ts", promptId: "p-3", turnId: "turn-3" },
    },
    {
      dir: "mux",
      kind: "turn_started",
      msg: { prompt: "Refactor the retry loop in fetchClient.ts", promptId: "p-3", turnId: "turn-3" },
    },

    {
      dir: "in",
      kind: "agent_message_chunk",
      msg: sessionUpdate({
        sessionUpdate: "agent_message_chunk",
        content: { type: "text", text: "Running the existing retry tests before updating backoff limits." },
      }),
    },
  ];
  const initialEvents = makeEvents(sessionId, initialSteps);
  const session = summarizeEvents(initialEvents, {
    sessionId,
    title: "Refactor retry loop (steer-send)",
    harness: "claude",
    status: "running",
    steering: true,
    turn: {
      turnId: "turn-3",
      promptId: "p-3",
      startedAt: BASE_AT + 1000,
      prompt: "Refactor the retry loop in fetchClient.ts",
    },
  });

  return {
    id: "steer-send",
    label: "Steer send (mid-turn)",
    description:
      "Sends a live steer prompt during an active running turn and verifies zero row remounts, flashes, or layout jolts.",
    viewport: { width: 900, height: 760 },
    session,
    initialEvents,
    duringEvents: [],
    afterEvents: [
      {
        dir: "in",
        kind: "agent_message_chunk",
        msg: {
          jsonrpc: "2.0",
          method: "session/update",
          params: {
            sessionId: "agent-1",
            _meta: { acpmux: { segment: "seg-steer-after" } },
            update: {
              sessionUpdate: "agent_message_chunk",
              content: { type: "text", text: "All retry tests pass with the tighter cap." },
            },
          },
        },
      },
    ],
    interaction: "steer-send",
    readyText: "Running the existing retry tests",
    duringReadyText: "Keep jitter capped at 250ms",
    afterReadyText: "All retry tests pass with the tighter cap.",
  };
}

function markdownEmphasisScenario(): SlimScenarioSpec {
  const sessionId = "0190a000-0000-7000-8000-00000000aa02";
  const initialSteps: SlimScenarioEventStep[] = [
    ...completedTurn(
      1,
      "Check nested markdown emphasis rules",
      "Baseline reply with **bold**, *italic*, and `inline code`.",
    ),
    {
      dir: "mux",
      kind: "user_message",
      msg: { text: "Stream nested emphasis with punctuation", promptId: "p-2", turnId: "turn-2" },
    },
    {
      dir: "mux",
      kind: "turn_started",
      msg: { prompt: "Stream nested emphasis with punctuation", promptId: "p-2", turnId: "turn-2" },
    },
    {
      dir: "in",
      kind: "agent_message_chunk",
      msg: sessionUpdate({
        sessionUpdate: "agent_message_chunk",
        content: { type: "text", text: "Emphasis audit:\n\n- **Bold with *nested italic* and (parens)**\n" },
      }),
    },
  ];
  const initialEvents = makeEvents(sessionId, initialSteps);
  const session = summarizeEvents(initialEvents, {
    sessionId,
    title: "Markdown emphasis streaming",
    harness: "codex",
    status: "running",
    steering: true,
  });

  return {
    id: "markdown-emphasis",
    label: "Markdown emphasis",
    description:
      "Streams nested bold/italic/punctuation emphasis, inline code, blockquotes, and fenced blocks chunk by chunk.",
    viewport: { width: 900, height: 760 },
    session,
    initialEvents,
    duringEvents: [
      {
        dir: "in",
        kind: "agent_message_chunk",
        msg: sessionUpdate({
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: "- _Italic wrapping **strong punctuation!**_ next to `renderMarkdown()`\n" },
        }),
      },
      {
        dir: "in",
        kind: "agent_message_chunk",
        msg: sessionUpdate({
          sessionUpdate: "agent_message_chunk",
          content: {
            type: "text",
            text: '\n> Quote with ***triple emphasis*** and **quoted "strong"** text.\n\n```ts\nconst ok = true;\n```\n',
          },
        }),
      },
    ],
    afterEvents: [
      {
        dir: "in",
        kind: "agent_message_chunk",
        msg: sessionUpdate({
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: "\nEmphasis check complete." },
        }),
      },
      { dir: "mux", kind: "turn_end", msg: { stopReason: "end_turn", turnId: "turn-2" } },
      { dir: "mux", kind: "turn_result", msg: { status: "completed", stopReason: "end_turn", turnId: "turn-2" } },
    ],
    interaction: "markdown-emphasis",
    readyText: "Emphasis audit:",
    duringReadyText: "renderMarkdown()",
    afterReadyText: "Emphasis check complete.",
  };
}

function annotationNewlinesScenario(): SlimScenarioSpec {
  const sessionId = "0190a000-0000-7000-8000-00000000aa03";
  const initialSteps: SlimScenarioEventStep[] = [
    ...completedTurn(
      1,
      "Summarize the scroll layer invariant",
      "The annotation marker and open editor live inside the scroller layer so scroll moves them in the same painted frame.",
    ),
    ...completedTurn(
      2,
      "Explain multi-line annotation editing",
      "When a reader highlights text in an assistant reply and opens the annotation editor, adding or removing newlines inside the comment box should resize cleanly without jolting the anchored popover or surrounding transcript rows.",
    ),
    ...completedTurn(
      3,
      "Confirm the final paragraph stays visible",
      "Final confirmation paragraph: every row above and below the highlighted passage stays planted on its pixel row while the editor grows and shrinks.",
    ),
  ];
  const initialEvents = makeEvents(sessionId, initialSteps);
  const session = summarizeEvents(initialEvents, {
    sessionId,
    title: "Annotation newlines stability",
    harness: "codex",
    status: "idle",
    steering: true,
  });

  return {
    id: "annotation-newlines",
    label: "Annotation newlines",
    description:
      "Opens an anchored annotation editor on highlighted text, inserts multiple newlines, then deletes them while asserting zero jolt.",
    viewport: { width: 900, height: 760 },
    session,
    initialEvents,
    duringEvents: [],
    afterEvents: [],
    interaction: "annotation-newlines",
    readyText: "Final confirmation paragraph:",
  };
}

function narrowHatScenario(): SlimScenarioSpec {
  const sessionId = "0190a000-0000-7000-8000-00000000aa04";
  const bgTask = {
    taskId: "bg-slim-1",
    toolCallId: "call-bg-1",
    command: "bun run typecheck",
    description: "Typechecking webviews",
    origin: "bash",
  };
  const initialSteps: SlimScenarioEventStep[] = [
    ...completedTurn(
      1,
      "Resize pane to narrow 390px column",
      "Narrow column layout ready with compact composer controls.",
    ),
    {
      dir: "mux",
      kind: "user_message",
      msg: { text: "Run background typecheck while streaming", promptId: "p-hat", turnId: "turn-hat" },
    },
    {
      dir: "mux",
      kind: "turn_started",
      msg: { prompt: "Run background typecheck while streaming", promptId: "p-hat", turnId: "turn-hat" },
    },
    {
      dir: "in",
      kind: "tool_call",
      msg: sessionUpdate({
        sessionUpdate: "tool_call",
        toolCallId: "call-bg-1",
        title: "bun run typecheck",
        kind: "execute",
        status: "in_progress",
        rawInput: { command: "bun run typecheck", description: "Typechecking webviews", run_in_background: true },
      }),
    },
    {
      dir: "mux",
      kind: "background_task_update",
      msg: { ...bgTask, status: "running" },
    },
    {
      dir: "mux",
      kind: "queued",
      msg: { promptId: "p-queued-1", text: "Follow up with lint check once green", turnId: "turn-hat", position: 1 },
    },
    {
      dir: "in",
      kind: "agent_message_chunk",
      msg: sessionUpdate({
        sessionUpdate: "agent_message_chunk",
        content: { type: "text", text: "Background typecheck is running in the composer hat." },
      }),
    },
  ];
  const initialEvents = makeEvents(sessionId, initialSteps);
  const session = summarizeEvents(initialEvents, {
    sessionId,
    title: "Narrow composer hat (390px)",
    harness: "claude",
    status: "running",
    steering: true,
    queued: 1,
    queue: [{ id: "q-1", prompt: "Follow up with lint check once green", promptId: "p-queued-1", at: BASE_AT + 800 }],
  });

  return {
    id: "narrow-hat",
    label: "Narrow composer hat (390px)",
    description:
      "Renders running background task + queued prompt hat at 390px narrow pane width and streams updates without overflow or jolt.",
    viewport: { width: 390, height: 780 },
    session,
    initialEvents,
    duringEvents: [
      {
        dir: "in",
        kind: "agent_thought_chunk",
        msg: sessionUpdate({
          sessionUpdate: "agent_thought_chunk",
          content: { type: "text", text: "Checking narrow dock insets and hat rim alignment." },
        }),
      },
      {
        dir: "in",
        kind: "agent_message_chunk",
        msg: sessionUpdate({
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: " Narrow hat controls fit cleanly at 390px." },
        }),
      },
    ],
    afterEvents: [
      {
        dir: "in",
        kind: "agent_message_chunk",
        msg: sessionUpdate({
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: " Hat and queued prompt remain aligned with zero overflow." },
        }),
      },
    ],
    interaction: "narrow-hat",
    readyText: "Background typecheck is running",
    duringReadyText: "Narrow hat controls fit cleanly at 390px.",
  };
}

function subagentStreamScenario(): SlimScenarioSpec {
  const sessionId = "0190a000-0000-7000-8000-00000000aa05";
  const initialSteps: SlimScenarioEventStep[] = [
    ...completedTurn(
      1,
      "Kick off parallel subagent verification",
      "Starting the reviewer and auditor subagents in parallel.",
    ),
    {
      dir: "mux",
      kind: "user_message",
      msg: { text: "Audit CSS tokens and verify browser tests", promptId: "p-sub", turnId: "turn-sub" },
    },
    {
      dir: "mux",
      kind: "turn_started",
      msg: { prompt: "Audit CSS tokens and verify browser tests", promptId: "p-sub", turnId: "turn-sub" },
    },
    {
      dir: "in",
      kind: "tool_call",
      msg: sessionUpdate({
        sessionUpdate: "tool_call",
        toolCallId: "sub-reviewer-1",
        title: "Subagent: Code Reviewer",
        kind: "other",
        status: "in_progress",
        rawInput: { subagent_type: "reviewer", description: "Review slim-ui probe invariants" },
      }),
    },
    {
      dir: "in",
      kind: "agent_message_chunk",
      msg: sessionUpdate({
        sessionUpdate: "agent_message_chunk",
        content: { type: "text", text: "Dispatched reviewer subagent; streaming progress updates." },
      }),
    },
  ];
  const initialEvents = makeEvents(sessionId, initialSteps);
  const session = summarizeEvents(initialEvents, {
    sessionId,
    title: "Subagent live stream",
    harness: "claude",
    status: "running",
    steering: true,
  });

  return {
    id: "subagent-stream",
    label: "Subagent stream",
    description:
      "Streams interleaved subagent tool calls, thought updates, and parent assistant chunks through completion.",
    viewport: { width: 900, height: 760 },
    session,
    initialEvents,
    duringEvents: [
      {
        dir: "in",
        kind: "tool_call",
        msg: sessionUpdate({
          sessionUpdate: "tool_call",
          toolCallId: "sub-auditor-2",
          title: "Subagent: Layout Auditor",
          kind: "other",
          status: "in_progress",
          rawInput: { subagent_type: "auditor", description: "Check zero jolt across frames" },
        }),
      },
      {
        dir: "in",
        kind: "agent_message_chunk",
        msg: sessionUpdate({
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: "\n\nReviewer reported zero remounts; waiting on Layout Auditor." },
        }),
      },
    ],
    afterEvents: [
      {
        dir: "in",
        kind: "tool_call_update",
        msg: sessionUpdate({
          sessionUpdate: "tool_call_update",
          toolCallId: "sub-reviewer-1",
          status: "completed",
        }),
      },
      {
        dir: "in",
        kind: "tool_call_update",
        msg: sessionUpdate({
          sessionUpdate: "tool_call_update",
          toolCallId: "sub-auditor-2",
          status: "completed",
        }),
      },
      {
        dir: "in",
        kind: "agent_message_chunk",
        msg: sessionUpdate({
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: "\n\nBoth subagents finished green." },
        }),
      },
      { dir: "mux", kind: "turn_end", msg: { stopReason: "end_turn", turnId: "turn-sub" } },
      { dir: "mux", kind: "turn_result", msg: { status: "completed", stopReason: "end_turn", turnId: "turn-sub" } },
    ],
    interaction: "subagent-stream",
    readyText: "Dispatched reviewer subagent",
    duringReadyText: "Reviewer reported zero remounts",
    afterReadyText: "Both subagents finished green.",
  };
}

export const SLIM_SCENARIO_IDS: readonly SlimScenarioId[] = [
  "steer-send",
  "markdown-emphasis",
  "annotation-newlines",
  "narrow-hat",
  "subagent-stream",
];

const BUILDERS: Record<SlimScenarioId, () => SlimScenarioSpec> = {
  "steer-send": steerSendScenario,
  "markdown-emphasis": markdownEmphasisScenario,
  "annotation-newlines": annotationNewlinesScenario,
  "narrow-hat": narrowHatScenario,
  "subagent-stream": subagentStreamScenario,
};

export function isSlimScenarioId(value: string): value is SlimScenarioId {
  return value in BUILDERS;
}

export function buildSlimScenario(id: SlimScenarioId): SlimScenarioSpec {
  return BUILDERS[id]();
}

export function listSlimScenarios(): Array<{ id: SlimScenarioId; label: string; description: string }> {
  return SLIM_SCENARIO_IDS.map((id) => {
    const spec = BUILDERS[id]();
    return { id, label: spec.label, description: spec.description };
  });
}

/**
 * Turns any loaded `.ndjson` event slice into a runnable scenario:
 * - Hydrates the leading ~70% of the slice on attach (`before.png`),
 * - Streams the trailing events live over `_acpmux/event` (`during.png`),
 * - Settles the final frame (`after.png`).
 */
export function buildEventsReplayScenario(loaded: LoadedNdjson, label?: string): SlimScenarioSpec {
  const all = loaded.events;
  // Find a split point that leaves at least one renderable user/assistant event in `initialEvents`.
  let splitAt = all.length;
  if (all.length >= 4) {
    const target = Math.max(2, Math.floor(all.length * 0.7));
    splitAt = Math.min(all.length - 1, target);
  }
  const initialEvents = all.slice(0, splitAt);
  const tail = all.slice(splitAt);
  const mid = Math.ceil(tail.length / 2);
  const duringEvents: SlimScenarioEventStep[] = tail.slice(0, mid).map((e) => ({
    dir: e.dir,
    kind: e.kind,
    msg: e.msg,
  }));
  const afterEvents: SlimScenarioEventStep[] = tail.slice(mid).map((e) => ({
    dir: e.dir,
    kind: e.kind,
    msg: e.msg,
  }));

  const session = summarizeEvents(initialEvents, {
    sessionId: loaded.session.sessionId,
    title: label ?? loaded.session.title,
    harness: loaded.session.harness,
  });

  return {
    id: label ?? loaded.session.title,
    label: label ?? loaded.session.title,
    description: `Replays ${all.length} events from ${loaded.sourcePath ?? "ndjson"} (${initialEvents.length} initial + ${tail.length} streamed).`,
    viewport: { width: 900, height: 760 },
    session,
    initialEvents,
    duringEvents,
    afterEvents,
    interaction: "replay",
    readyText: "",
  };
}
