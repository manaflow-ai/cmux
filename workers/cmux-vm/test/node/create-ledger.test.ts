import { expect, it } from "vitest";
import { IDEMPOTENCY_HEARTBEAT_MS, IDEMPOTENCY_LEASE_MS, IDEMPOTENCY_TTL_MS, memoryLedgerStorage, TenantLedger, type IdempotencyProgress } from "../../src/limits/ledger.ts";

it("preserves the original client digest across cancellation and starts a fresh binding only after an ordinary record expires", async () => {
  const ledger = new TenantLedger(memoryLedgerStorage());
  expect(await ledger.begin("cancelled-image", "resolved", 0, "original-client")).toEqual({ state: "new" });
  await ledger.reserve("vm", 1, 0, 0, "held-image");
  const id = "vm_00000000000000000000000001";
  await ledger.advance("cancelled-image", { phase: "creating", vmId: id, reservationId: "held-image", context: "provider", createdBy: "service:cloud", dispatch: { state: "ready", token: "initial" } }, 1);
  expect(await ledger.cancelCreation("cancelled-image", id)).toBe("accepted");
  expect(await ledger.begin("cancelled-image", "resolved", IDEMPOTENCY_TTL_MS * 3, "changed-client")).toEqual({ state: "mismatch" });
  expect((await ledger.inspect("cancelled-image"))?.clientFingerprint).toBe("original-client");
  expect(await ledger.begin("cancelled-image", "resolved", IDEMPOTENCY_TTL_MS * 3, "original-client")).toMatchObject({ state: "resume", progress: { phase: "cancelled" } });
  await ledger.begin("ordinary", "resolved", 0, "old-client");
  await ledger.advance("ordinary", { phase: "done", vmId: id }, 1);
  expect(await ledger.begin("ordinary", "different-image", IDEMPOTENCY_TTL_MS * 3, "new-client")).toEqual({ state: "new" });
  expect((await ledger.inspect("ordinary"))?.clientFingerprint).toBe("new-client");
});

const intent: IdempotencyProgress = { phase: "creating", vmId: "vm_00000000000000000000000001", reservationId: "reserved", context: "opaque-context", createdBy: "service:team-vm" };
const held = async () => {
  const storage = memoryLedgerStorage(), ledger = new TenantLedger(storage);
  expect(await ledger.begin("key", "request", 0)).toEqual({ state: "new" });
  expect(await ledger.reserve("vm", 1, 0, 0, "reserved")).toMatchObject({ ok: true });
  await ledger.advance("key", intent, 1);
  return { storage, ledger };
};

it("keeps an uncertain allocation and its quota reservation beyond both retention and reservation deadlines", async () => {
  const { ledger } = await held(), later = IDEMPOTENCY_TTL_MS + 1;
  await ledger.abandon("key", 2);
  await ledger.release("reserved");
  expect(await ledger.reserve("vm", 1, 0, later, "other")).toEqual({ ok: false });
  expect(await ledger.begin("key", "changed request", later)).toEqual({ state: "mismatch" });
  expect(await ledger.begin("key", "request", later)).toEqual({ state: "resume", progress: intent });
  expect(await ledger.creationReservation("key", "another-vm")).toBeNull();
  expect(await ledger.creationReservation("key", "vm_00000000000000000000000001")).toBe("reserved");
  await ledger.advance("key", { phase: "done", vmId: "vm_00000000000000000000000001" }, later + 1);
  expect(await ledger.reserve("vm", 1, 0, later + 2, "freed")).toMatchObject({ ok: true });
  expect(await ledger.begin("key", "request", later + 2)).toEqual({ state: "resume", progress: { phase: "done", vmId: "vm_00000000000000000000000001" } });
});

it("serializes simultaneous claims and refuses a changed allocation or completed journal", async () => {
  const { ledger } = await held();
  await ledger.abandon("key", 2);
  const claims = await Promise.all([ledger.begin("key", "request", 3), ledger.begin("key", "request", 3)]);
  expect(claims.map((r) => r.state)).toEqual(["resume", "in_progress"]);
  if (intent.phase !== "creating") throw Error("not a create intent");
  await expect(ledger.advance("key", { ...intent, vmId: "another-vm" }, 4)).rejects.toThrow("allocation intent changed");
  await ledger.advance("key", { phase: "done", vmId: intent.vmId }, 5);
  await expect(ledger.advance("key", intent, 6)).rejects.toThrow("completed idempotency record");
});

it("rolls quota promotion back when the allocation journal transaction fails", async () => {
  const storage = memoryLedgerStorage();
  let fail = false;
  const ledger = new TenantLedger({ ...storage, transaction: (run) => storage.transaction((tx) => run({ ...tx, put: async (key, value) => {
    if (fail && key.startsWith("idem:")) throw Error("lost write");
    await tx.put(key, value);
  } })) });
  await ledger.begin("key", "request", 0);
  await ledger.reserve("vm", 1, 0, 0, "reserved");
  fail = true;
  await expect(ledger.advance("key", intent, 1)).rejects.toThrow("lost write");
  expect(await ledger.creationReservation("key", "vm_00000000000000000000000001")).toBeNull();
  await ledger.release("reserved");
  expect(await ledger.reserve("vm", 1, 0, 2, "another")).toMatchObject({ ok: true });
});

it("does not reinterpret an expired legacy pending record as permission for a new allocation", async () => {
  const storage = memoryLedgerStorage(), ledger = new TenantLedger(storage);
  await storage.put("idem:legacy", { fingerprint: "original", progress: { phase: "pending" }, leaseUntilMs: 0, expiresMs: 0 });
  await ledger.abandon("legacy", 1);
  await ledger.begin("unrelated", "new", IDEMPOTENCY_TTL_MS + 1);
  expect(await ledger.begin("legacy", "original", IDEMPOTENCY_TTL_MS + 2)).toEqual({ state: "in_progress" });
  expect(await ledger.begin("legacy", "changed", IDEMPOTENCY_TTL_MS + 2)).toEqual({ state: "mismatch" });
});


it("inspects without claiming or renewing and settles committed ownership after the original lease expired", async () => {
  const { ledger } = await held();
  expect((await ledger.inspect("key"))?.leaseUntilMs).toBe(IDEMPOTENCY_LEASE_MS + 1);
  expect(await ledger.inspect("unknown")).toBeNull();
  await expect(ledger.settleCreation("key", "different", IDEMPOTENCY_TTL_MS + 2)).rejects.toThrow("intent changed");
  expect(await ledger.reserve("vm", 1, 0, IDEMPOTENCY_TTL_MS + 2, "other")).toEqual({ ok: false });
  await ledger.settleCreation("key", "vm_00000000000000000000000001", IDEMPOTENCY_TTL_MS + 3);
  expect((await ledger.inspect("key"))?.progress).toEqual({ phase: "done", vmId: "vm_00000000000000000000000001" });
  expect(await ledger.reserve("vm", 1, 0, IDEMPOTENCY_TTL_MS + 4, "other")).toMatchObject({ ok: true });
});

const dispatchable = async () => {
  const ledger = new TenantLedger(memoryLedgerStorage());
  await ledger.begin("fenced", "request", 0);
  await ledger.reserve("vm", 1, 0, 0, "slot");
  await ledger.advance("fenced", { phase: "creating", vmId: "vm_00000000000000000000000001", reservationId: "slot", createdBy: "key:owner", context: "digest", dispatch: { state: "ready", token: "initial" } }, 1);
  return ledger;
};
it("grants only one unknown provider send and fences cancellation beyond retention", async () => {
  const ledger = await dispatchable(), id = "vm_00000000000000000000000001";
  const grants = await Promise.all([ledger.beginCreateSend("fenced", id, "a"), ledger.beginCreateSend("fenced", id, "b")]);
  expect(grants.filter(Boolean)).toHaveLength(1);
  expect(await ledger.cancelCreation("fenced", id)).toBe("accepted");
  expect(await ledger.creationActive("fenced", id)).toBe(false);
  expect(await ledger.beginCreateSend("fenced", id, "late")).toBe(false);
  expect(await ledger.reserve("vm", 1, 0, IDEMPOTENCY_TTL_MS * 2, "replacement")).toEqual({ ok: false });
  await expect(ledger.settleCreation("fenced", id, IDEMPOTENCY_TTL_MS * 2)).rejects.toThrow("intent changed");
  expect(await ledger.begin("fenced", "request", IDEMPOTENCY_TTL_MS * 2)).toMatchObject({ state: "resume", progress: { phase: "creating", cancelRequested: true } });
  expect(await ledger.settleCancellation("fenced", id)).toBe(true);
  expect(await ledger.begin("fenced", "request", IDEMPOTENCY_TTL_MS * 3)).toMatchObject({ state: "resume", progress: { phase: "cancelled" } });
  expect(await ledger.reserve("vm", 1, 0, IDEMPOTENCY_TTL_MS * 3, "replacement")).toMatchObject({ ok: true });
});
it("cancels before dispatch immediately and never reopens the original key", async () => {
  const ledger = await dispatchable(), id = "vm_00000000000000000000000001";
  expect(await ledger.cancelCreation("fenced", id)).toBe("accepted");
  expect((await ledger.inspect("fenced"))?.progress).toMatchObject({ phase: "cancelled" });
  expect(await ledger.beginCreateSend("fenced", id, "late")).toBe(false);
  expect(await ledger.begin("fenced", "request", IDEMPOTENCY_TTL_MS * 5)).toMatchObject({ state: "resume", progress: { phase: "cancelled" } });
});
it("allows a verified rejection to reopen only its own send and refuses legacy cancellation", async () => {
  const ledger = await dispatchable(), id = "vm_00000000000000000000000001";
  expect(await ledger.beginCreateSend("fenced", id, "first")).toBe(true);
  expect(await ledger.rejectCreateSend("fenced", id, "not-first")).toBe(false);
  expect(await ledger.rejectCreateSend("fenced", id, "first")).toBe(true);
  expect(await ledger.beginCreateSend("fenced", id, "second")).toBe(true);
  expect(await ledger.rejectCreateSend("fenced", id, "first")).toBe(false);
  await ledger.cancelCreation("fenced", id);
  expect(await ledger.rejectCreateSend("fenced", id, "second")).toBe(true);
  expect((await ledger.inspect("fenced"))?.progress).toMatchObject({ phase: "cancelled" });
  const legacy = await held();
  expect(await legacy.ledger.cancelCreation("key", id)).toBe("legacy");
  expect(await legacy.ledger.beginCreateSend("key", id, "unsafe")).toBe(false);
});

it("lets a same-key resend take over a claim whose request died, without waiting out the old ten-minute lease", async () => {
  const ledger = new TenantLedger(memoryLedgerStorage());
  expect(await ledger.begin("cloud-create:m", "request", 0)).toEqual({ state: "new" });
  // The first request is cut off (deploy) before any provider call: nothing renews its claim.
  expect(await ledger.begin("cloud-create:m", "request", 30_000)).toEqual({ state: "in_progress" });
  // Two minutes on, well inside the old ten-minute lease, the resend owns the claim.
  expect(await ledger.begin("cloud-create:m", "request", 120_000)).toEqual({ state: "new" });
  // The takeover holds the claim: a further resend waits, and the claim is not handed out twice.
  expect(await ledger.begin("cloud-create:m", "request", 120_001)).toEqual({ state: "in_progress" });
});

it("keeps a live request's claim by heartbeat however long it runs, and never revives a lapsed one", async () => {
  const ledger = new TenantLedger(memoryLedgerStorage());
  await ledger.begin("live", "request", 0);
  for (let t = IDEMPOTENCY_HEARTBEAT_MS; t <= 10 * 60_000; t += IDEMPOTENCY_HEARTBEAT_MS) await ledger.renew("live", t);
  expect(await ledger.begin("live", "request", 10 * 60_000 + 1)).toEqual({ state: "in_progress" });
  await ledger.begin("dead", "request", 0);
  await ledger.renew("dead", IDEMPOTENCY_LEASE_MS + 1);
  expect(await ledger.begin("dead", "request", IDEMPOTENCY_LEASE_MS + 2)).toEqual({ state: "new" });
});

it("fences abandon, renew and advance by claim holder so a lapsed holder cannot drop or extend a successor claim", async () => {
  const ledger = new TenantLedger(memoryLedgerStorage());
  const takeoverAt = IDEMPOTENCY_LEASE_MS + 1;
  expect(await ledger.begin("fenced-claimed", "request", 0, undefined, undefined, "holder-a")).toEqual({ state: "new" });
  expect(await ledger.begin("fenced-claimed", "request", takeoverAt, undefined, undefined, "holder-b")).toEqual({ state: "new" });
  // Stale holder A tries to abandon and renew after holder B took over.
  await ledger.abandon("fenced-claimed", takeoverAt + 10, "holder-a");
  await ledger.renew("fenced-claimed", takeoverAt + 20, "holder-a");
  await expect(ledger.advance("fenced-claimed", { phase: "done", vmId: "vm_00000000000000000000000001" }, takeoverAt + 25, "holder-a")).rejects.toThrow("idempotency claim expired");
  const afterStale = await ledger.inspect("fenced-claimed");
  expect(afterStale).not.toBeNull();
  expect(afterStale?.progress).toEqual({ phase: "claimed" });
  expect(afterStale?.holder).toBe("holder-b");
  expect(afterStale?.leaseUntilMs).toBe(takeoverAt + IDEMPOTENCY_LEASE_MS);
  expect(await ledger.begin("fenced-claimed", "request", takeoverAt + 30, undefined, undefined, "holder-c")).toEqual({ state: "in_progress" });
  // Active holder B can still renew and abandon its own claim.
  await ledger.renew("fenced-claimed", takeoverAt + 40, "holder-b");
  expect((await ledger.inspect("fenced-claimed"))?.leaseUntilMs).toBe(takeoverAt + 40 + IDEMPOTENCY_LEASE_MS);
  await ledger.abandon("fenced-claimed", takeoverAt + 50, "holder-b");
  expect(await ledger.inspect("fenced-claimed")).toBeNull();
  expect(await ledger.begin("fenced-claimed", "request", takeoverAt + 51, undefined, undefined, "holder-c")).toEqual({ state: "new" });
});

it("fences abandon and renew on a resumed creating claim and stays backward-compatible with legacy records without a holder", async () => {
  const storage = memoryLedgerStorage(), ledger = new TenantLedger(storage);
  expect(await ledger.begin("fenced-creating", "request", 0, undefined, undefined, "holder-a")).toEqual({ state: "new" });
  await ledger.reserve("vm", 1, 0, 0, "slot-a");
  const creating: IdempotencyProgress = { phase: "creating", vmId: "vm_00000000000000000000000001", reservationId: "slot-a", context: "ctx", createdBy: "service:team-vm" };
  await ledger.advance("fenced-creating", creating, 1, "holder-a");
  const takeoverAt = IDEMPOTENCY_LEASE_MS + 10;
  expect(await ledger.begin("fenced-creating", "request", takeoverAt, undefined, undefined, "holder-b")).toEqual({ state: "resume", progress: creating });
  // Late abandon/renew/advance from holder A must leave holder B lease intact.
  await ledger.abandon("fenced-creating", takeoverAt + 5, "holder-a");
  await ledger.renew("fenced-creating", takeoverAt + 10, "holder-a");
  await expect(ledger.advance("fenced-creating", { phase: "done", vmId: creating.vmId }, takeoverAt + 15, "holder-a")).rejects.toThrow("idempotency claim expired");
  expect((await ledger.inspect("fenced-creating"))?.leaseUntilMs).toBe(takeoverAt + IDEMPOTENCY_LEASE_MS);
  expect((await ledger.inspect("fenced-creating"))?.holder).toBe("holder-b");
  expect(await ledger.begin("fenced-creating", "request", takeoverAt + 20, undefined, undefined, "holder-c")).toEqual({ state: "in_progress", progress: creating });
  // Active holder B abandoning releases the lease for C to resume.
  await ledger.abandon("fenced-creating", takeoverAt + 25, "holder-b");
  expect(await ledger.begin("fenced-creating", "request", takeoverAt + 26, undefined, undefined, "holder-c")).toEqual({ state: "resume", progress: creating });

  // Legacy record stored without holder: unfenced caller works, and a fenced takeover blocks late unfenced abandon/renew.
  await storage.put("idem:legacy-no-holder", { fingerprint: "request", progress: { phase: "claimed" }, leaseUntilMs: IDEMPOTENCY_LEASE_MS, expiresMs: IDEMPOTENCY_TTL_MS });
  await ledger.renew("legacy-no-holder", 10);
  expect((await ledger.inspect("legacy-no-holder"))?.leaseUntilMs).toBe(10 + IDEMPOTENCY_LEASE_MS);
  const legacyTakeoverAt = 10 + IDEMPOTENCY_LEASE_MS + 1;
  expect(await ledger.begin("legacy-no-holder", "request", legacyTakeoverAt, undefined, undefined, "holder-b")).toEqual({ state: "new" });
  await ledger.abandon("legacy-no-holder", legacyTakeoverAt + 5);
  await ledger.renew("legacy-no-holder", legacyTakeoverAt + 10);
  expect((await ledger.inspect("legacy-no-holder"))?.holder).toBe("holder-b");
  expect((await ledger.inspect("legacy-no-holder"))?.leaseUntilMs).toBe(legacyTakeoverAt + IDEMPOTENCY_LEASE_MS);

  // Reverse rolling-deploy case: legacy caller (no holder) takes over a lapsed fenced claim; old holder A cannot touch it.
  expect(await ledger.begin("fenced-to-legacy", "request", 0, undefined, undefined, "holder-a")).toEqual({ state: "new" });
  expect(await ledger.begin("fenced-to-legacy", "request", takeoverAt)).toEqual({ state: "new" });
  await ledger.abandon("fenced-to-legacy", takeoverAt + 5, "holder-a");
  await ledger.renew("fenced-to-legacy", takeoverAt + 10, "holder-a");
  expect((await ledger.inspect("fenced-to-legacy"))?.progress).toEqual({ phase: "claimed" });
  expect((await ledger.inspect("fenced-to-legacy"))?.holder).toBeUndefined();
  expect((await ledger.inspect("fenced-to-legacy"))?.leaseUntilMs).toBe(takeoverAt + IDEMPOTENCY_LEASE_MS);
});
