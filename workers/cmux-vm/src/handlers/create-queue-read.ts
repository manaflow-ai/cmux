/**
 * GET /v1/internal/create-queue: the operator read of the provider create queue (limits/create-admission.ts), for the
 * control panel. It answers how many creates hold a slot and how many wait, split into people's creates and
 * background ones, with the cap, the mean hold and the oldest hold and wait. Counts only: never a holder, VM or
 * tenant id.
 *
 * Who may read it: a service key from CMUX_VM_SERVICE_KEYS that may act for every team (`teams: null`), the
 * platform's own services. Sessions, API keys and team keys get 404, so the route says nothing to them. No scope is
 * added or granted for it: it reuses the trust those keys already hold, which is wider than this read.
 *
 * `last_hour`: the queue's answers of the last hour, counted (limits/create-tally.ts): admitted, admitted after a
 * wait, refused by reason, and the peak in flight, queued and wait. Memory only: `since_ms` is when the counts start.
 *
 * Queue off (PROVIDER_CREATE_CONCURRENCY "none"): { enabled: false }.
 *
 * `admission`: "fixed" or "adaptive" (PROVIDER_CREATE_ADMISSION). Adaptive adds `limit` (the learned limit now; `cap`
 * is where it started), `floor`, `ceiling`, `in_slow_lane` and `slow_lane` (creates past their soft deadline, and how
 * many of them stop counting), `soft_ms`, `base_slow` (the long-run share of creates going slow) and
 * `held_under` (the limit it may not pass for now after a cut, or null). They are absent until the first create.
 *
 * `addresses`: the last address census (upstream/address-census.ts) the same object keeps, cut to counts: the
 * account's VMs by state, ours against customers', and each network's capacity and held addresses by id (never its
 * slug or range). null when no census has run. It rides here, queue on or off, so the platform's operator census
 * reads both in one call.
 */
import { Schema } from "effect";
import { Effect } from "effect";
import { hashApiKey, isApiKeyShaped } from "../auth/credentials.ts";
import type { ServiceKey } from "../auth/service-keys.ts";
import type { AddressCensus } from "../upstream/address-census.ts";
import type { CreateQueueLastHour } from "../limits/create-tally.ts";
import { backgroundCap, CreateQueueSnapshot, type CreateAdmissionSettings } from "../limits/create-admission.ts";

export const CREATE_QUEUE_READ_PATH = "/v1/internal/create-queue";

export interface CreateQueueReadDeps {
  /** CMUX_VM_SERVICE_KEYS, parsed (never team keys). */
  readonly serviceKeys: ReadonlyArray<ServiceKey>;
  /** null: the queue is off. */
  readonly settings: CreateAdmissionSettings | null;
  /** The queue object's readCreateQueue RPC. */
  readonly read: () => Promise<unknown>;
  /** The queue object's addressCensus RPC: the last census it keeps, or null. */
  readonly addresses: () => Promise<AddressCensus | null>;
  readonly now: () => number;
}

const json = (body: unknown, status: number) =>
  new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json", "cache-control": "no-store" } });

const notFound = () => json({ code: "not_found", message: "Not found" }, 404);

/** The platform-wide service key this bearer names, or null. */
export const platformServiceKey = async (authorization: string | null, keys: ReadonlyArray<ServiceKey>): Promise<ServiceKey | null> => {
  const match = /^Bearer (\S+)$/u.exec(authorization ?? "");
  const token = match?.[1];
  if (token === undefined || !isApiKeyShaped(token)) return null;
  const hash = await Effect.runPromise(hashApiKey(token));
  const key = keys.find((candidate) => candidate.sha256 === hash);
  return key !== undefined && key.teams === null ? key : null;
};

/** The address census cut to counts and network ids. */
export const addressCounts = (census: AddressCensus | null) =>
  census === null
    ? null
    : {
      at: census.at,
      account: census.account,
      owners: census.owners,
      networks: census.networks?.map((n) => ({ id: n.id, capacity: n.capacity, held: n.held, ratio: n.ratio })) ?? null,
      networks_complete: census.networksComplete,
      alerts: census.alerts.length,
    };

/** The queue's last hour (limits/create-tally.ts), counts only, in the read's snake_case. */
export const lastHourOf = (h: CreateQueueLastHour) => ({
  window_ms: h.windowMs,
  since_ms: h.sinceMs,
  admitted: h.admitted,
  admitted_after_wait: h.admittedAfterWait,
  refused: h.refused,
  peak_in_flight: h.peakInFlight,
  peak_queued: h.peakQueued,
  max_wait_ms: h.maxWaitMs,
});

export const handleCreateQueueRead = async (request: Request, deps: CreateQueueReadDeps): Promise<Response> => {
  if (request.method !== "GET") return notFound();
  const key = await platformServiceKey(request.headers.get("authorization"), deps.serviceKeys);
  if (key === null) return notFound();
  const generatedAt = deps.now();
  const addresses = addressCounts(await deps.addresses().catch(() => null));
  if (deps.settings === null) return json({ enabled: false, generated_at_ms: generatedAt, addresses }, 200);
  let snapshot: CreateQueueSnapshot;
  try {
    snapshot = Schema.decodeUnknownSync(CreateQueueSnapshot)(await deps.read());
  } catch {
    console.error(JSON.stringify({ event: "cmux_vm_create_queue_read_failed" }));
    return json({ code: "unavailable", message: "The create queue did not answer" }, 503);
  }
  const body = {
    enabled: true,
    generated_at_ms: generatedAt,
    cap: deps.settings.cap,
    background_cap: backgroundCap(deps.settings.cap),
    queue_wait_ms: deps.settings.queueWaitMs,
    in_flight: snapshot.inFlight,
    in_flight_interactive: snapshot.inFlightInteractive,
    in_flight_background: snapshot.inFlightBackground,
    queued: snapshot.queued,
    queued_interactive: snapshot.queuedInteractive,
    queued_background: snapshot.queuedBackground,
    tenants_holding: snapshot.tenantsHolding,
    mean_hold_ms: snapshot.meanHoldMs,
    oldest_hold_ms: snapshot.oldestHoldMs,
    oldest_wait_ms: snapshot.oldestWaitMs,
    admission: deps.settings.adaptive === undefined ? "fixed" : "adaptive",
    ...(snapshot.adaptive === undefined ? {} : {
      limit: snapshot.adaptive.limit, floor: snapshot.adaptive.floor, ceiling: snapshot.adaptive.ceiling,
      in_slow_lane: snapshot.adaptive.inSlowLane, slow_lane: snapshot.adaptive.slowLane, soft_ms: snapshot.adaptive.softMs,
      base_slow: snapshot.adaptive.baseSlow, held_under: snapshot.adaptive.heldUnder,
    }),
    ...(snapshot.lastHour === undefined ? {} : { last_hour: lastHourOf(snapshot.lastHour) }),
  };
  console.log(JSON.stringify({ event: "cmux_vm_create_queue_read", reader: key.id, ...body }));
  return json({ ...body, addresses }, 200);
};
