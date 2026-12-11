import { expect, test } from "bun:test";
import { AccountPickOrder } from "./accountPickOrder";

test("same-scope account picks commit in intent order; another chat can proceed", async () => {
  const order = new AccountPickOrder();
  const calls: string[] = [];
  let release: () => void = () => undefined;
  const gate = new Promise<void>((resolve) => {
    release = resolve;
  });
  const b = order.enqueue("chat:1", async () => {
    calls.push("B:start");
    await gate;
    calls.push("B:commit");
  });
  const a = order.enqueue("chat:1", async () => {
    calls.push("A:commit");
  });
  const other = order.enqueue("chat:2", async () => {
    calls.push("other:commit");
  });
  await other.result;
  expect(calls).toEqual(["B:start", "other:commit"]);
  expect(order.revision).toBe(other.revision);
  expect(order.settled("chat:1")).toBeDefined();
  release();
  await Promise.all([b.result, a.result]);
  await order.settled("chat:1");
  expect(calls).toEqual(["B:start", "other:commit", "B:commit", "A:commit"]);
});

test("a refusal cannot strand the next account choice; old read revisions are invalidated", async () => {
  const order = new AccountPickOrder();
  const readRevision = order.revision;
  const refused = order.enqueue("family:claude", async () => {
    throw new Error("refused");
  });
  const recovered = order.enqueue("family:claude", async () => "work");
  expect(order.revision).not.toBe(readRevision);
  expect(order.revision).not.toBe(refused.revision);
  await expect(refused.result).rejects.toThrow("refused");
  expect(await recovered.result).toBe("work");
  await order.settled("family:claude");
  expect(order.settled("family:claude")).toBeUndefined();
});
