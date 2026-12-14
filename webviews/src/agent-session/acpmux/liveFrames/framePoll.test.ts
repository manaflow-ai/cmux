import { test } from "bun:test";
import assert from "node:assert/strict";
import { createFramePoll } from "./framePoll";

type Reply = { seq: number; frame?: string };
function deferred() {
  let resolve!: (reply: Reply) => void;
  let reject!: (reason: Error) => void;
  const promise = new Promise<Reply>((yes, no) => {
    resolve = yes;
    reject = no;
  });
  return { promise, resolve, reject };
}

function source() {
  const requests: { seq: number; reply: ReturnType<typeof deferred> }[] = [];
  const frames: string[] = [];
  const poll = createFramePoll((seq) => {
    const reply = deferred();
    requests.push({ seq, reply });
    return reply.promise;
  }, (frame: string) => frames.push(frame));
  return { poll, requests, frames };
}

test("completed reads advance the sequence including empty replies", async () => {
  const { poll, requests, frames } = source();
  const first = poll.pull();
  requests[0]!.reply.resolve({ seq: 4, frame: "first" });
  await first;
  const second = poll.pull();
  requests[1]!.reply.resolve({ seq: 8 });
  await second;
  const third = poll.pull();
  requests[2]!.reply.resolve({ seq: 9, frame: "third" });
  await third;
  assert.deepEqual(requests.map((r) => r.seq), [0, 4, 8]);
  assert.deepEqual(frames, ["first", "third"]);
});

test("concurrent ticks share one outstanding read", async () => {
  const { poll, requests, frames } = source();
  const first = poll.pull();
  const second = poll.pull();
  const count = requests.length;
  for (const r of requests) r.reply.resolve({ seq: 4, frame: "first" });
  await Promise.all([first, second]);
  assert.equal(count, 1);
  assert.deepEqual(frames, ["first"]);
});

test("a disposed source ignores its pending reply", async () => {
  const { poll, requests, frames } = source();
  const first = poll.pull();
  poll.dispose();
  requests[0]!.reply.resolve({ seq: 6, frame: "retired" });
  await first;
  assert.deepEqual(frames, []);
});

test("a disposed source does not start later reads", async () => {
  const { poll, requests } = source();
  poll.dispose();
  const next = poll.pull();
  const count = requests.length;
  for (const r of requests) r.reply.resolve({ seq: 1 });
  await next;
  assert.equal(count, 0);
});

test("a replacement source starts at zero and keeps its own frame", async () => {
  const old = source();
  const first = old.poll.pull();
  old.poll.dispose();
  const current = source();
  const second = current.poll.pull();
  current.requests[0]!.reply.resolve({ seq: 2, frame: "current" });
  await second;
  old.requests[0]!.reply.resolve({ seq: 19, frame: "retired" });
  await first;
  assert.equal(current.requests[0]!.seq, 0);
  assert.deepEqual(current.frames, ["current"]);
  assert.deepEqual(old.frames, []);
});

test("a rejected read leaves the last sequence available for retry", async () => {
  const { poll, requests, frames } = source();
  const first = poll.pull();
  requests[0]!.reply.resolve({ seq: 4, frame: "first" });
  await first;
  const second = poll.pull();
  requests[1]!.reply.reject(new Error("offline"));
  await second;
  const third = poll.pull();
  requests[2]!.reply.resolve({ seq: 5, frame: "recovered" });
  await third;
  assert.deepEqual(requests.map((r) => r.seq), [0, 4, 4]);
  assert.deepEqual(frames, ["first", "recovered"]);
});
