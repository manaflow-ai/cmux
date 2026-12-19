import { expect, test } from "bun:test";
import { accountPickOrder } from "./accountPickOrder";
import { applySessionAccountPick } from "./quickModelMenuModel";
import { AcpmuxDirectClient } from "./direct";

function pendingPick(family: string) {
  let finish!: (ok: boolean) => void;
  const answer = new Promise<boolean>((resolve) => (finish = resolve));
  const pick = accountPickOrder.enqueue(`f:${family}`, () => answer);
  return { finish, result: pick.result };
}

// Exercise startSession through its request boundary without a socket or a real account.
function pane(selectedSessionId?: string) {
  const calls: string[] = [];
  const state = {
    host: {},
    selectedSessionId,
    resetSessionState() {},
    async typed() {},
    selectionGeneration: 1,
    socket: {},
    emit() {},
    routeTrustRefusal() {},
    admissionWaitEnded() {},
    async request(method: string) {
      calls.push(method);
      return { sessionId: "new" };
    },
  };
  const client = Object.assign(Object.create(AcpmuxDirectClient.prototype), state);
  return { client: client as AcpmuxDirectClient, calls, move: () => client.selectionGeneration++ };
}

test("a new chat waits for the latest pending family choice before requesting its session", async () => {
  const { client, calls } = pane();
  const first = pendingPick("alpha");
  const start = client.startSession("alpha");
  const second = pendingPick("alpha");
  const before = calls.slice();
  first.finish(true);
  await first.result;
  const between = calls.slice();
  second.finish(true);
  expect(await start).toBe("new");
  expect(before).toEqual([]);
  expect(between).toEqual([]);
  expect(calls).toEqual(["session/new"]);
});

for (const reason of ["refused", "moved"] as const) {
  test(`a delayed start sends nothing if the pick was ${reason}`, async () => {
    const { client, calls, move } = pane();
    const pick = pendingPick("beta");
    const result = Promise.allSettled([client.startSession("beta")]);
    if (reason === "moved") move();
    pick.finish(reason !== "refused");
    expect((await result)[0]?.status).toBe("rejected");
    expect(calls).toEqual([]);
    expect(await client.startSession("beta")).toBe("new");
  });
}

test("another family's choice leaves a new chat independent", async () => {
  const { client, calls } = pane();
  const pick = pendingPick("gamma");
  const start = client.startSession("delta");
  const before = calls.slice();
  pick.finish(false);
  await pick.result;
  expect(await start).toBe("new");
  expect(before).toEqual(["session/new"]);
});

test("a deferred local switch leaves its old chat at first Send while the account is saving", async () => {
  const { client, calls } = pane("previous");
  const pick = pendingPick("switch");
  const start = client.startSession("switch");
  client.leave();
  pick.finish(true);
  expect(await start).toBe("new");
  expect(calls).toEqual(["session/new"]);
});

test("a successful chat switch with a failed default blocks only the waiting family start", async () => {
  const { client, calls } = pane();
  const accounts = {
    async set() {},
    async setDefault() {
      throw new Error("default refused");
    },
    async list() {
      throw new Error("unexpected list");
    },
  };
  const pick = accountPickOrder.enqueue(
    "s:existing",
    (failed) => applySessionAccountPick(accounts, "existing", "new-route", "partial", failed),
    "f:partial",
  );
  const start = Promise.allSettled([client.startSession("partial")]);
  const fork = accountPickOrder.afterPending(
    "s:existing",
    async () => "ok",
    () => new Error("refused"),
  );
  expect(await pick.result).toBe(true);
  expect(await fork).toBe("ok");
  expect((await start)[0]?.status).toBe("rejected");
  expect(calls).toEqual([]);
});
