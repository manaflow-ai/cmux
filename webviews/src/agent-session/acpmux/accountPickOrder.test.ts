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
  const fork = order.afterPending(
    "s:1",
    async () => {
      forks++;
      return route;
    },
    refused,
  );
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
    gate.release(false);
    await expect(waiting).rejects.toThrow("account refused");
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

test("a chat pick and a family pick serialize their shared default while another family proceeds", async () => {
  const order = new AccountPickOrder();
  const gate = deferred();
  const calls: string[] = [];
  let familyDefault = "old";
  const first = order.enqueue(
    "s:1",
    async () => {
      calls.push("chat A");
      await gate.promise;
      familyDefault = "A";
      calls.push("default A");
      return true;
    },
    "f:claude",
  );
  const second = order.enqueue("f:claude", async () => {
    familyDefault = "B";
    calls.push("default B");
    return true;
  });
  await order.enqueue("f:codex", async () => {
    calls.push("codex");
    return true;
  }).result;
  const before = calls.slice();
  gate.release(true);
  await Promise.all([first.result, second.result]);
  expect(before).toEqual(["chat A", "codex"]);
  expect(familyDefault).toBe("B");
  expect(calls).toEqual(["chat A", "codex", "default A", "default B"]);
});

test("two chats in one family serialize their defaults and a fork waits for its own pick", async () => {
  const order = new AccountPickOrder();
  const gate = deferred();
  const calls: string[] = [];
  let familyDefault = "old";
  const first = order.enqueue(
    "s:1",
    async () => {
      calls.push("A:start");
      await gate.promise;
      familyDefault = "A";
      calls.push("A:commit");
      return true;
    },
    "f:claude",
  );
  const second = order.enqueue(
    "s:2",
    async () => {
      familyDefault = "B";
      calls.push("B:commit");
      return true;
    },
    "f:claude",
  );
  const fork = order.afterPending(
    "s:2",
    async () => {
      calls.push("fork");
      return familyDefault;
    },
    refused,
  );
  await order.enqueue(
    "s:3",
    async () => {
      calls.push("other");
      return true;
    },
    "f:codex",
  ).result;
  const before = calls.slice();
  gate.release(true);
  await Promise.all([first.result, second.result]);
  const result = await fork;
  expect(before).toEqual(["A:start", "other"]);
  expect(familyDefault).toBe("B");
  expect(result).toBe("B");
  expect(calls).toEqual(["A:start", "other", "A:commit", "B:commit", "fork"]);
});

test("a refusal does not strand the shared family queue", async () => {
  const order = new AccountPickOrder();
  const gate = deferred();
  let route = "old";
  const first = order.enqueue(
    "s:1",
    async () => {
      await gate.promise;
      throw new Error("rpc");
    },
    "f:claude",
  );
  const second = order.enqueue("f:claude", async () => {
    route = "new";
    return true;
  });
  gate.release(false);
  await first.result.catch(() => undefined);
  expect(await second.result).toBe(true);
  expect(route).toBe("new");
});

test("family revision and pending read track a chat's default write", async () => {
  const order = new AccountPickOrder();
  const gate = deferred();
  const revision = order.revision("f:claude");
  const first = order.enqueue("s:1", () => gate.promise, "f:claude");
  const nextRevision = order.revision("f:claude");
  const pending = order.settled("f:claude");
  gate.release(true);
  await first.result;
  await pending;
  expect(nextRevision).not.toBe(revision);
  expect(pending).toBeDefined();
  expect(order.settled("f:claude")).toBeUndefined();
});

test("same session stays ordered across different family keys", async () => {
  const order = new AccountPickOrder();
  const gate = deferred();
  const calls: string[] = [];
  const first = order.enqueue(
    "s:1",
    async () => {
      await gate.promise;
      calls.push("A");
      return true;
    },
    "f:claude",
  );
  const second = order.enqueue(
    "s:1",
    async () => {
      calls.push("B");
      return true;
    },
    "f:codex",
  );
  gate.release(true);
  await Promise.all([first.result, second.result]);
  expect(calls).toEqual(["A", "B"]);
});

test("retarget waits for its destination account while unrelated families proceed", async () => {
  const order = new AccountPickOrder();
  const gate = deferred();
  let route = "old";
  let sent = 0;
  order.enqueue("f:codex", async () => {
    await gate.promise;
    route = "new";
    return true;
  });
  const fork = order.afterPending(
    "s:claude",
    async () => {
      sent++;
      return route;
    },
    refused,
    "f:codex",
  );
  await order.enqueue("f:other", async () => true).result;
  const before = sent;
  gate.release(true);
  expect(await fork).toBe("new");
  expect(before).toBe(0);
  expect(sent).toBe(1);
});

test("a new source pick during the destination wait is included", async () => {
  const order = new AccountPickOrder();
  const destination = deferred();
  const source = deferred();
  let sent = 0;
  order.enqueue("f:codex", () => destination.promise);
  const fork = order.afterPending("s:claude", async () => ++sent, refused, "f:codex");
  const newer = order.enqueue("s:claude", () => source.promise);
  destination.release(true);
  await order.settled("f:codex");
  const before = sent;
  source.release(true);
  await newer.result;
  expect(await fork).toBe(1);
  expect(before).toBe(0);
});

test("a destination refusal settled during a source wait still blocks the fork", async () => {
  const order = new AccountPickOrder();
  const source = deferred();
  let sent = 0;
  order.enqueue("s:claude", () => source.promise);
  const fork = order.afterPending("s:claude", async () => ++sent, refused, "f:codex");
  await order.enqueue("f:codex", async () => false).result;
  source.release(true);
  await expect(fork).rejects.toThrow("account refused");
  expect(sent).toBe(0);
  expect(await order.afterPending("s:claude", async () => ++sent, refused, "f:codex")).toBe(1);
});

test("a superseded destination refusal recovers while the source is pending", async () => {
  const order = new AccountPickOrder();
  const source = deferred();
  const destination = deferred();
  order.enqueue("s:claude", () => source.promise);
  order.enqueue("f:codex", () => destination.promise);
  const fork = order.afterPending("s:claude", async () => "forked", refused, "f:codex");
  const newer = order.enqueue("f:codex", async () => true);
  destination.release(false);
  await newer.result;
  source.release(true);
  expect(await fork).toBe("forked");
});

test("destination success cannot mask a source refusal", async () => {
  const order = new AccountPickOrder();
  const source = deferred();
  const destination = deferred();
  let sent = 0;
  order.enqueue("s:claude", () => source.promise);
  order.enqueue("f:codex", () => destination.promise);
  const fork = order.afterPending("s:claude", async () => ++sent, refused, "f:codex");
  source.release(false);
  destination.release(true);
  await expect(fork).rejects.toThrow("account refused");
  expect(sent).toBe(0);
});
