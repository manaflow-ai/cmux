/**
 * Public errors. Every message is written for API clients: no provider names,
 * upstream ids, SQL or stack traces. A resource the caller cannot see is always
 * `NotFound`, whether it does not exist or belongs to another tenant.
 */
import { HttpApiSchema } from "@effect/platform";
import { Schema } from "effect";
import { ReportedScope, type Scope } from "./domain/scopes.ts";
import { SnapshotId, VmCreationKey } from "./lib/ids.ts";

const CreationRecovery = { creationKey: Schema.optional(VmCreationKey), pendingSnapshotId: Schema.optional(SnapshotId) };

export class Unauthorized extends Schema.TaggedError<Unauthorized>()(
  "Unauthorized",
  { message: Schema.String },
  HttpApiSchema.annotations({ status: 401 }),
) {}

export class Forbidden extends Schema.TaggedError<Forbidden>()(
  "Forbidden",
  { message: Schema.String, missingScope: Schema.optional(ReportedScope) },
  HttpApiSchema.annotations({ status: 403 }),
) {}

/** Machine-readable reasons a 404 can carry; most carry none. */
export const NotFoundCode = Schema.Literal("import.upstream_vm_not_found").annotations({
  description: "import.upstream_vm_not_found: the provider account this service uses has no such VM (a classic VM in a different provider account shows up this way).",
});

export class NotFound extends Schema.TaggedError<NotFound>()(
  "NotFound",
  { message: Schema.String, code: Schema.optional(NotFoundCode), ...CreationRecovery },
  HttpApiSchema.annotations({ status: 404 }),
) {}

export class ServiceUnavailable extends Schema.TaggedError<ServiceUnavailable>()(
  "ServiceUnavailable",
  {
    message: Schema.String,
    ...CreationRecovery,
    retryAfterMs: Schema.optional(Schema.NonNegativeInt).annotations({ description: "Only when a create waited for the service's provider create queue and got no slot: the estimated wait for one, in ms. The same Idempotency-Key may be retried." }),
    queueAhead: Schema.optional(Schema.NonNegativeInt).annotations({ description: "With retryAfterMs: how many creates are ahead of this one in that queue." }),
  },
  HttpApiSchema.annotations({ status: 503 }),
) {}

export const vmNotFound = () => new NotFound({ message: "VM not found" });
export const missingScope = (scope: Scope) =>
  new Forbidden({ message: `This credential lacks the ${scope} scope`, missingScope: scope });
/**
 * Names the dependency behind a 503, so a client's error says what failed without a log tail
 * (2026-11-04: every production create answered a bare 503 and only the Worker's logs knew why).
 * Only code-defined names: a store or provider operation, a limits or entitlements failure, an
 * identity reason, or the error's tag. Never ids, SQL, causes or provider names.
 */
const field = (value: object, key: string): unknown => (key in value ? Reflect.get(value, key) : undefined);

export const dependencyOf = (cause: unknown): string | undefined => {
  if (typeof cause === "string") return cause.length > 0 ? cause : undefined;
  if (typeof cause !== "object" || cause === null) return undefined;
  const tag = field(cause, "_tag");
  if (typeof tag !== "string") return undefined;
  const rawOperation = field(cause, "operation");
  const operation = typeof rawOperation === "string" ? rawOperation : undefined;
  switch (tag) {
    case "StoreError":
      return operation === undefined ? "database" : `database.${operation}`;
    case "UpstreamError": {
      const status = field(cause, "status");
      return `${operation === undefined ? "vm-provider" : `vm-provider.${operation}`}${typeof status === "number" ? ` (HTTP ${status})` : " (no response)"}`;
    }
    case "LimitsUnavailable":
      return "tenant-limits";
    case "EntitlementUnavailable":
      return "entitlements";
    case "IdentityUnavailable": {
      const reason = field(cause, "reason");
      return typeof reason === "string" ? `identity.${reason}` : "identity";
    }
    default:
      return tag;
  }
};

const UNAVAILABLE = "The cmux VM service is temporarily unavailable";

/**
 * 503 for a failed dependency. Pass the failed dependency's error (or its name) so the message names it:
 * "The cmux VM service is temporarily unavailable (database.countLive)". A ServiceUnavailable passes through.
 */
export const unavailable = (cause?: unknown): ServiceUnavailable => {
  if (cause instanceof ServiceUnavailable) return cause;
  const dependency = dependencyOf(cause);
  return new ServiceUnavailable({ message: dependency === undefined ? UNAVAILABLE : `${UNAVAILABLE} (${dependency})` });
};

/** The request conflicts with the resource's current state (for example, starting a VM that is being deleted). */
/** Machine-readable reasons a 409 can carry; most conflicts carry none. */
export const ConflictCode = Schema.Literal("mesh.device.intent_revoked", "creation.intent_refused").annotations({
  description:
    "mesh.device.intent_revoked: the enroll's intentId was revoked (or its device deleted); this intent never makes a device again. " +
    "creation.intent_refused: this Idempotency-Key's recorded create refuses this attempt (its intent changed, it was cancelled or completed, or its reservation expired); retrying the same key never creates it.",
});

export class Conflict extends Schema.TaggedError<Conflict>()(
  "Conflict",
  { message: Schema.String, code: Schema.optional(ConflictCode), ...CreationRecovery },
  HttpApiSchema.annotations({ status: 409 }),
) {}

/** The tenant's plan does not include this resource. */
export class PaymentRequired extends Schema.TaggedError<PaymentRequired>()(
  "PaymentRequired",
  { message: Schema.String },
  HttpApiSchema.annotations({ status: 402 }),
) {}

/** Which limit a 429 hit. The set grows (RFD 0016 added team caps): clients keep unfamiliar names. */
const QUOTA_BUDGETS = [
  "snapshots",
  "vms",
  "rate",
  "capacity",
  // Mesh experiment (cx-0op, DESIGN.md 7.1).
  "mesh.perTenant",
  "device.perMesh",
  "firewallRule.perMesh",
  "firewallRule.perResource",
  "firewallRule.account",
  "aclApply.perMeshPerMinute",
  "enrollmentCode.perMeshPerHour",
  "address.perDevice",
  // An agent key's own budget: its live VMs, and their estimated USD per hour.
  "agent_vms",
  "agent_usd_per_hour",
  // A team key's optional caps (RFD 0016): VMs running at once, and estimated spend this UTC day and month.
  "agent_running_vms",
  "agent_usd_per_day",
  "agent_usd_per_month",
] as const;

const QuotaBudget = Schema.Literal(...QUOTA_BUDGETS).annotations({
  description: "Which limit was reached. Clients must preserve unfamiliar names: new limits are added over time.",
  jsonSchema: { type: "string", "x-extensible-enum": QUOTA_BUDGETS },
});

/** A tenant quota or rate limit was reached. */
export class QuotaExceeded extends Schema.TaggedError<QuotaExceeded>()(
  "QuotaExceeded",
  {
    message: Schema.String,
    ...CreationRecovery,
    retryAfterSeconds: Schema.optional(Schema.Int),
    /**
     * Which budget ran out: the team's live snapshots or live VMs, its
     * per-minute request rate, or the platform's VM capacity (not the team's);
     * for the mesh experiment, which mesh budget (meshes per team, devices per
     * mesh, firewall rules per mesh or per named resource, ACL applies per
     * mesh per minute, address changes per device) or the platform account's firewall rule limit.
     */
    budget: Schema.optional(QuotaBudget),
  },
  HttpApiSchema.annotations({ status: 429 }),
) {}

/** The endpoint is part of the published contract but not served yet. */
export class NotImplemented extends Schema.TaggedError<NotImplemented>()(
  "NotImplemented",
  { message: Schema.String },
  HttpApiSchema.annotations({ status: 501 }),
) {}

export const notImplemented = (operation: string) =>
  new NotImplemented({ message: `${operation} is not available yet` });

/** The request is well formed but not allowed as asked (for example, a dev/test idle timeout over 300 seconds). */
export class BadRequest extends Schema.TaggedError<BadRequest>()(
  "BadRequest",
  { message: Schema.String, ...CreationRecovery },
  HttpApiSchema.annotations({ status: 400 }),
) {}

/** The request body is larger than this endpoint accepts. */
export class PayloadTooLarge extends Schema.TaggedError<PayloadTooLarge>()(
  "PayloadTooLarge",
  { message: Schema.String, maxBytes: Schema.Int },
  HttpApiSchema.annotations({ status: 413 }),
) {}

/**
 * A fork took its snapshot but could not create the new VM. The snapshot is
 * kept and belongs to the caller's tenant. Retrying with the same
 * Idempotency-Key creates the VM from this snapshot without taking another.
 */
export class ForkIncomplete extends Schema.TaggedError<ForkIncomplete>()(
  "ForkIncomplete",
  { message: Schema.String, snapshotId: SnapshotId, ...CreationRecovery },
  HttpApiSchema.annotations({
    status: 503,
    description:
      "The fork's snapshot was taken but the VM allocation could not be confirmed. The snapshot stays in the caller's tenant. Inspect or retry with the original Idempotency-Key or returned creationKey; an unknown allocation may already exist.",
  }),
) {}

export const snapshotNotFound = () => new NotFound({ message: "Snapshot not found" });
export const fileNotFound = () => new NotFound({ message: "File not found" });
export const badRequest = (message: string) => new BadRequest({ message });
export const conflict = (message: string) => new Conflict({ message });
