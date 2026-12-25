import { expect, test } from "bun:test";
import { HandoffClient } from "./client";

function fixture() {
  const answers: Array<(value: unknown) => void> = [];
  const ids: unknown[] = [];
  let changes = 0;
  const client = new HandoffClient(
    (_, params) => {
      ids.push(params.sessionId);
      return new Promise((resolve) => answers.push(resolve));
    },
    () => changes++,
  );
  return {
    client,
    answers,
    ids,
    get changes() {
      return changes;
    },
  };
}

test("a same-chat attach reselect during the handoff read still ends ready", async () => {
  const { client, answers, ids } = fixture();
  client.select("s1");
  const read = client.refresh();
  client.select("s1");
  answers[0](null);
  await Promise.resolve();
  expect(ids).toEqual(["s1", "s1"]);
  answers[1](null);
  await read;
  expect(client.state.ready).toBe(true);
});

test("a different chat selection prevents the old read from publishing", async () => {
  const { client, answers, ids } = fixture();
  client.select("s1");
  const read = client.refresh();
  client.select("s2");
  answers[0](null);
  await read;
  expect(ids).toEqual(["s1"]);
  expect(client.state.ready).not.toBe(true);
});

test("repeated same-chat reselections have a bounded number of reads", async () => {
  const { client, answers } = fixture();
  client.select("s1");
  const read = client.refresh();
  for (let index = 0; index < 4; index += 1) {
    expect(answers.length).toBe(index + 1);
    client.select("s1");
    answers[index](null);
    await Promise.resolve();
  }
  expect(answers.length).toBe(4);
  await read;
  expect(client.state.ready).not.toBe(true);
});

test("a newer attach that already made the chat ready needs no further reread", async () => {
  const result = fixture();
  const { client, answers, ids } = result;
  client.select("s1");
  const first = client.refresh();
  client.select("s1");
  const second = client.refresh();
  answers[1](null);
  await second;
  answers[0](null);
  await first;
  expect(ids).toEqual(["s1", "s1"]);
  expect(client.state.ready).toBe(true);
  expect(result.changes).toBe(1);
});
