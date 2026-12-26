import { Schema } from "effect";
import { expect, it } from "vitest";
import { SERVICE_CREATE_OVER_MS as OVER } from "../../src/handlers/over-service-creations.ts";
import { CREATE_SEND_GRACE_MS, IDEMPOTENCY_LEASE_MS, IdempotencyRecord, memoryLedgerStorage, TenantLedger } from "../../src/limits/ledger.ts";

const VM = "vm_00000000000000000000000001", KEY = "key", BY = "service:cloud";
const at = "1970-01-01T00:00:00.000Z";
const receipt = { id: VM, displayName: null, labels: {}, idleTimeoutSeconds: 600 };
/** One create of a service, sent once at 0, that holds the team's only slot. */
const sent = async () => {
  const ledger = new TenantLedger(memoryLedgerStorage());
  await ledger.begin(KEY, "request", 0, undefined, undefined, "first");
  await ledger.reserve("vm", 1, 0, 0, "slot");
  const intent = { createdAt: at, receipt, probe: { provider: "p", environment: "test", request: "r" }, floors: {} };
  await ledger.advance(KEY, Schema.decodeUnknownSync(IdempotencyRecord.fields.progress)({ phase: "creating", vmId: VM, reservationId: "slot", context: "c", createdBy: BY, intent, dispatch: { state: "ready", token: "0" } }), 0, "first");
  expect(await ledger.beginCreateSend(KEY, VM, "1", 0)).toBe(true);
  return ledger;
};
const free = async (ledger: TenantLedger, nowMs: number) => (await ledger.reserve("vm", 1, 0, nowMs, "other")).ok;

it("ends a create only once it is over, and its slot goes to the next one", async () => {
  const ledger = await sent();
  expect(await ledger.endOverCreation(KEY, VM, 0, OVER, OVER - 1)).toBe(false);
  expect(await free(ledger, OVER - 1)).toBe(false);
  expect(await ledger.endOverCreation(KEY, VM, 0, OVER, OVER)).toBe(true);
  expect(await free(ledger, OVER)).toBe(true);
  expect(await ledger.beginCreateSend(KEY, VM, "2", OVER)).toBe(false); // no send under this key ever again
  expect(await ledger.endOverCreation(KEY, VM, 0, OVER, OVER)).toBe(false);
});

it("a resend between the read of the slug and the end keeps the slot", async () => {
  const ledger = await sent(), now = OVER + 5;
  expect(await ledger.beginCreateSend(KEY, VM, "2", now)).toBe(true);
  expect(await ledger.endOverCreation(KEY, VM, 0, OVER, now)).toBe(false);
  expect(await free(ledger, now)).toBe(false);
});

it("a request that still holds the key keeps the slot, whatever its age", async () => {
  const ledger = await sent();
  for (let ms = 0; ms <= OVER; ms += IDEMPOTENCY_LEASE_MS / 3) await ledger.renew(KEY, ms, "first");
  expect(await ledger.endOverCreation(KEY, VM, 0, OVER, OVER)).toBe(false);
  expect(await ledger.endOverCreation(KEY, VM, 0, OVER, OVER + IDEMPOTENCY_LEASE_MS)).toBe(true);
});

it("never ends a send younger than the provider's grace, another VM's create or a finished one", async () => {
  const ledger = await sent();
  expect(await ledger.endOverCreation(KEY, VM, 0, 1, CREATE_SEND_GRACE_MS - 1)).toBe(false);
  expect(await ledger.endOverCreation(KEY, "vm_00000000000000000000000002", 0, OVER, OVER)).toBe(false);
  await ledger.settleCreation(KEY, VM, 1);
  expect(await ledger.endOverCreation(KEY, VM, 0, OVER, OVER)).toBe(false);
});
