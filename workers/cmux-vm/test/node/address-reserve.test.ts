/**
 * Lane cloud-control-plane-users, gap A. Leo: "We should ensure new users can start Cloud chats reliably even when
 * we're running hundreds of agents ourselves." Our tenants and spares may not take the last 20% of the default
 * network's addresses; a customer's create is never refused for it.
 */
import { expect, it } from "vitest";
import { AddressReserve, parseAddressReserve, STALE_AFTER_MS } from "../../src/limits/address-reserve.ts";
import { CREATE_SLOT_LEASE_MS, CreateAdmissionQueue, durableObjectCreateAdmission, parseInternalBackground } from "../../src/limits/create-admission.ts";
import { memoryLedgerStorage } from "../../src/limits/ledger.ts";
import type { AddressCensus } from "../../src/upstream/address-census.ts";

const AT = Date.parse("2026-11-29T01:00:00Z");
const census = (held: number, at = AT): AddressCensus => ({
  at: new Date(at).toISOString(), account: null, owners: null, alerts: [], networksComplete: true,
  networks: [{ id: "default", slug: null, cidr: null, capacity: 254, held, ratio: held / 254 }],
});

it("refuses ours and spares at the reserve, never a customer", () => {
  const reserve = new AddressReserve();
  reserve.record(census(203)); // 51 free, reserve ceil(254 * 0.2) = 51
  expect(reserve.check("ours", true, 0.2, AT + 1_000)).toMatchObject({ free: 51, reserve: 51 });
  expect(reserve.check("customer", false, 0.2, AT + 1_000)).toBeNull();
  reserve.record(census(202)); // 52 free
  expect(reserve.check("ours", true, 0.2, AT + 1_000)).toBeNull();
});

it("counts creates admitted since the census, once per holder", () => {
  const reserve = new AddressReserve();
  reserve.record(census(200)); // 54 free
  for (const holder of ["a", "b", "b"]) reserve.took(holder);
  expect(reserve.check("ours", true, 0.2, AT)).toBeNull(); // 52 left
  reserve.took("c");
  expect(reserve.check("ours", true, 0.2, AT)).toMatchObject({ free: 51 });
  // A holder already admitted is never refused on its retry.
  expect(reserve.check("c", true, 0.2, AT)).toBeNull();
  // A fresh census starts the count again.
  reserve.record(census(200, AT + 300_000));
  expect(reserve.check("ours", true, 0.2, AT + 300_000)).toBeNull();
});

it("refuses nothing without a fresh census or with the reserve off", () => {
  const reserve = new AddressReserve();
  expect(reserve.check("ours", true, 0.2, AT)).toBeNull();
  reserve.record(census(254));
  expect(reserve.check("ours", true, 0, AT)).toBeNull();
  expect(reserve.check("ours", true, 0.2, AT + STALE_AFTER_MS + 1)).toBeNull();
  expect(reserve.check("ours", true, 0.2, AT + 10_000)?.retryAfterMs).toBe(290_000);
  // A census with no default network (PROVIDER_DEFAULT_NETWORK_ADDRESSES unset) keeps nothing to refuse on.
  const unset = new AddressReserve();
  unset.record({ ...census(254), networks: [{ id: "vpc_bot", slug: null, cidr: "10.166.100.0/24", capacity: 254, held: 254, ratio: 1 }] });
  expect(unset.check("ours", true, 0.2, AT)).toBeNull();
  // A census that could not read the network keeps the last one.
  reserve.record({ ...census(0), networks: null });
  expect(reserve.check("ours", true, 0.2, AT + 10_000)).not.toBeNull();
});

it("parses CUSTOMER_ADDRESS_RESERVE", () => {
  expect(parseAddressReserve(undefined)).toBe(0.2);
  expect(parseAddressReserve("0")).toBe(0);
  expect(parseAddressReserve("0.35")).toBe(0.35);
  expect(parseAddressReserve(".1")).toBe(0.1);
  expect(parseAddressReserve("20%")).toBe(0.2);
  expect(parseAddressReserve("0.95")).toBe(0.9);
});

it("marks our tenants' creates and spares internal, a customer's create and any start not", async () => {
  const calls: Array<[string | undefined, boolean | undefined, number | undefined]> = [];
  const stub = {
    admitCreate: async (_h: string, _c: number, _w: number, _l: number, _b?: boolean, tenant?: string, internal?: boolean, ratio?: number) => {
      calls.push([tenant, internal, ratio]);
      return { admitted: true, waitedMs: 0, inFlight: 1, queued: 0 };
    },
    releaseCreate: async () => undefined,
  };
  const client = durableObjectCreateAdmission(() => stub, { cap: 3, queueWaitMs: 1_000, leaseMs: 55_000 }, { internalTenants: new Set(["ours"]), ratio: 0.2 });
  await client.admit("1", false, "ours", undefined, "create");
  await client.admit("2", false, "customer", undefined, "create");
  await client.admit("3", true, "customer", undefined, "spare");
  await client.admit("4", false, "ours");
  expect(calls).toEqual([["ours", true, 0.2], ["customer", false, 0.2], ["customer", true, 0.2], ["ours", false, 0.2]]);
});

it("keeps the queue's last slot for a customer when our tenants' creates queue as background (A5)", async () => {
  const queue = new CreateAdmissionQueue(memoryLedgerStorage());
  const settings = { cap: 3, queueWaitMs: 0, leaseMs: CREATE_SLOT_LEASE_MS };
  const stub = {
    admitCreate: (holder: string, cap: number, queueWaitMs: number, leaseMs: number, background?: boolean, tenant?: string) =>
      queue.admit(holder, { cap, queueWaitMs, leaseMs }, background === true, tenant),
    releaseCreate: (holder: string) => queue.release(holder),
  };
  const internalTenants = new Set(["ours_a", "ours_b"]);
  const on = durableObjectCreateAdmission(() => stub, settings, { internalTenants, ratio: 0, internalBackground: true });
  // Two of our tenants (each under its own per-tenant cap) and a spare: only two slots between them.
  expect(await on.admit("a1", false, "ours_a", undefined, "create")).toMatchObject({ admitted: true });
  expect(await on.admit("b1", false, "ours_b", undefined, "create")).toMatchObject({ admitted: true });
  expect(await on.admit("spare", true, "ours_b", undefined, "spare")).toMatchObject({ admitted: false });
  expect(await on.admit("b-start", false, "ours_b")).toMatchObject({ admitted: false });
  // The last slot is a customer's person-started create (or AutoCloud takeover).
  expect(await on.admit("customer", false, "team_x", undefined, "create")).toMatchObject({ admitted: true, inFlight: 3 });

  // Off (the default): our tenants' creates are person creates and take every slot.
  const before = new CreateAdmissionQueue(memoryLedgerStorage());
  const off = durableObjectCreateAdmission(() => ({ ...stub, admitCreate: (h: string, c: number, w: number, l: number, b?: boolean, t?: string) => before.admit(h, { cap: c, queueWaitMs: w, leaseMs: l }, b === true, t) }), settings, { internalTenants, ratio: 0 });
  await off.admit("a1", false, "ours_a", undefined, "create");
  await off.admit("a2", false, "ours_a", undefined, "create");
  await off.admit("b1", false, "ours_b", undefined, "create");
  expect(await off.admit("customer", false, "team_x", undefined, "create")).toMatchObject({ admitted: false });
  expect([parseInternalBackground(undefined), parseInternalBackground("1"), parseInternalBackground("TRUE"), parseInternalBackground("yes")]).toEqual([false, true, true, false]);
});
