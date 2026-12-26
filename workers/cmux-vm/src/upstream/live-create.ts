/** Recovery is confined to an intent's exact unique slug, authorized by its retained create proof. */
import { Effect, Either, Fiber, Option, Redacted, Schema } from "effect";
import { UpstreamId } from "../lib/ids.ts";
import { logTimedEvent, timedPhase, type TimedPhases } from "../lib/timing.ts";
import { timedStep } from "./timing.ts";
import { CREATE_DEADLINE_MARGIN_MS, PROVIDER_CREATE_ANSWER_WAIT_MS, PROVIDER_CREATE_BUDGET_MS, type CreateAdmissionClient, type SendOutcome } from "../limits/create-admission.ts";
import { upstreamIdOf } from "../proofs/tenant-owns-resource.ts";
import { vmImageEvidenceOf } from "../proofs/vm-image.ts";
import { initialNetworkBody } from "./initial-network.ts";
import { makeUpstreamHttp, type CallTrail } from "./live-http.ts";
import { CREATE_EDGE_RULE_MISSING, CREATE_EDGE_RULE_PENDING, CREATE_PAST_DEADLINE, CREATE_QUEUE_FULL, resourceFloorsReached, UpstreamError, UpstreamVm, type SizeRequest, type UpstreamClientService } from "./client.ts";
import type { UpstreamConfig } from "./live.ts";
import { pendingVmCreationEvidenceOf, cancellingVmCreationEvidenceOf, type VmCreationEvidence } from "../proofs/vm-creation.ts";
import { upstreamName } from "./naming.ts";
import type { Environment } from "../policy.ts";
import { vaultTenantMetadata } from "./vault-tenant.ts";

const Receipt = Schema.Struct({ id: UpstreamId, ...UpstreamVm.fields, slug: Schema.String, metadata: Schema.Record({ key: Schema.String, value: Schema.String }), snapshotId: Schema.optional(Schema.NullOr(Schema.String)) });
const digest = (text: string) => Effect.promise(async () => {
  const bytes = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text)));
  return btoa(String.fromCharCode(...bytes)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/u, "");
});

/** The provider's own customer id rule (freestyle@0.2.21 `Customer.customerId`). */
const CUSTOMER_ID = /^[A-Za-z0-9_.:@-]{1,128}$/u;

/** 4xx answers that prove the provider made nothing; 408 (timeout), 409 (slug may exist), 5xx and transport errors do not. */
/**
 * The provider takes -1 (or no value) as "never pause" on a create but reports such a VM's timeout as null: its Vm
 * schema has a minimum of 0. Comparing the raw values failed every production create with the product default of
 * -1 (2026-11-04: 503 on each create, the VM made upstream and left unrecorded).
 */
const sameIdleTimeout = (reported: number | null | undefined, requested: number) =>
  reported === requested || (requested < 0 && (reported === null || reported === undefined || reported < 0));

/**
 * A staging or dev VM is a test machine: unless its create asked for its own autoDeleteSeconds, Freestyle deletes it
 * once it has gone this long without running (every start resets the clock; a running VM is never deleted for it).
 * 2026-11-27 00:05Z, GET /v5/vms: 1,021 cmux-vm-staging VMs, 908 of them paused or stopped and none deleted, up from 115
 * on 2026-11-21 (docs fleet/vm-population-delete-paths); each paused 5 min after its last use (idleTimeoutSeconds 300)
 * and then kept its disk forever. Production (and local tests) keep exactly what was asked: a user's machine is never
 * timed out here.
 */
/**
 * A disk grow needs a running VM. One asked of a VM the provider still reports "starting" (a Cloud chat grows its disk
 * right after the machine first answers, and a VM recovered by its slug can still be booting, while the provider's state
 * can lag: production 2026-11-26 01:08-01:29Z, 18 such 409s) waits for it, at most this many reads.
 */
export const GROW_START_POLLS = 30;
/** A provider state as a fixed log token: the known ones as they are, anything else `other` (no provider text logged). */
const GROW_STATES: ReadonlySet<string> = new Set(["starting", "running", "pausing", "paused", "stopped"]);
const vmStateToken = (state: string): string => GROW_STATES.has(state) ? state : "other";
export const DEFAULT_START_POLL_MS = 2_000;
export const NON_PRODUCTION_AUTO_DELETE_SECONDS = 24 * 3600;
const AUTO_DELETED_ENVIRONMENTS: ReadonlySet<Environment> = new Set<Environment>(["staging", "preview"]);

export const autoDeleteFor = (environment: Environment, asked: number | undefined): number | undefined =>
  asked ?? (AUTO_DELETED_ENVIRONMENTS.has(environment) ? NON_PRODUCTION_AUTO_DELETE_SECONDS : undefined);

const definitelyRejected = (status: number | null) => status !== null && status >= 400 && status < 500 && status !== 408 && status !== 409;

const field = (value: unknown, key: string): unknown => (typeof value === "object" && value !== null ? Reflect.get(value, key) : undefined);
const IPV4 = /^(25[0-5]|2[0-4][0-9]|1?[0-9]?[0-9])(\.(25[0-5]|2[0-4][0-9]|1?[0-9]?[0-9])){3}$/u;

/**
 * The VM's address on `networkId`, read leniently from a provider VM answer (`vpcs`, or `networks` for old readers):
 * only when the answer lists exactly that one network, under one consistent id, with an IPv4 address. Anything else
 * is null, which claims nothing: a later attach sets the network declaratively.
 */
const joinedOn = (answer: unknown, networkId: string): { readonly ipv4: string } | null => {
  const vpcs = field(answer, "vpcs"), networks = field(answer, "networks");
  // Both names present must say the same thing, as readVmAddress requires (live-mesh.ts): an answer whose two lists
  // disagree is not "on exactly that network".
  if (vpcs != null && networks != null && JSON.stringify(vpcs) !== JSON.stringify(networks)) return null;
  const listed = vpcs ?? networks;
  if (!Array.isArray(listed) || listed.length !== 1) return null;
  const vpc = field(listed[0], "vpc"), vpcId = field(listed[0], "vpcId"), ipv4 = field(listed[0], "ipv4");
  if (vpc !== networkId || (vpcId !== undefined && vpcId !== null && vpcId !== networkId)) return null;
  return typeof ipv4 === "string" && IPV4.test(ipv4) ? { ipv4 } : null;
};

/** The provider's own phase timings on a create answer (`debug.totalMs`, `debug.timingsMs`): numbers only, bounded. */
const providerTimings = (answer: unknown): { readonly providerTotalMs?: number; readonly providerTimingsMs?: Record<string, number> } => {
  const debug = field(answer, "debug"), total = field(debug, "totalMs"), timings = field(debug, "timingsMs");
  const phases = typeof timings !== "object" || timings === null ? [] : Object.entries(timings)
    .filter((entry): entry is [string, number] => /^[A-Za-z0-9_.-]{1,64}$/u.test(entry[0]) && typeof entry[1] === "number" && Number.isFinite(entry[1]))
    .slice(0, 40);
  return {
    ...(typeof total === "number" && Number.isFinite(total) ? { providerTotalMs: total } : {}),
    ...(phases.length === 0 ? {} : { providerTimingsMs: Object.fromEntries(phases) }),
  };
};

/** What a failed send says about the provider's load: refused for load (429, 503, or its capacity answer), no answer at all, or neither. */
export const sendOutcomeOf = (error: { readonly status: number | null; readonly kind?: string }): SendOutcome =>
  error.status === 429 || error.status === 503 || error.kind === "capacity_overloaded" ? "overloaded" : error.status === null ? "timeout" : "failed";

/**
 * Takes a provider create slot for `holder` and answers how to give it back. A refusal (the wait ahead was past the
 * budget, or no slot came within it) fails the create before anything is sent. A queue that cannot be reached does
 * not stop creates: the create is sent as it was before the queue existed, and the line says so.
 *
 * The give-back takes how the send ended (SendOutcome), which the adaptive limit learns from; none for a start.
 */
export const admitSend = (admission: CreateAdmissionClient | undefined, holder: string, phases: TimedPhases | undefined, background: boolean, tenant?: string, deadlineAt?: number, takes?: "create" | "spare" | "start"): Effect.Effect<(outcome?: SendOutcome) => Effect.Effect<void>, UpstreamError> => {
  if (admission === undefined) return Effect.succeed(() => Effect.void);
  if (background && phases !== undefined) phases["admitBackground"] = true;
  return timedPhase(phases, "admitWaitMs", Effect.tryPromise(() => admission.admit(holder, background, tenant, deadlineAt, takes)).pipe(
    // The caller gave up while this create queued: leave the queue (or give back a slot just granted) at once.
    Effect.onInterrupt(() => Effect.tryPromise(() => admission.release(holder)).pipe(Effect.ignore)),
  )).pipe(
    Effect.matchEffect({
      onFailure: () => logTimedEvent("vm_create_admission_unavailable", { vmId: holder }).pipe(Effect.flatMap(() => Effect.fail(new UpstreamError({ operation: CREATE_QUEUE_FULL, status: null })))),
      onSuccess: (outcome) => {
        if (phases !== undefined) {
          phases["admitInFlight"] = outcome.inFlight;
          phases["admitQueued"] = outcome.queued;
          phases["admitQueueMs"] = outcome.waitedMs;
        }
        if (phases !== undefined && outcome.limit !== undefined) phases["admitLimit"] = outcome.limit;
        if (outcome.admitted) {
          if (phases !== undefined && outcome.softMs !== undefined) phases["admitSoftMs"] = outcome.softMs;
          return Effect.succeed((ended?: SendOutcome) => Effect.tryPromise(() => admission.release(holder, ended)).pipe(Effect.ignore));
        }
        if (phases !== undefined) {
          phases["admission"] = outcome.reason;
          phases["admitRetryAfterMs"] = Math.round(outcome.retryAfterMs);
          if (outcome.ahead !== undefined) phases["admitAhead"] = outcome.ahead;
        }
        const queue = { retryAfterMs: Math.max(0, Math.round(outcome.retryAfterMs)), ...(outcome.ahead === undefined ? {} : { ahead: outcome.ahead }) };
        return Effect.fail(new UpstreamError({ operation: outcome.reason === "past_deadline" ? CREATE_PAST_DEADLINE : CREATE_QUEUE_FULL, status: null, ...(outcome.reason === "past_deadline" ? {} : { queue }) }));
      },
    }),
  );
};

/**
 * The operation a create fails with when the VM it took over (found at its exact slug after a cut or failed send, or by
 * a resumed creation's first read) has none of the TLS edge rule its create carried, and was deleted for it.
 *
 * Production 2026-11-29 (vault probe run 46234525670, vm_3a8e1bbc940f51c1fc7c): the machine came up, but
 * coderouter.cmux.internal never resolved in it ("GET /cmux/v1/providers answered 0 (URLError(gaierror))"), so the probe
 * could not arm and was red. That hour's vm_create lines have creates cut at 45 s while the provider still answered
 * 202, then taken over by their slug ("createCut": true, "recovered": true). The rules ride in the create's body
 * (initial-network.ts), and the provider can replace a rule but not add one (cmux-platform CoderouterEdge.ts), so a VM
 * made without its rule never gets it. Kept, it boots a machine whose edge names never resolve (cause A). The rule is
 * read back by the VM and each domain the create sent,
 * and a VM missing any is deleted and the create fails under this name: the platform sends the create once more under a
 * fresh key (vmapi/CloudProvider.ts EDGE_RULE_REMAKE), never under this one, whose VM is gone. A rule that is present
 * leaves the VM as it was, and the platform's edge_dns line then says whether the name resolved (cause B if not).
 * A read the provider did not answer is no answer: the VM is kept and the line says `unknown`.
 * A VM with no rule whose create began under TAKEOVER_SETTLE_MS ago may still be finishing: it is kept, the line says
 * `deferred`, and the create fails CREATE_EDGE_RULE_PENDING for the same key to read it again. Delete and remake is the
 * patch; the cause fix is not cutting an accepted create (createAnswerBy) and adopting only a finished one (this wait).
 * (The operation name, CREATE_EDGE_RULE_MISSING, is in client.ts.)
 */
const RULE_PAGE = 64;
const RULE_MAX = 256;
const RuleList = Schema.Struct({ rules: Schema.Array(Schema.Unknown), totalCount: Schema.NonNegativeInt });
const RuleOf = Schema.Struct({ domain: Schema.String, source: Schema.Struct({ vmId: Schema.String }) });
const decodeRuleOf = Schema.decodeUnknownOption(RuleOf);
/** The TLS rule domains a create body carried (its HTTPS proxies and allowlist names), each once. */
export const sentRuleDomains = (body: unknown): ReadonlyArray<string> => {
  const rules = field(field(body, "tls"), "rules");
  if (!Array.isArray(rules)) return [];
  return [...new Set(rules.map((rule) => field(rule, "domain")).filter((domain): domain is string => typeof domain === "string"))];
};
/** Whether the provider holds a TLS rule for `domain` sourced from VM `vmId` (`GET /v5/tls?vmId=&domain=`, paged). */
const ruleHeld = (http: ReturnType<typeof makeUpstreamHttp>, vmId: string, domain: string) => Effect.gen(function* () {
  const invalid = () => new UpstreamError({ operation: "readTakeoverRule", status: null });
  let offset = 0;
  while (offset < RULE_MAX) {
    const query = new URLSearchParams({ vmId, domain, limit: String(RULE_PAGE), offset: String(offset) });
    const page = yield* http.json("readTakeoverRule", "GET", `/v5/tls?${query}`).pipe(
      Effect.flatMap(Schema.decodeUnknown(RuleList)), Effect.mapError((error) => error instanceof UpstreamError ? error : invalid()),
    );
    for (const value of page.rules) {
      const rule = decodeRuleOf(value);
      if (Option.isSome(rule) && rule.value.domain === domain && rule.value.source.vmId === vmId) return true;
    }
    offset += page.rules.length;
    if (offset >= page.totalCount || page.rules.length === 0) return false;
  }
  return yield* Effect.fail(invalid());
});

/**
 * How long after its send began a taken-over VM with no rule is still treated as a create in progress, and kept: the
 * longest an accepted create is polled for (PROVIDER_CREATE_ANSWER_WAIT_MS, createAnswerBy) and a margin for the
 * provider's own last step. The 45 s cut took over VMs whose create had not finished; deleting those would be a retry,
 * not the fix. Past it the create is over, and a VM still missing its rule never gets it: deleted, CREATE_EDGE_RULE_MISSING.
 */
export const TAKEOVER_SETTLE_MS = PROVIDER_CREATE_ANSWER_WAIT_MS + 30_000;

/**
 * How long a provider create may hold its create slot (limits/create-admission.ts), and how long its POST may go
 * unanswered: past this, a create with no answer at all is given up and its slot goes to the next create. A create the
 * provider accepted (202) keeps being polled past it, up to createAnswerBy, without its slot. PATCH, not a fix at the
 * cause: the cause is the provider holding some creates before it starts them.
 *
 * Staging 2026-11-27 (ask-6b8661d57a), 3 or fewer in flight:
 * - 14:30-14:45Z, before background requests: 72 creates, createMs p50 1.7 s, p90 82 s, 7 at the 120 s timeout, while
 *   the provider's own providerTotalMs was p50 1.3 s, p90 2.5 s, max 38.6 s; each timed-out create's exact-slug read
 *   answered 404. 364 creates in that window were refused 503 queue_full/wait_expired; the platform's went
 *   create_overdue.
 * - 15:52-16:00Z, with background requests (#61044): 6 of 11 creates failed at 129-152 s with no VM, each holding a
 *   slot the whole time; 42 were refused queue_full/wait_expired and POST /v1/vms answered 503 48 times against 5 201s.
 *
 * 45 s (PROVIDER_CREATE_BUDGET_MS, which the slot's lease also derives from) is above the provider's slowest own
 * time seen (38.6 s). A cut create's exact-slug read below, and the same
 * key's retry (whose first step is that read: "recovered"), find its VM if the provider makes it later; one no create
 * records is deleted by the orphan sweep (upstream/orphan-sweep.ts, cmux_vm_orphan_sweep). "createCut" marks a
 * create given up here, so a later "recovered" under the same key counts a held create the provider did make.
 */
export const CREATE_SEND_TIMEOUT_MS = PROVIDER_CREATE_BUDGET_MS;

/**
 * Until when a create the provider accepted (202) is polled for its answer: PROVIDER_CREATE_ANSWER_WAIT_MS after the
 * send, held under the caller's deadline by CREATE_DEADLINE_MARGIN_MS, and never sooner than the slot's 45 s (the cut
 * before this change). Production 2026-11-29 06:25-06:39Z (cmuxterm-hq#40301): 37 of 81 vm_create rows were
 * failedStep createVm with sendStatus 202, lastPollStatus 202, 7-12 polls and createMs 43-45 s: accepted creates still
 * in progress, cut at CREATE_SEND_TIMEOUT_MS and answered 503; 9 ok creates were such VMs found on a retry. Polling
 * them longer sends nothing new: the provider keeps working on an accepted create whether we poll it or not.
 */
export const createAnswerBy = (sentAt: number, deadlineAt: number | undefined): number =>
  Math.max(sentAt + PROVIDER_CREATE_BUDGET_MS, Math.min(sentAt + PROVIDER_CREATE_ANSWER_WAIT_MS, deadlineAt === undefined || !Number.isFinite(deadlineAt) ? Number.POSITIVE_INFINITY : deadlineAt - CREATE_DEADLINE_MARGIN_MS));
/** A create the provider is still working on after this long answers 202 and is polled, within the send timeout. */
export const CREATE_BACKGROUND_AFTER_SECS = 20;

/** CMUX_VM_CUSTOMER_NETWORK: a provider network id; unset, empty or malformed is off. */
export const parseCustomerNetwork = (value: string | undefined): string | null => {
  const id = value?.trim() ?? "";
  return /^[A-Za-z0-9_-]{1,128}$/u.test(id) ? id : null;
};

/** The network a create outside a mesh joins (RFD 0250): the customer network for a customer, none for an internal tenant or with the flag off. */
export const customerNetworkFor = (config: UpstreamConfig, tenantId: string): string | null =>
  config.customerNetwork === undefined || config.customerNetwork.internalTenants.has(tenantId) ? null : config.customerNetwork.id;

export const makeDurableCreate = (config: UpstreamConfig, baseImageFor: (size: SizeRequest | undefined) => string | null): UpstreamClientService["createVm"] => {
  const http = makeUpstreamHttp(config);
  const decode = (body: unknown) => Schema.decodeUnknown(Receipt)(body).pipe(Effect.mapError(() => new UpstreamError({ operation: "createVm", status: null })));
  return (caller, spec, { source, image, network, mesh }) => Effect.gen(function* () {
    const journal = spec.journal;
    if (!journal) return yield* Effect.fail(new UpstreamError({ operation: "createVm", status: null }));
    const phases = spec.phases;
    const networkId = mesh !== undefined ? upstreamIdOf(mesh.owns) : customerNetworkFor(config, caller.value.tenantId);
    /** The provider's latest answer describing this creation's VM: the create's own, or an exact-slug read's. */
    let answer: unknown = null;
    const keep = (body: unknown) => Effect.sync(() => { answer = body; });
    const sourceId = source === undefined ? null : upstreamIdOf(source.owns);
    const sourceDigest = (id: string) => digest(JSON.stringify(["source", id]));
    // An approved image revision may have two snapshots of one bake (its own and a large one, proofs/vm-image.ts).
    // A first attempt boots the one the proof chose. A resumed creation keeps the one it was journaled from, named
    // by its retained source digest: the switch may have changed or the entry gained a large snapshot since, and the
    // VM that attempt may have made is found and checked as what it is, never created a second time from the other.
    const approved = image === undefined ? null : vmImageEvidenceOf(image);
    const booted = approved?.other !== undefined && journal.source !== null && (yield* sourceDigest(approved.other.snapshotId)) === journal.source ? approved.other : approved;
    const imageId = booted?.snapshotId ?? null;
    if (phases !== undefined && booted !== null) phases["imageVariant"] = booted.variant;
    if (sourceId !== null && imageId !== null) return yield* Effect.fail(new UpstreamError({ operation: "createVm", status: 400 }));
    const slug = `cmux-vm-${config.environment}-${spec.cmuxId.replace("_", "-")}`;
    const metadata: Record<string, string> = { cmux_id: spec.cmuxId, cmux_env: spec.environment };
    if (spec.createdBy !== undefined && spec.createdBy.length <= 63) metadata["cmux_actor"] = spec.createdBy;
    if (caller.value.tenantId.length <= 63) metadata["cmux_tenant"] = caller.value.tenantId;
    const autoDeleteSeconds = autoDeleteFor(config.environment, spec.autoDeleteSeconds);
    const body = {
      slug, displayName: upstreamName(config.environment, caller.value.tenantId, spec.cmuxId), metadata,
      idleTimeoutSeconds: spec.idleTimeoutSeconds,
      ...(spec.maxRunSeconds === undefined ? {} : { maxRunSeconds: spec.maxRunSeconds }),
      ...(autoDeleteSeconds === undefined ? {} : { autoDeleteSeconds }),
      ...(spec.ttlSeconds === undefined ? {} : { ttlSeconds: spec.ttlSeconds }),
      ...initialNetworkBody(network),
      ...((sourceId ?? imageId ?? baseImageFor(spec.size)) === null ? {} : { snapshotId: sourceId ?? imageId ?? baseImageFor(spec.size) }),
    };
    const request = yield* digest(JSON.stringify(body));
    metadata["cmux_create"] = request;
    const context = yield* digest(JSON.stringify([config.baseUrl, Redacted.value(config.apiKey), body]));
    // The tenant is the provider's customer (abuse protection tells tenants apart by it). It is sent outside the
    // digests above: it follows from the tenant id the name and metadata already carry, and a create journaled
    // before this field existed must still match its retained request and context.
    const customer = CUSTOMER_ID.test(caller.value.tenantId) ? { ...body, customer: { customerId: caller.value.tenantId } } : body;
    // The vault's VM tenant key (vault-tenant.ts) is outside the digests and the receipt check for the same reason: a
    // create journaled before it existed still matches, and a recovered VM without it is still this creation's.
    const vault = vaultTenantMetadata(spec.environment, caller.value);
    const tagged = vault === null ? customer : { ...customer, metadata: { ...metadata, [vault[0]]: vault[1] } };
    // The network to join at create (a mesh's, or the customer network, RFD 0250) is outside the digests and the receipt check too: a create journaled before
    // the field existed still matches, and a recovered VM is this creation's whatever network it is on. The handler's
    // idempotency fingerprint carries the mesh (a key cannot be replayed with another), and whether the VM is on the
    // network is read from the provider's answer (`joined` below), never assumed from what was sent.
    // A VM with an idle timeout is made with no automatic restart: one paused or stopped stays so until someone starts it.
    // Outside the digests and the receipt check too, so a create journaled before it still matches.
    const restart = spec.idleTimeoutSeconds > 0 ? { ...tagged, automaticRestart: false } : tagged;
    const sent = networkId === null ? restart : { ...restart, networks: [{ vpc: networkId }] };
    // A resumed image creation whose journaled source is neither snapshot the entry lists now: the entry lost or
    // replaced its large snapshot after the first attempt booted it (an operator must not, README; this is the net
    // under that rule). The journal holds only that snapshot's digest, so what is sent today can never match the
    // retained context. The VM the first attempt may have made is still this creation's, so the exact slug is read
    // before anything fails, and a VM found there is held to the journal (its request digest and its source digest)
    // instead of to today's entry: same image id and revision, the snapshot that revision had when it booted.
    // Nothing found fails as it did before (createVmContext), and nothing is sent: the retained intent binds this key's
    // VM id to the journaled request, so a create from today's entry would carry another request digest under the
    // same slug, which neither this path nor creation recovery (inspectCreation) would ever accept as this creation's.
    // A new Idempotency-Key creates from the entry as it is now.
    const unlisted = approved !== null && imageId !== null && journal.source !== null && journal.request !== null
      && journal.context !== null && journal.context !== context && (yield* sourceDigest(imageId)) !== journal.source;
    if (unlisted && phases !== undefined) phases["imageVariant"] = "unlisted";
    if (!unlisted) {
      if (journal.context !== null && journal.context !== context) return yield* Effect.fail(new UpstreamError({ operation: "createVmContext", status: null }));
      yield* journal.beforeSend(context, {
        provider: yield* providerContext(config),
        environment: config.environment,
        request,
        ...((sourceId ?? imageId) === null ? {} : { source: yield* sourceDigest(String(sourceId ?? imageId)) }),
      });
    }
    // A receipt that differs from the request can never be committed: recovery checks the same fields. When the answer
    // to this request's own POST describes a VM that is provably this creation's (exact slug and every metadata value
    // this request sent, so only its source image or idle timeout differs), the VM is deleted before the create fails:
    // a failed create never leaves a VM running with no ownership row (cmux#35013). Only the POST's answer does this,
    // never an exact-slug lookup, which may find a VM an earlier attempt already recorded (an uncommitted row whose
    // owner can see it); a VM at the slug with anyone else's metadata is never touched. A failed delete, and a VM an
    // earlier attempt left unrecorded, is left to the Worker's orphan sweep (src/upstream/orphan-sweep.ts).
    //
    // A VM booted from an image's large snapshot is also held to the size asked: the pick trusted the size the entry
    // declares, sizes only grow, and people are billed by size. One that answers larger than asked on any axis (a wrong
    // entry, a provider that rounds up) is a mismatch like another snapshot: the POST's answer is deleted and the create
    // fails, and a later exact-slug read never adopts it. The line says `oversized`. A failed delete is logged
    // (vm_create_discard_failed, the public VM id only), since the VM then runs unrecorded until the orphan sweep.
    const asked = spec.size;
    const oversized = (vm: typeof Receipt.Type) => booted?.variant === "large" && asked !== undefined && (
      (asked.vcpus !== undefined && vm.resources.cpu > asked.vcpus) || (asked.memoryMib !== undefined && vm.resources.memory > asked.memoryMib)
      || (asked.diskMib !== undefined && vm.resources.storage > asked.diskMib));
    const discardMismatched = (vm: typeof Receipt.Type) => vm.id && vm.slug === slug && Object.entries(metadata).every(([k, v]) => vm.metadata[k] === v)
      ? http.json("discardMismatchedVm", "DELETE", `/v5/vms/${encodeURIComponent(vm.id)}`).pipe(
          Effect.asVoid,
          Effect.catchAll((error) => logTimedEvent("vm_create_discard_failed", { vmId: spec.cmuxId, reason: oversized(vm) ? "oversized" : "receipt", status: error.status })),
        )
      : Effect.void;
    const matches = (vm: typeof Receipt.Type) => !(!vm.id || vm.slug !== slug || !Object.entries(metadata).every(([k, v]) => vm.metadata[k] === v) ||
      ((sourceId ?? imageId) !== null && vm.snapshotId !== (sourceId ?? imageId)) || !sameIdleTimeout(vm.idleTimeoutSeconds, spec.idleTimeoutSeconds));
    const receiptError = () => new UpstreamError({ operation: "createVmReceipt", status: null });
    /** The VM is this creation's and no larger than asked; otherwise why not, noted on the line. */
    const accepted = (vm: typeof Receipt.Type) => {
      if (!matches(vm)) return false;
      if (!oversized(vm)) return true;
      if (phases !== undefined) phases["oversized"] = true;
      return false;
    };
    const checked = (vm: typeof Receipt.Type) => accepted(vm) ? Effect.succeed(vm) : Effect.fail(receiptError());
    const checkedSent = (vm: typeof Receipt.Type) => accepted(vm) ? Effect.succeed(vm) : discardMismatched(vm).pipe(Effect.zipRight(Effect.fail(receiptError())));
    const journaled = http.json("recoverCreateVm", "GET", `/v5/vms/${encodeURIComponent(slug)}`).pipe(
      Effect.tap(keep), Effect.flatMap(decode),
      Effect.catchAll((error) => Effect.fail(error.status === 404 ? new UpstreamError({ operation: "createVmContext", status: null }) : error)),
      Effect.flatMap((vm) => sourceDigest(vm.snapshotId ?? "").pipe(Effect.flatMap((from) =>
        vm.id && vm.slug === slug && Object.entries({ ...metadata, cmux_create: journal.request }).every(([k, v]) => vm.metadata[k] === v)
          && typeof vm.snapshotId === "string" && from === journal.source && sameIdleTimeout(vm.idleTimeoutSeconds, spec.idleTimeoutSeconds)
          ? Effect.succeed(vm) : Effect.fail(receiptError())))),
    );
    const recover = http.json("recoverCreateVm", "GET", `/v5/vms/${encodeURIComponent(slug)}`).pipe(
      Effect.tap(keep), Effect.flatMap(decode), Effect.flatMap(checked), Effect.map(Option.some),
      Effect.catchAll((error) => error.status === 404 ? Effect.succeed(Option.none<typeof Receipt.Type>()) : Effect.fail(error)),
    );
    const verifyImage = (id: string) => http.json("verifyBootImage", "GET", `/v5/snapshots/${encodeURIComponent(id)}`).pipe(
      Effect.flatMap(Schema.decodeUnknown(Schema.Struct({ id: UpstreamId }))),
      Effect.mapError(() => new UpstreamError({ operation: "verifyBootImage", status: null })),
      Effect.flatMap((snapshot) => snapshot.id === id ? Effect.void : Effect.fail(new UpstreamError({ operation: "verifyBootImage", status: null }))),
    );
    // The exact-slug recovery read and the boot image read do not depend on each other, so they are in flight together
    // (each is a provider round trip of 0.45 to 1.9 s). The outcome is the one the serial order gave: a failed recovery
    // read fails the create with its own error, a recovered VM is the answer whatever the image read said, and only
    // when nothing was recovered does a failed image read fail the create, before anything is sent. The image read's
    // verdict is held as a value so that it cannot fail the pair.
    //
    // With `withoutReads` (the caller's switch) neither read is made on a first attempt:
    // - The exact-slug read finds a VM an earlier attempt under this key made and lost the answer of. The slug carries
    //   the VM id, and an id minted in this request has been sent to the provider by no one, so there is nothing to
    //   find. A resumed creation (journal.minted false) reads first as before, and the read after a failed create
    //   below is kept for every attempt.
    // - The boot image read finds a listed snapshot the provider no longer has before anything is sent. The create's
    //   answer is already held to the approved snapshot (`matches`: any other snapshot id deletes the VM and fails the
    //   create, cmux#35013), which is what covered a snapshot deleted between the read and the create. So without the
    //   read a missing snapshot is the provider's refusal of the create (marked rejected once the exact slug answers
    //   404), or a VM booted from anything else, deleted: nothing is recorded either way, and the caller sees the
    //   same 503.
    const readFirst = spec.withoutReads !== true;
    const [existing, imageVerdict] = unlisted ? [Option.some(yield* timedPhase(phases, "recoverMs", journaled)), Either.void] as const : yield* Effect.all([
      readFirst || !journal.minted ? timedPhase(phases, "recoverMs", recover) : Effect.succeed(Option.none<typeof Receipt.Type>()),
      imageId === null || !readFirst ? Effect.succeed(Either.void) : timedPhase(phases, "verifyImageMs", Effect.either(verifyImage(imageId))),
    ], { concurrency: "unbounded" });
    if (phases !== undefined) phases["recovered"] = Option.isSome(existing);
    let tookOverAfterSend = false;
    let sendBeganAt: number | null = null;
    const created = Option.isSome(existing) ? existing.value : yield* Effect.gen(function* () {
      if (Either.isLeft(imageVerdict)) return yield* Effect.fail(imageVerdict.left);
      // Every check that can refuse this send runs before the provider create slot (limits/create-admission.ts) is
      // taken: a retry the send fence would refuse never holds a slot a person's create is waiting for. PATCH, not
      // the root fix: the slots fill because the provider holds creates to the 45 s cut (CREATE_SEND_TIMEOUT_MS).
      yield* journal.checkSend();
      // The slot is taken before the send begins, so a refusal sent nothing and the same key's retry starts clean,
      // like a failed image read above. beginSend still decides in the ledger's transaction (a race since checkSend).
      // The slot wait is named on the answer too (`server-timing: admit`), as a start's is: cmux-platform's start trace
      // puts it on the create's provider_create span, so a slow create says whether this queue or the provider held it
      // (cmuxterm-hq goals/rfd0135-first-reply-30s.md: provider_create 46755 ms in stub run 46316599007, unsplit).
      const admit = admitSend(config.createAdmission, spec.cmuxId, phases, spec.background === true || caller.value.agent !== undefined || caller.value.maxRunSeconds !== undefined, caller.value.tenantId, spec.deadlineAt, spec.background === true ? "spare" : "create");
      const release = yield* (config.createAdmission === undefined ? admit : timedStep("admit", admit));
      const token = yield* journal.beginSend().pipe(Effect.onError(() => release()));
      // Staging, 2026-11-27 05:51-06:01Z: in a burst of creates the provider held POST /v5/vms past the 120 s cut, 13
      // creates failed at createMs 120000 with no VM yet under the slug to recover, and the caller's retries ran a
      // journey's create past its 300 s bound. As a background request it answers 202 after 60 s and the stored
      // answer (the VM) is polled, so a slow create is still one create with its answer. A create with no answer at all
      // in CREATE_SEND_TIMEOUT_MS gives its slot back (see that constant). One the provider accepted (202) gives its
      // slot back at the same 45 s but is polled on until createAnswerBy: a slow create answers once, not 503.
      // What the provider answered, on the vm_create line however the create ends (CallTrail: statuses and ms only).
      const trail: CallTrail = {};
      const keepTrail = Effect.sync(() => { if (phases !== undefined) phases["send"] = { ...trail }; });
      // The slot goes back at PROVIDER_CREATE_BUDGET_MS even while an accepted create is still polled, or when the call
      // ends, whichever is first: once, and a release begun by the timer is not cut by the call's own end. The send
      // runs uninterruptible and a fork inherits that, so the sleep is made interruptible or every create waits 45 s.
      // With the adaptive limit (the queue has `park`) the timer does not free the slot: the create moved to the slow
      // lane at its soft deadline, stays counted there while it is polled, and is released once, at its real end, with
      // how it ended. A send cut by its caller says "failed", which teaches the limit nothing.
      let given = false;
      let ended: SendOutcome = "failed";
      const giveBack = Effect.suspend(() => { if (given) return Effect.void; given = true; return release(ended); });
      const park = config.createAdmission?.park;
      const atBudget = park === undefined ? giveBack : Effect.tryPromise(() => park(spec.cmuxId)).pipe(Effect.ignore);
      const slotTimer = yield* Effect.fork(Effect.interruptible(Effect.sleep(PROVIDER_CREATE_BUDGET_MS)).pipe(Effect.zipRight(Effect.uninterruptible(atBudget))));
      const sentAt = Date.now();
      sendBeganAt = sentAt;
      return yield* timedPhase(phases, "createMs", http.json("createVm", "POST", "/v5/vms", sent, { timeoutMs: CREATE_SEND_TIMEOUT_MS, backgroundUntil: createAnswerBy(sentAt, spec.deadlineAt), backgroundAfterSecs: CREATE_BACKGROUND_AFTER_SECS, trail }).pipe(
        Effect.ensuring(keepTrail),
        Effect.tap(keep),
        Effect.tap((body) => Effect.sync(() => { if (phases !== undefined) Object.assign(phases, providerTimings(body)); })),
        Effect.flatMap(decode), Effect.flatMap(checkedSent),
        Effect.tap(() => Effect.sync(() => { ended = "answered"; })),
        Effect.tapError((error) => Effect.sync(() => { ended = sendOutcomeOf(error); })),
      )).pipe(
        Effect.ensuring(Fiber.interrupt(slotTimer).pipe(Effect.zipRight(giveBack))),
        // A rejection counts only once the exact slug also answers 404: a 409 may mean the slug already exists.
        Effect.tapError((error) => Effect.sync(() => {
          if (phases === undefined) return;
          if (error.status === null) phases["createCut"] = true;
          phases["failStatus"] = error.status ?? "none";
          if (error.kind !== undefined) phases["failKind"] = error.kind;
        })),
        Effect.catchAll((error) => timedPhase(phases, "recoverAfterMs", recover).pipe(Effect.flatMap((found) => Option.isSome(found)
          ? Effect.sync(() => { tookOverAfterSend = true; if (phases !== undefined) phases["recovered"] = true; return found.value; })
          : definitelyRejected(error.status) ? journal.rejected(token).pipe(Effect.zipRight(Effect.fail(error))) : Effect.fail(error)))),
      );
    });
    // A VM this create did not see made, found at its slug instead (a first read of a resumed creation, or the read
    // after a cut or failed send), is held to the TLS rules the create carried (CREATE_EDGE_RULE_MISSING). One
    // vm_create_takeover line per such VM says which way it went: rulePresent true/false/"unknown" and the action.
    const domains = tookOverAfterSend || Option.isSome(existing) ? sentRuleDomains(sent) : [];
    if (domains.length > 0) {
      const via = Option.isSome(existing) ? "first_read" : "after_send";
      const held = yield* timedPhase(phases, "takeoverRuleMs", Effect.forEach(domains, (domain) => ruleHeld(http, created.id, domain), { concurrency: 4 }).pipe(Effect.either));
      const missing = Either.isRight(held) ? held.right.filter((present) => !present).length : null;
      const rulePresent = missing === null ? "unknown" : missing === 0;
      // Adopt only a finished create: a VM with no rule whose create (this attempt's send, or an earlier attempt's under
      // this key) may still be in progress is left alone, and the key's retry reads it again (TAKEOVER_SETTLE_MS).
      const begunAt = sendBeganAt ?? journal.sentAt ?? null;
      const settling = rulePresent === false && begunAt !== null && Date.now() - begunAt < TAKEOVER_SETTLE_MS;
      const discarded = settling ? "deferred" as const : rulePresent === false
        ? yield* http.json("discardRulelessVm", "DELETE", `/v5/vms/${encodeURIComponent(created.id)}`).pipe(
            Effect.as("discarded" as const),
            Effect.catchAll((error) => Effect.succeed(error.status === 404 ? "discarded" as const : "discard_failed" as const)),
          )
        : "kept" as const;
      const takeover = { via, rulePresent, rules: domains.length, ...(missing === null ? {} : { missing }), action: discarded,
        ...(begunAt === null ? {} : { sendAgeMs: Math.max(0, Date.now() - begunAt) }),
        ...(Either.isLeft(held) ? { readStatus: held.left.status ?? "none" } : {}) };
      if (phases !== undefined) phases["takeover"] = takeover;
      yield* logTimedEvent("vm_create_takeover", { vmId: spec.cmuxId, ...takeover });
      if (settling) return yield* Effect.fail(new UpstreamError({ operation: CREATE_EDGE_RULE_PENDING, status: null }));
      if (rulePresent === false) return yield* Effect.fail(new UpstreamError({ operation: CREATE_EDGE_RULE_MISSING, status: null }));
    }
    const joined = networkId === null ? null : joinedOn(answer, networkId);
    const path = `/v5/vms/${encodeURIComponent(created.id)}`;
    const discard = http.json("discardVm", "DELETE", path).pipe(Effect.ignore);
    // A resize keeps the provider's status (failedStatus on the vm_create line); only an unreadable answer has none.
    const asResizeError = (error: unknown) => error instanceof UpstreamError ? new UpstreamError({ operation: "resizeVm", status: error.status }) : new UpstreamError({ operation: "resizeVm", status: null });
    const readVm = http.json("resizeVm", "GET", path).pipe(Effect.flatMap(Schema.decodeUnknown(UpstreamVm)), Effect.mapError(asResizeError));
    const startVm = http.json("resizeVm", "POST", `${path}/start`, undefined, { timeoutMs: 120_000 }).pipe(Effect.flatMap(Schema.decodeUnknown(UpstreamVm)), Effect.mapError(asResizeError));
    const grow = (size: SizeRequest) => journal.active.pipe(Effect.zipRight(Effect.gen(function* () {
      // A VM found at its slug (a same-key retry's first read, or the read after a cut create) can still be "starting":
      // its create is in flight at the provider, and a disk grow needs a running VM, so the grow was refused and the
      // create answered 503 (staging 2026-11-29 09:16-09:22Z, after the deploy of 3d251b07: every recovered create that
      // failed, failed at vm-provider.resizeVm). The grow waits for it, as the resize endpoint does (live.ts resizeVm),
      // and sizes itself from the read that found it running. A VM the create answered with is grown at once, as before.
      let current: UpstreamVm = created;
      const growsDisk = () => size.diskMib !== undefined && size.diskMib > current.resources.storage;
      const foundAtSlug = Option.isSome(existing) || tookOverAfterSend;
      // One found paused or stopped is started first, then waited for the same way: staging 2026-11-29 20:56-20:59Z
      // (bench run 46309074645), creates cut at 114-149 s under a deep create queue recovered their VM at its slug in
      // neither "starting" nor "running", no read was waited, and each resize answered 409. `growFoundState` names the
      // state the grow found when it was not running (a fixed token, GROW_STATES), `growStarted` that it sent a start.
      let reads = 0;
      let started = false;
      if (phases !== undefined && foundAtSlug && growsDisk() && current.state !== "running") phases["growFoundState"] = vmStateToken(current.state);
      for (; foundAtSlug && growsDisk() && current.state !== "running" && reads < GROW_START_POLLS; reads += 1) {
        if (!started && (current.state === "paused" || current.state === "stopped")) {
          started = true;
          if (phases !== undefined) phases["growStarted"] = true;
          current = yield* startVm;
          continue;
        }
        yield* Effect.sleep(config.startPollMs ?? DEFAULT_START_POLL_MS);
        current = yield* readVm;
      }
      if (phases !== undefined && reads > 0) phases["growStartReads"] = reads;
      const growth: Record<string, number> = {};
      if (size.vcpus !== undefined && size.vcpus > current.resources.cpu) growth["cpu"] = size.vcpus;
      if (size.memoryMib !== undefined && size.memoryMib > current.resources.memory) growth["memory"] = size.memoryMib;
      if (size.diskMib !== undefined && size.diskMib > current.resources.storage) growth["storage"] = size.diskMib;
      if (Object.keys(growth).length === 0) return current;
      return yield* timedPhase(phases, "resizeMs", http.json("resizeVm", "POST", `${path}/resize`, growth, { timeoutMs: 120_000 }).pipe(
        Effect.flatMap(Schema.decodeUnknown(UpstreamVm)), Effect.mapError(asResizeError),
        Effect.flatMap((vm) => resourceFloorsReached(vm, size) ? Effect.succeed(vm) : Effect.fail(new UpstreamError({ operation: "resizeVm", status: null }))),
        Effect.catchAll((error) => readVm.pipe(
          Effect.mapError(() => error),
          Effect.flatMap((vm) => resourceFloorsReached(vm, size) ? Effect.succeed(vm) : Effect.fail(error)),
        )),
      ));
    })));
    return { upstreamId: created.id, vm: created, discard, grow, joined };
  });
};

const providerContext = (config: UpstreamConfig) => digest(JSON.stringify(["provider", config.baseUrl, Redacted.value(config.apiKey), config.environment]));
const checkProvider = (config: UpstreamConfig, retained: VmCreationEvidence) => providerContext(config).pipe(Effect.flatMap((current) =>
  retained.intent.probe.provider === current && retained.intent.probe.environment === config.environment ? Effect.void : Effect.fail(new UpstreamError({ operation: "recoverCreateContext", status: null }))));

/** Shared exact-slug inspection. Cancellation may delete partial resources; recovery must meet all floors. */
const inspectCreation = (config: UpstreamConfig, tenantId: string, vmId: string, retained: VmCreationEvidence, ready: boolean) => Effect.gen(function* () {
  yield* checkProvider(config, retained);
  const { probe, receipt, floors } = retained.intent;
  const slug = `cmux-vm-${config.environment}-${vmId.replace("_", "-")}`;
  const found = yield* makeUpstreamHttp(config).json("recoverCreateVm", "GET", `/v5/vms/${encodeURIComponent(slug)}`).pipe(
    Effect.flatMap(Schema.decodeUnknown(Receipt)), Effect.map(Option.some),
    Effect.catchAll((error) => error instanceof UpstreamError && error.status === 404 ? Effect.succeed(Option.none<typeof Receipt.Type>()) : Effect.fail(new UpstreamError({ operation: "recoverCreateVm", status: null }))),
  );
  if (Option.isNone(found)) return null;
  const machine = found.value;
  if (machine.slug !== slug || machine.metadata["cmux_id"] !== vmId || machine.metadata["cmux_env"] !== probe.environment
    || (tenantId.length <= 63 && machine.metadata["cmux_tenant"] !== tenantId)
    || (retained.createdBy.length <= 63 && machine.metadata["cmux_actor"] !== retained.createdBy)
    || machine.metadata["cmux_create"] !== probe.request
    || (ready && !sameIdleTimeout(machine.idleTimeoutSeconds, receipt.idleTimeoutSeconds))
    || (probe.source !== undefined && (machine.snapshotId === undefined || machine.snapshotId === null || (yield* digest(JSON.stringify(["source", machine.snapshotId]))) !== probe.source))) {
    return yield* Effect.fail(new UpstreamError({ operation: "recoverCreateReceipt", status: null }));
  }
  return !ready || resourceFloorsReached(machine, floors) ? { upstreamId: machine.id } : null;
});
export const makeRecoverCreation = (config: UpstreamConfig): UpstreamClientService["recoverCreation"] =>
  (caller, vm, { pending }) => inspectCreation(config, caller.value.tenantId, vm.value, pendingVmCreationEvidenceOf(pending), true);
export const makeCreationAbsent = (config: UpstreamConfig): UpstreamClientService["creationAbsent"] =>
  (caller, vm, { pending }) => Effect.gen(function* () {
    // Refuses a changed provider key or address first (checkProvider): another account knows none of our VMs.
    if ((yield* inspectCreation(config, caller.value.tenantId, vm.value, pendingVmCreationEvidenceOf(pending), false)) !== null) return false;
    // A 404 alone does not say what is missing: the account and the route answer it too. The account's own list with
    // this exact slug does: it answers 200 only when the account is there, and is empty only without the VM.
    const query = new URLSearchParams({ slug: `cmux-vm-${config.environment}-${vm.value.replace("_", "-")}`, limit: "1" });
    const listed = yield* makeUpstreamHttp(config).json("confirmCreateAbsent", "GET", `/v5/vms?${query.toString()}`).pipe(
      Effect.flatMap(Schema.decodeUnknown(Schema.Struct({ vms: Schema.Array(Schema.Unknown) }))),
      Effect.mapError((error) => error instanceof UpstreamError ? error : new UpstreamError({ operation: "confirmCreateAbsent", status: null })),
    );
    return listed.vms.length === 0;
  });
export const makeInspectCancellation = (config: UpstreamConfig): UpstreamClientService["inspectCancellingCreation"] =>
  (caller, vm, { cancelling }) => inspectCreation(config, caller.value.tenantId, vm.value, cancellingVmCreationEvidenceOf(cancelling), false);
export const makeDeleteCancellation = (config: UpstreamConfig): UpstreamClientService["deleteCancellingCreation"] =>
  (_caller, _vm, { cancelling, owns }) => checkProvider(config, cancellingVmCreationEvidenceOf(cancelling)).pipe(Effect.zipRight(
    makeUpstreamHttp(config).json("cancelCreateVm", "DELETE", `/v5/vms/${encodeURIComponent(upstreamIdOf(owns))}`).pipe(
      Effect.asVoid, Effect.catchAll((error) => error.status === 404 ? Effect.void : Effect.fail(error)),
    ),
  ));
