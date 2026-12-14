import { expect, test } from "bun:test";
import { AccountPickOrder } from "./accountPickOrder";

function gate() {
  let open!: () => void;
  const wait = new Promise<void>((resolve) => (open = resolve));
  return { open, wait };
}

// Two documents have separate pick order instances. Only the browser's named
// lock queue is shared. Reserve at request time, before a chat move resolves.
function panes() {
  const tails = new Map<string, Promise<void>>();
  const locks = {
    request(name: string, run: () => Promise<boolean>) {
      const result = (tails.get(name) ?? Promise.resolve()).then(run);
      tails.set(
        name,
        result.then(
          () => {},
          () => {},
        ),
      );
      return result;
    },
  };
  return [new AccountPickOrder(locks), new AccountPickOrder(locks)] as const;
}

test("a late chat move in one pane cannot overwrite the next pane's family choice", async () => {
  const [one, two] = panes();
  const delayed = gate();
  const writes: string[] = [];
  const first = one.enqueue(
    "s:one",
    async () => {
      await delayed.wait;
      writes.push("first");
      return true;
    },
    "f:claude",
  );
  const second = two.enqueue(
    "s:two",
    async () => {
      writes.push("second");
      return true;
    },
    "f:claude",
  );
  await two.enqueue("f:other", async () => true).result;
  delayed.open();
  await Promise.all([first.result, second.result]);
  expect(writes).toEqual(["first", "second"]);
});

test("a second local pick reserves its place before a later pick in another pane", async () => {
  const [one, two] = panes();
  const delayed = gate();
  const writes: string[] = [];
  const first = one.enqueue(
    "s:one",
    async () => {
      await delayed.wait;
      return false;
    },
    "f:claude",
  );
  const next = one.enqueue(
    "s:one",
    async () => {
      writes.push("next");
      return true;
    },
    "f:claude",
  );
  const last = two.enqueue("f:claude", async () => {
    writes.push("last");
    return true;
  });
  await two.enqueue("f:other", async () => true).result;
  delayed.open();
  expect(await first.result).toBe(false);
  await Promise.all([next.result, last.result]);
  expect(writes).toEqual(["next", "last"]);
});

test("an exception inside the lock runs once and releases the next pane", async () => {
  const [one, two] = panes();
  let calls = 0;
  const first = one.enqueue("f:codex", async () => {
    calls++;
    throw new Error("write failed");
  });
  const next = two.enqueue("f:codex", async () => ++calls === 2);
  const results = await Promise.allSettled([first.result, next.result]);
  expect(results[0].status).toBe("rejected");
  expect(results[1]).toEqual({ status: "fulfilled", value: true });
  expect(calls).toBe(2);
});

test("a host that refuses lock requests keeps the local order", async () => {
  const order = new AccountPickOrder({
    async request() {
      throw new Error("unavailable");
    },
  });
  const delayed = gate();
  const writes: string[] = [];
  const first = order.enqueue("f:codex", async () => {
    await delayed.wait;
    writes.push("first");
    return true;
  });
  const second = order.enqueue("f:codex", async () => {
    writes.push("second");
    return true;
  });
  delayed.open();
  await Promise.all([first.result, second.result]);
  expect(writes).toEqual(["first", "second"]);
});
