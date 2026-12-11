import { expect, test } from "bun:test";
import { AccountPickOrder } from "./accountPickOrder";

const deferred = () => {
  let release: (value: boolean) => void = () => undefined;
  const promise = new Promise<boolean>((resolve) => {
    release = resolve;
  });
  return { promise, release };
};
const refused = () => new Error("account refused");

test("same-chat writes are ordered; another chat's pick does not invalidate its revision", async () => {
  const order = new AccountPickOrder();
  const calls: string[] = [];
  const b = deferred();
  const first = order.enqueue("s:1", async () => {
    calls.push("B:start");
    await b.promise;
    calls.push("B:commit");
    return true;
  });
  const second = order.enqueue("s:1", async () => {
    calls.push("A:commit");
    return true;
  });
  const revision = order.revision("s:1");
  await order.enqueue("s:2", async () => {
    calls.push("other:commit");
    return true;
  }).result;
  expect(calls).toEqual(["B:start", "other:commit"]);
  expect(order.revision("s:1")).toBe(revision);
  expect(order.settled("s:1")).toBeDefined();
  b.release(true);
  await Promise.all([first.result, second.result]);
  expect(calls).toEqual(["B:start", "other:commit", "B:commit", "A:commit"]);
  expect(order.settled("s:1")).toBeUndefined();
});

test("a waiting fork observes a newer pending selection before sending", async () => {
  const order = new AccountPickOrder();
  const b = deferred();
  const a = deferred();
  let route = "old";
  let forks = 0;
  const first = order.enqueue("s:1", async () => {
    await b.promise;
    route = "B";
    return true;
  });
  const fork = order.afterPending("s:1", async () => {
    forks++;
    return route;
  }, refused);
  order.enqueue("s:1", async () => {
    await a.promise;
    route = "A";
    return true;
  });
  b.release(true);
  await first.result;
  expect(forks).toBe(0);
  a.release(true);
  expect(await fork).toBe("A");
  expect(forks).toBe(1);
});

test("a refused or rejected pending pick prevents a fork, then a later deliberate fork can proceed", async () => {
  for (const rejected of [false, true]) {
    const order = new AccountPickOrder();
    const gate = deferred();
    let forks = 0;
    const pick = order.enqueue("s:1", async () => {
      await gate.promise;
      if (rejected) throw new Error("rpc");
      return false;
    });
    const waiting = order.afterPending("s:1", async () => ++forks, refused);
    const assertion = expect(waiting).rejects.toThrow("account refused");
    gate.release(false);
    await assertion;
    await pick.result.catch(() => false);
    expect(forks).toBe(0);
    expect(await order.afterPending("s:1", async () => ++forks, refused)).toBe(1);
  }
});

test("a newer successful selection recovers from an earlier refusal", async () => {
  const order = new AccountPickOrder();
  const gate = deferred();
  order.enqueue("s:1", () => gate.promise);
  const fork = order.afterPending("s:1", async () => "forked", refused);
  order.enqueue("s:1", async () => true);
  gate.release(false);
  expect(await fork).toBe("forked");
});

test("a pending pick in another chat does not delay a fork", async () => {
  const order = new AccountPickOrder();
  const gate = deferred();
  order.enqueue("s:1", () => gate.promise);
  expect(await order.afterPending("s:2", async () => "forked", refused)).toBe("forked");
  gate.release(true);
  await order.settled("s:1");
});
