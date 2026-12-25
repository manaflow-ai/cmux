import assert from "node:assert/strict";
import {
  queueOptimisticUser,
  reconcileOptimisticUserEcho,
  restoreHistoryWithOptimisticUsers,
  type OptimisticUser,
} from "../src/session";
import { groupTurns } from "../src/turns";
import type { AgentEvent } from "../types";

const knownUserCounts = new Map([["same prompt", 1]]);
const queue: OptimisticUser[] = [];
const optimistic = queueOptimisticUser(queue, "same prompt", knownUserCounts);

const oldHistory: AgentEvent[] = [
  { kind: "user", text: "same prompt", eventId: "session:1" },
  { kind: "assistant", text: "old answer", eventId: "session:2" },
];
const restoredBeforeEcho = restoreHistoryWithOptimisticUsers(oldHistory, queue);
assert.deepEqual(restoredBeforeEcho.filter((block) => block.kind === "user").map((block) => block.text), ["same prompt", "same prompt"]);
assert.equal(queue.length, 1, "a same-text historical prompt must not consume the new optimistic prompt");
assert.equal(restoredBeforeEcho.at(-1)?.eventId, optimistic.eventId);

const historyAfterEcho: AgentEvent[] = [
  ...oldHistory,
  { kind: "user", text: "same prompt", eventId: "session:3" },
];
const restoredAfterEcho = restoreHistoryWithOptimisticUsers(historyAfterEcho, queue);
assert.deepEqual(restoredAfterEcho.filter((block) => block.kind === "user").map((block) => block.text), ["same prompt", "same prompt"]);
assert.equal(queue.length, 0, "the delayed transcript echo should reconcile the optimistic prompt");
assert.deepEqual(restoredAfterEcho.map((block) => block.eventId), ["session:1", "session:2", "session:3"]);
assert.deepEqual(restoreHistoryWithOptimisticUsers(historyAfterEcho, queue), restoredAfterEcho,
  "replaying a confirmed prompt again must produce the same transcript");

const liveOptimistic = [{ kind: "user" as const, text: "same prompt", eventId: optimistic.eventId }];
const reconciledLive = reconcileOptimisticUserEcho(liveOptimistic, optimistic, "session:3");
assert.equal(reconciledLive[0]?.eventId, "session:3", "the live echo should promote the visible turn to its stable event ID");

const beforeTruncation = groupTurns([
  { kind: "user", text: "first", eventId: "session:10" },
  { kind: "assistant", text: "answer", open: false, eventId: "session:11" },
  { kind: "user", text: "second", eventId: "session:12" },
  { kind: "assistant", text: "answer", open: false, eventId: "session:13" },
], "idle");
const afterTruncation = groupTurns([
  { kind: "status", text: "(transcript truncated: older events dropped)", eventId: "session:14" },
  { kind: "user", text: "first", eventId: "session:10" },
  { kind: "assistant", text: "answer", open: false, eventId: "session:11" },
  { kind: "user", text: "second", eventId: "session:12" },
  { kind: "assistant", text: "answer", open: false, eventId: "session:13" },
], "idle");
assert.deepEqual(afterTruncation.slice(-2).map((group) => group.id), beforeTruncation.map((group) => group.id));

console.log("optimistic transcript replay and stable turn identity: OK");
