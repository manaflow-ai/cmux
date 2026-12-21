// Every send mode the composer has: each key, under each Follow-Up Messages mode, queueing on or
// off, an agent that steers or not, mid-turn or not. Leo, 2026-11-25: queuing and batching the
// person's messages is awkward, "we need to improve them"; this is the table of what each key does.
import { describe, expect, test } from "bun:test";
import {
  type FollowUpFacts,
  type FollowUpMode,
  followUpSteers,
  resolveDeferredSteer,
  returnQueues,
  type SendKey,
  steersBeforeSummary,
  commandReturnSteers,
  hasStreamingReply,
} from "./followUpMode";

type Situation = { working: boolean; agentSteers: boolean; queueing: boolean };

/// The composer's facts for a draft with words in it (Composer.tsx, `followUp`).
function factsOf(s: Situation): FollowUpFacts {
  const steers = s.working && s.agentSteers;
  return { returnSteers: steers, steersAlways: steers && !s.queueing, steersUnseen: !s.working && s.agentSteers };
}

const KEYS: SendKey[] = ["return", "commandReturn", "menuQueue", "menuSteer", "quickOpen"];
const MODES: FollowUpMode[] = ["steer", "queue"];
const bools = [false, true];
const situations: Situation[] = bools.flatMap((working) =>
  bools.flatMap((agentSteers) => bools.map((queueing) => ({ working, agentSteers, queueing }))),
);

/// What each key should do, written out case by case rather than from the code's expressions.
function expected(key: SendKey, mode: FollowUpMode, s: Situation): "steer" | "queue" {
  // An agent that cannot steer can only run a message after the turn.
  if (!s.agentSteers) return "queue";
  // No turn shows: a steer starts one, so nothing waits behind a turn the pane has not drawn.
  // ⌘Return and Send's menu only act mid-turn; idle they are Return.
  if (!s.working) return key === "return" || key === "quickOpen" ? "steer" : "queue";
  // Queueing off: nothing new waits, on any key.
  if (!s.queueing) return "steer";
  switch (key) {
    case "return":
      return mode === "steer" ? "steer" : "queue";
    case "commandReturn":
      return mode === "steer" ? "queue" : "steer";
    case "menuSteer":
      return "steer";
    case "menuQueue":
    case "quickOpen":
      return "queue";
  }
}

describe("followUpSteers: every key in every send mode", () => {
  for (const key of KEYS)
    for (const mode of MODES)
      for (const s of situations)
        test(`${key} ${mode} ${JSON.stringify(s)}`, () => {
          if (!s.working && key !== "return" && key !== "quickOpen") return; // unreachable idle
          const steer = followUpSteers(key, mode, factsOf(s));
          expect(steer ? "steer" : "queue").toBe(expected(key, mode, s));
        });
});

test("Return and ⌘Return always do opposite things mid-turn while queueing is on", () => {
  for (const mode of MODES) {
    const f = factsOf({ working: true, agentSteers: true, queueing: true });
    expect(followUpSteers("return", mode, f)).toBe(!followUpSteers("commandReturn", mode, f));
  }
});

test("Follow-Up Messages on Queue holds Return only when Return would have steered", () => {
  for (const s of situations) {
    const f = factsOf(s);
    expect(returnQueues("queue", f)).toBe(s.working && s.agentSteers && s.queueing);
    expect(returnQueues("steer", f)).toBe(false);
  }
});

test("an empty draft with nothing staged does not steer on Return", () => {
  const f: FollowUpFacts = { returnSteers: false, steersAlways: false, steersUnseen: false };
  for (const mode of MODES) expect(followUpSteers("return", mode, f)).toBe(false);
});

test("steersBeforeSummary keeps default Return steer intent while a new chat starts, and honors Queue mode", () => {
  expect(steersBeforeSummary("steer", true)).toBe(true);
  expect(steersBeforeSummary("steer", false)).toBe(true);
  expect(steersBeforeSummary("queue", true)).toBe(false);
  expect(steersBeforeSummary("queue", false)).toBe(true);
  // Rapid Return on a starting new chat (no summary yet, not working yet):
  const steerModeFacts: FollowUpFacts = {
    returnSteers: false,
    steersAlways: false,
    steersUnseen: steersBeforeSummary("steer", true),
  };
  expect(followUpSteers("return", "steer", steerModeFacts)).toBe(true);
  const queueModeFacts: FollowUpFacts = {
    returnSteers: false,
    steersAlways: false,
    steersUnseen: steersBeforeSummary("queue", true),
  };
  expect(followUpSteers("return", "queue", queueModeFacts)).toBe(false);
});

test("resolveDeferredSteer drops steer intent for non-steering harnesses and Claude slash commands after startup", () => {
  const claudeCommands = [
    { name: "compact" },
    { name: "loop" },
    { name: "cmux:acpmux" },
    { name: "model", source: "cmux" },
    { name: "mcp", source: "cmux", action: "mcp" },
  ];
  const claude = { steering: true, harness: "claude", commands: claudeCommands };
  const claudeVariant = { steering: true, harness: "claude-sr2", commands: claudeCommands };
  const antigravity = { steering: true, harness: "antigravity", commands: claudeCommands };
  const gemini = { steering: false, harness: "gemini", commands: claudeCommands };

  // Plain follow-ups keep steering on steering harnesses and queue on non-steering harnesses.
  expect(resolveDeferredSteer(true, "OH! IT IS", claude)).toBe(true);
  expect(resolveDeferredSteer(true, "OH! IT IS", antigravity)).toBe(true);
  expect(resolveDeferredSteer(true, "OH! IT IS", gemini)).toBe(false);
  expect(resolveDeferredSteer(false, "OH! IT IS", claude)).toBe(false);

  // Claude agent commands typed during startup must wait for their own turn, never steer unread.
  expect(resolveDeferredSteer(true, "/compact", claude)).toBe(false);
  expect(resolveDeferredSteer(true, "  /loop keep checking", claudeVariant)).toBe(false);
  expect(resolveDeferredSteer(true, "/cmux:acpmux ls", claude)).toBe(false);
  expect(resolveDeferredSteer(true, "/mcp enable github", claude)).toBe(false);

  // Slash paths, cmux passthrough commands, and non-Claude harnesses still steer.
  expect(resolveDeferredSteer(true, "/tmp is full", claude)).toBe(true);
  expect(resolveDeferredSteer(true, "/model opus", claude)).toBe(true);
  expect(resolveDeferredSteer(true, "/mcp", claude)).toBe(true);
  expect(resolveDeferredSteer(true, "/compact", antigravity)).toBe(true);
});

test("queuedAhead holds Return FIFO behind an existing queued prompt while keeping ⌘Return steer in queue mode", () => {
  const runningQueued: FollowUpFacts = {
    returnSteers: true,
    steersAlways: false,
    steersUnseen: false,
    queuedAhead: true,
  };
  // Default steer mode: plain Return and ⌘Return both queue FIFO behind the existing queued follow-up.
  expect(returnQueues("steer", runningQueued)).toBe(true);
  expect(commandReturnSteers("steer", runningQueued)).toBe(false);
  expect(followUpSteers("return", "steer", runningQueued)).toBe(false);
  expect(followUpSteers("commandReturn", "steer", runningQueued)).toBe(false);
  // Queue mode: plain Return queues FIFO, and ⌘Return stays an explicit steer escape hatch.
  expect(returnQueues("queue", runningQueued)).toBe(true);
  expect(commandReturnSteers("queue", runningQueued)).toBe(true);
  expect(followUpSteers("return", "queue", runningQueued)).toBe(false);
  expect(followUpSteers("commandReturn", "queue", runningQueued)).toBe(true);
  // Queueing off still steers on every key even with queuedAhead.
  const off: FollowUpFacts = { ...runningQueued, steersAlways: true };
  expect(returnQueues("steer", off)).toBe(false);
  expect(followUpSteers("return", "steer", off)).toBe(true);
  expect(followUpSteers("commandReturn", "steer", off)).toBe(true);
  // Turn handover (running while the queued prompt is starting): plain Return stays queued FIFO.
  const handover: FollowUpFacts = {
    returnSteers: false,
    steersAlways: false,
    steersUnseen: true,
    queuedAhead: true,
  };
  expect(followUpSteers("return", "steer", handover)).toBe(false);
});

test("hasStreamingReply detects active main-turn streaming text and ignores idle/background/empty rows", () => {
  expect(hasStreamingReply([])).toBe(false);
  expect(hasStreamingReply([{ kind: "assistant", streaming: false, text: "Finished." }])).toBe(false);
  expect(hasStreamingReply([{ kind: "assistant", streaming: true, text: "   " }])).toBe(false);
  expect(hasStreamingReply([{ kind: "assistant", streaming: true, inBackground: "sub", text: "Subagent reply" }])).toBe(
    false,
  );
  expect(
    hasStreamingReply([
      { kind: "user", text: "Check freeze" },
      { kind: "assistant", streaming: true, text: "Froze immediately on exit with **0 µs guest CPU over" },
    ]),
  ).toBe(true);
});

test("hasStreamingReply stops at turn/step boundaries and treats textComplete as settled", () => {
  const stale = { kind: "assistant", streaming: true, text: "Earlier reply left streaming" };
  // Stale streaming row behind turnSummary, non-waiting user, main-turn activity, or newer settled assistant.
  expect(hasStreamingReply([stale, { kind: "turnSummary" }])).toBe(false);
  expect(hasStreamingReply([stale, { kind: "user", text: "Next prompt" }])).toBe(false);
  expect(hasStreamingReply([stale, { kind: "user", steer: "landed", text: "Landed steer" }])).toBe(false);
  expect(hasStreamingReply([stale, { kind: "activity" }])).toBe(false);
  expect(hasStreamingReply([stale, { kind: "assistant", streaming: false, text: "Settled reply" }])).toBe(false);
  // Codex marks completed replies textComplete: true while keeping streaming: true until turn end.
  expect(hasStreamingReply([{ kind: "assistant", streaming: true, textComplete: true, text: "Final answer." }])).toBe(
    false,
  );
  expect(
    hasStreamingReply([stale, { kind: "assistant", streaming: true, textComplete: true, text: "Complete." }]),
  ).toBe(false);
  // Waiting steers and background rows below an actively streaming reply do not hide it.
  expect(
    hasStreamingReply([
      { kind: "assistant", streaming: true, text: "Still streaming..." },
      { kind: "user", steer: "waiting", text: "Waiting steer" },
    ]),
  ).toBe(true);
  expect(
    hasStreamingReply([
      { kind: "assistant", streaming: true, text: "Still streaming..." },
      { kind: "activity", inBackground: "sub-1" },
      { kind: "assistant", streaming: false, inBackground: "sub-1", text: "Subagent done" },
      { kind: "turnSummary", inBackground: "sub-1" },
    ]),
  ).toBe(true);
  expect(
    hasStreamingReply([
      { kind: "assistant", streaming: true, text: "Still streaming..." },
      { kind: "assistant", streaming: true, text: "   " },
      { kind: "user", steer: "waiting", text: "Queued steer" },
      { kind: "activity", inBackground: "sub-1" },
    ]),
  ).toBe(true);
});

test("streamingReply holds Return for after the turn so streaming text is never interrupted", () => {
  const streaming: FollowUpFacts = {
    returnSteers: true,
    steersAlways: false,
    steersUnseen: false,
    streamingReply: true,
  };
  expect(returnQueues("steer", streaming)).toBe(true);
  expect(followUpSteers("return", "steer", streaming)).toBe(false);
  expect(followUpSteers("commandReturn", "steer", streaming)).toBe(false);
  expect(returnQueues("queue", streaming)).toBe(true);
  expect(followUpSteers("return", "queue", streaming)).toBe(false);
  expect(followUpSteers("commandReturn", "queue", streaming)).toBe(true);
  // Queueing off still steers on every key.
  const off: FollowUpFacts = { ...streaming, steersAlways: true };
  expect(returnQueues("steer", off)).toBe(false);
  expect(followUpSteers("return", "steer", off)).toBe(true);
  // Annotation send with empty composer draft while streaming still queues.
  const emptyDraftStreaming: FollowUpFacts = {
    returnSteers: false,
    steersAlways: false,
    steersUnseen: false,
    streamingReply: true,
  };
  expect(followUpSteers("return", "steer", emptyDraftStreaming)).toBe(false);
});

test("menuSteer steers into a running turn (same as ⌘Return in queue mode) and respects non-steering agents", () => {
  const running: FollowUpFacts = { returnSteers: true, steersAlways: false, steersUnseen: false };
  expect(followUpSteers("menuSteer", "queue", running)).toBe(true);
  expect(followUpSteers("menuSteer", "queue", { ...running, queuedAhead: true })).toBe(true);
  expect(followUpSteers("menuSteer", "queue", { ...running, streamingReply: true })).toBe(true);
  const noSteer: FollowUpFacts = { returnSteers: false, steersAlways: false, steersUnseen: false };
  expect(followUpSteers("menuSteer", "queue", noSteer)).toBe(false);
});
