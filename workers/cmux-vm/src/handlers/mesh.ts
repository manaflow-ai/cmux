/**
 * Mesh experiment endpoints (cx-0op, workers/cmux-vm/mesh/M1-PLAN.md).
 *
 * Order on every route: the experiment gate (404 for a team without the
 * experiment, before anything else is read), then the scope (403), the rate
 * limit (429), then ownership through the caller's tenant (another tenant's id
 * is 404). The ACL is the only writer of provider firewall rules for a mesh:
 * rules are created from two SameMesh proofs and deleted only with an
 * OwnedMeshRule proof, new rules before old ones (DESIGN.md 4.3).
 */
import { HttpApiBuilder, HttpServerRequest } from "@effect/platform";
import { name, type Named } from "@gdp-ts/core";
import { Clock, Duration, Effect, Either, Option, Schema } from "effect";
import { CmuxVmApi } from "../api.ts";
import { Acl, AclApplied, Device, DeviceAddress, DeviceEnrollment, DeviceIntentId, DeviceIntentRevocation, DeviceList, DeviceOverlayPolicy, EnrollmentCode, Mesh, MeshList, MeshMember, OverlayPolicy, PeerMap, TunnelConfig } from "../api/mesh.ts";
import { MembershipCache } from "../auth/membership-cache.ts";
import { TeamAdmin } from "../auth/team-admin.ts";
import { MeshStore, type MeshDeviceRow } from "../db/mesh.ts";
import { absenceIsFinal, authorizes, intentState, reconcileLive, type IntentAttemptRow, type IntentCaller } from "../db/mesh-intents.ts";
import type { OverlayServerRow } from "../db/overlay-servers.ts";
import { type AuditEntry, AuditStore, OwnershipStore } from "../db/stores.ts";
import { actorRef, carriesRequiredLabels, CurrentPrincipal, type Principal } from "../domain/principal.ts";
import type { Scope } from "../domain/scopes.ts";
import {
  BadRequest,
  Conflict,
  Forbidden,
  missingScope,
  NotFound,
  PaymentRequired,
  QuotaExceeded,
  ServiceUnavailable,
  unavailable,
  vmNotFound,
} from "../errors.ts";
import {
  UserId,
  randomIdBody,
  newDeviceId,
  newMeshId,
  newTunnelId,
  parseDeviceId,
  parseMeshId,
  parseTunnelId,
  parseVmId,
  type DeviceId,
  type MeshId,
  type TunnelId,
  type VmId,
} from "../lib/ids.ts";
import type { RateClass } from "../limits/ledger.ts";
import { TenantLimits } from "../limits/service.ts";
import { outsideSourceSlash64, parseDeviceIpv6, planApply, type AclDocument, type CompileResult, type DesiredRule } from "../mesh/acl.ts";
import { ENROLLMENT_CODE_TTL_MS, MESH_MTU, MESH_PERSISTENT_KEEPALIVE_SECONDS, MESH_SLOTS, MeshConfig, slotCidr } from "../mesh/config.ts";
import { sha256Hex } from "../mesh/signed-request.ts";
import { actorOf, ownerStillValid } from "../mesh/owner.ts";
import { projectOverlayPeers } from "../mesh/overlay-policy.ts";
import { projectVmPeers } from "../mesh/vm-policy.ts";
import { deviceHoldsKey, type DeviceHoldsKey } from "../proofs/device-holds-key.ts";
import { keyHasScope, type KeyHasScope } from "../proofs/key-has-scope.ts";
import { tenantMayCreateDevice, tenantMayCreateMesh } from "../proofs/mesh-may-create.ts";
import { MESH_CREATION_LABEL } from "../proofs/mesh-creation.ts";
import { ownedDeviceAddressRules, ownedMeshRules, sameMeshSnapshot, type OwnedMeshRule } from "../proofs/same-mesh.ts";
import type { TenantMayCreate } from "../proofs/tenant-may-create.ts";
import { callerActsOnDevice, callerActsOnTunnel, enrolledBy, isTenantAdmin, type CallerActsOnDevice } from "../proofs/device-owner.ts";
import { tenantOwnsDevice, tenantOwnsMesh, tenantOwnsTunnel, tenantOwnsVm, type TenantOwnsResource } from "../proofs/tenant-owns-resource.ts";
import { UpstreamMesh, type TunnelInfo } from "../upstream/mesh.ts";
import { audited, dependencyDown, rateLimit } from "./common.ts";
import { createMeshWithKey } from "./mesh-creation.ts";
import { readMeshMember } from "./mesh-member.ts";
import { compileMeshPolicy as compileFor } from "./mesh-policy-inventory.ts";
import { readVmReceiverPolicy } from "./vm-receiver-policy.ts";

const experimentOff = () => new NotFound({ message: "Not found" });
const meshNotFound = () => new NotFound({ message: "Mesh not found" });
const deviceNotFound = () => new NotFound({ message: "Device not found" });
const tunnelNotFound = () => new NotFound({ message: "Tunnel not found" });
const intentNotFound = () => new NotFound({ message: "Device intent not found" });
const intentRevoked = () =>
  new Conflict({ message: "This device intent was revoked; enroll with a new intentId", code: "mesh.device.intent_revoked" });
const intentInProgress = () => new Conflict({ message: "Another enroll with this intentId is in progress; retry shortly" });
const intentReconciling = () => new ServiceUnavailable({ message: "An earlier enroll with this intentId is being cleaned up; retry" });

/** A structured Worker log line naming only public ids. */
const logEvent = (event: string, fields: Record<string, string>) => Effect.sync(() => console.error(JSON.stringify({ event, ...fields })));

/** Phase timings of one request, logged as one event so `wrangler tail` shows where its time went. */
type Phases = Record<string, string>;

/** Runs `effect` and records its wall time in `into[key]` (milliseconds), success or failure. */
const phase = <A, E, R>(into: Phases | undefined, key: string, effect: Effect.Effect<A, E, R>): Effect.Effect<A, E, R> =>
  into === undefined
    ? effect
    : Effect.gen(function* () {
        const started = yield* Clock.currentTimeMillis;
        return yield* effect.pipe(Effect.ensuring(Effect.flatMap(Clock.currentTimeMillis, (at) => Effect.sync(() => { into[key] = String(at - started); }))));
      });

/**
 * Runs an attach and logs its mesh_vm_attach line after the attach's audit write, which is a serial database step
 * that queues under load: auditMs times AuditStore.append, and totalMs runs from where the attach calls `begin`
 * through that write. An attach refused before `begin` (the caller gate, rate limit or mesh ownership) logs nothing.
 */
export const timedAttach = <A, E, R>(phases: Phases, run: (begin: Effect.Effect<number>) => Effect.Effect<A, E, R>) =>
  Effect.suspend(() => {
    let started: number | null = null;
    const begin = Effect.tap(Clock.currentTimeMillis, (at) => Effect.sync(() => { started = at; }));
    return run(begin).pipe(
      Effect.provideServiceEffect(AuditStore, Effect.map(AuditStore, (store) => ({ ...store, append: (entry: AuditEntry) => phase(phases, "auditMs", store.append(entry)) }))),
      Effect.ensuring(Effect.suspend(() => {
        const from = started;
        return from === null ? Effect.void : Effect.flatMap(Clock.currentTimeMillis, (at) => logEvent("mesh_vm_attach", { ...phases, totalMs: String(at - from) }));
      })),
    );
  });

const now = Effect.map(Clock.currentTimeMillis, (ms) => new Date(ms));

/**
 * The configured service may create a mesh in a personal tenant before that
 * tenant is added to the static experiment list. Once that live mesh exists,
 * the tenant's users and API keys may use it too. Keep service callers
 * restricted to the configured service list and cap the fallback to one
 * indexed ownership query so this remains a gate rather than a tenant-wide
 * scan.
 */
export const meshEnabledFor = (tenantId: Principal["tenantId"], actor: string) =>
  Effect.gen(function* () {
    const config = yield* MeshConfig;
    if (!config.experiment) return false;
    if (config.enabledFor(tenantId, actor)) return true;
    if (actor.startsWith("service:")) return false;
    const ownership = yield* OwnershipStore;
    const meshes = yield* ownership
      .listPage(tenantId, "mesh", { limit: 100, after: null, only: null, labels: null })
      .pipe(Effect.catchAll(dependencyDown("ownership.list")));
    return meshes.some((mesh) => config.serviceActors.has(mesh.createdBy));
  });

/** The experiment gate: a team without the experiment sees no mesh route at all. */
const gate = Effect.gen(function* () {
  const principal = yield* CurrentPrincipal;
  if (!(yield* meshEnabledFor(principal.tenantId, actorRef(principal.actor)))) return yield* Effect.fail(experimentOff());
  return principal;
});

export const withMeshCaller = <const S extends Scope, A, E, R>(
  scope: S,
  rateClass: RateClass,
  k: <C>(caller: Named<C, Principal>, granted: KeyHasScope<C, S>) => Effect.Effect<A, E, R>,
  phases?: Phases,
) =>
  Effect.gen(function* () {
    const principal = yield* phase(phases, "gateMs", gate);
    return yield* name(principal, (caller) =>
      Effect.gen(function* () {
        const granted = keyHasScope(caller, scope);
        if (granted === null) return yield* Effect.fail(missingScope(scope));
        yield* phase(phases, "rateMs", rateLimit(principal, rateClass));
        return yield* k(caller, granted);
      }),
    );
  });

export const withOwnedMesh = <const S extends Scope, A, E, R>(
  rawId: string,
  scope: S,
  rateClass: RateClass,
  k: <C, M>(
    caller: Named<C, Principal>,
    mesh: Named<M, MeshId>,
    proofs: { readonly owns: TenantOwnsResource<C, M>; readonly scope: KeyHasScope<C, S> },
  ) => Effect.Effect<A, E, R>,
  phases?: Phases,
) =>
  withMeshCaller(scope, rateClass, (caller, granted) =>
    Effect.gen(function* () {
      const parsed = parseMeshId(rawId);
      if (Option.isNone(parsed)) return yield* Effect.fail(meshNotFound());
      return yield* name(parsed.value, (mesh) =>
        Effect.gen(function* () {
          const owns = yield* phase(phases, "ownsMeshMs", tenantOwnsMesh(caller, mesh).pipe(Effect.catchAll(dependencyDown("ownership.find"))));
          if (owns === null) return yield* Effect.fail(meshNotFound());
          return yield* k(caller, mesh, { owns, scope: granted });
        }),
      );
    }),
    phases,
  );

const withOwnedDevice = <const S extends Scope, A, E, R>(
  rawId: string,
  scope: S,
  rateClass: RateClass,
  k: <C, D>(
    caller: Named<C, Principal>,
    device: Named<D, DeviceId>,
    proofs: { readonly owns: TenantOwnsResource<C, D>; readonly scope: KeyHasScope<C, S>; readonly acts: CallerActsOnDevice<C, D> },
    row: MeshDeviceRow,
  ) => Effect.Effect<A, E, R>,
) =>
  withMeshCaller(scope, rateClass, (caller, granted) =>
    Effect.gen(function* () {
      const parsed = parseDeviceId(rawId);
      if (Option.isNone(parsed)) return yield* Effect.fail(deviceNotFound());
      const store = yield* MeshStore;
      return yield* name(parsed.value, (device) =>
        Effect.gen(function* () {
          const owns = yield* tenantOwnsDevice(caller, device).pipe(Effect.catchAll(dependencyDown("ownership.find")));
          if (owns === null) return yield* Effect.fail(deviceNotFound());
          const row = yield* store.getDevice(caller.value.tenantId, device.value).pipe(Effect.catchAll(dependencyDown("mesh.getDevice")));
          if (Option.isNone(row)) return yield* Effect.fail(deviceNotFound());
          // Inside the tenant, only the enrolling principal or a tenant admin sees the device (cx-0op.4).
          const acts = yield* callerActsOnDevice(caller, device, owns, row.value).pipe(Effect.mapError(unavailable));
          if (acts === null) return yield* Effect.fail(deviceNotFound());
          return yield* k(caller, device, { owns, scope: granted, acts }, row.value);
        }),
      );
    }),
  );

/** A session must belong to a team admin; an API key is trusted with the scope it was issued (by an admin). */
const requireAdmin = (principal: Principal, scope: Scope) =>
  Effect.gen(function* () {
    if (principal.actor.kind !== "session") return;
    const admin = yield* (yield* TeamAdmin).isAdmin(principal.tenantId, principal.actor.userId).pipe(Effect.mapError(unavailable));
    if (!admin) return yield* Effect.fail(new Forbidden({ message: "Only a team admin can change the mesh or its ACL", missingScope: scope }));
  });

const toMesh = (id: string, displayName: string | null, cidr: string, createdAt: Date) =>
  new Mesh({ id: MeshId_(id), displayName, ipv4Cidr: cidr, createdAt: createdAt.toISOString() });

// Rows hold ids this service minted and validated on write; decode them back to their brands.
const MeshId_ = (id: string): MeshId => Option.getOrThrow(parseMeshId(id));
const DeviceId_ = (id: string): DeviceId => Option.getOrThrow(parseDeviceId(id));
const TunnelId_ = (id: string): TunnelId => Option.getOrThrow(parseTunnelId(id));
const VmId_ = (id: string): VmId => Option.getOrThrow(parseVmId(id));

const toDevice = (row: MeshDeviceRow) =>
  new Device({
    id: DeviceId_(row.deviceId),
    meshId: MeshId_(row.meshId),
    name: row.name,
    wgPublicKey: row.wgPublicKey,
    installPublicKey: row.installPublicKey,
    tunnelId: TunnelId_(row.tunnelId),
    createdAt: row.createdAt.toISOString(),
  });

const toTunnel = (row: MeshDeviceRow, info: TunnelInfo) =>
  new TunnelConfig({
    id: TunnelId_(row.tunnelId),
    meshId: MeshId_(row.meshId),
    deviceId: DeviceId_(row.deviceId),
    endpointHost: info.endpointHost,
    endpointPort: info.endpointPort,
    serverPublicKey: info.serverPublicKey,
    interfaceAddress: info.interfaceAddress,
    meshAddress: info.meshAddress,
    allowedIps: [...info.allowedIps],
    mtu: MESH_MTU,
    persistentKeepaliveSeconds: MESH_PERSISTENT_KEEPALIVE_SECONDS,
  });

const EMPTY_ACL: AclDocument = { rules: [] };


const compiled = (result: CompileResult) =>
  Effect.gen(function* () {
    if (result.ok) return result.rules;
    if (result.reason === "invalid") return yield* Effect.fail(new BadRequest({ message: result.message }));
    if (result.reason === "overlayPerDevice" || result.reason === "overlayPerMesh") return yield* Effect.fail(new QuotaExceeded({ message: result.message }));
    return yield* Effect.fail(
      new QuotaExceeded({
        message: result.message,
        budget: result.reason === "perResource" ? "firewallRule.perResource" : "firewallRule.perMesh",
      }),
    );
  });

/** Called under the writer before recording a destination that expands existing wildcards. */
export const assertOverlayServerFits = (tenantId: Principal["tenantId"], row: OverlayServerRow) => Effect.gen(function* () {
  const acl = yield* (yield* MeshStore).currentAcl(tenantId, row.meshId).pipe(Effect.catchAll(dependencyDown("mesh.currentAcl")));
  const document = Option.match(acl, { onNone: () => EMPTY_ACL, onSome: (version) => version.document });
  const { result } = yield* compileFor(tenantId, row.meshId, document, false, [row]);
  yield* compiled(result);
});

const ruleCreateError = (error: { readonly status: number | null }) =>
  error.status === 409
    ? new QuotaExceeded({ message: "The platform's firewall rule limit is reached; try again later", retryAfterSeconds: 300, budget: "firewallRule.account" })
    : error.status === 404
      ? new Conflict({ message: "A device or VM left the mesh during the change; apply again" })
      : unavailable(error);

/** Rules created at the provider between two database writes: one multi-row insert records each batch. */
const RULE_RECORD_BATCH = 32;

/**
 * Deletes `rules` of mesh `meshId` at the provider (8 at a time; a rule already
 * gone there counts as deleted) and marks the deleted ones in the rule table,
 * RULE_RECORD_BATCH per update. Every delete of a batch settles before its
 * update, so a failed delete never leaves a sibling's deleted rule unmarked; the
 * first failure stops before the next batch. Marked one row per statement, the
 * deletes waited on the request's one database connection: an attach that
 * removed a deleted VM's 138 rules took 21 s, nearly all of it these writes.
 */
const deleteRules = <C, M>(tenantId: Principal["tenantId"], meshId: string, rules: ReadonlyArray<OwnedMeshRule<C, M>>) =>
  Effect.gen(function* () {
    const store = yield* MeshStore;
    const upstream = yield* UpstreamMesh;
    for (let start = 0; start < rules.length; start += RULE_RECORD_BATCH) {
      const settled = yield* Effect.forEach(
        rules.slice(start, start + RULE_RECORD_BATCH),
        (proof) =>
          Effect.either(
            upstream.deleteRule(proof).pipe(
              // Already gone upstream (it named a tunnel or VM that was deleted): finish here.
              Effect.catchIf((error) => error.status === 404, () => Effect.void),
              Effect.mapError(unavailable),
              Effect.as(proof.rule.key),
            ),
          ),
        { concurrency: 8 },
      );
      const deleted = settled.flatMap((result) => (Either.isRight(result) ? [result.right] : []));
      yield* store.markRulesDeleted(tenantId, meshId, deleted, yield* now).pipe(Effect.catchAll(dependencyDown("mesh.markRulesDeleted")));
      const failed = settled.find(Either.isLeft);
      if (failed !== undefined) return yield* Effect.fail(failed.left);
    }
  });

/**
 * Makes the mesh's provider rules equal `desired`: creates every missing rule
 * (8 at a time), and only when all of them exist deletes the surplus, so
 * traffic both the old and the new policy allow never stops. A failed create
 * stops before any delete.
 *
 * Only the rules missing from the mesh's rule table are created (planApply), so
 * a machine joining a mesh of N devices creates its N x ports rules and nothing
 * else, and applying the same ACL again creates none. Every database read the
 * creates need is taken once before them (sameMeshSnapshot: four queries, not
 * four per rule) and created rules are recorded RULE_RECORD_BATCH per insert:
 * per rule, a new VM in a test mesh of 40 capture devices made ~800 sequential
 * round trips on the request's one database connection and its apply took ~120 s.
 */
const reconcile = <C, M>(
  caller: Named<C, Principal>,
  mesh: Named<M, MeshId>,
  ownsMesh: TenantOwnsResource<C, M>,
  desired: ReadonlyArray<DesiredRule>,
  phases?: Phases,
) =>
  Effect.gen(function* () {
    const store = yield* MeshStore;
    const upstream = yield* UpstreamMesh;
    const tenantId = caller.value.tenantId;
    const current = yield* phase(phases, "listRulesMs", ownedMeshRules(caller, mesh, ownsMesh).pipe(Effect.catchAll(dependencyDown("mesh.listRules"))));
    const plan = planApply(
      current.map((proof) => ({ key: proof.rule.key, proof })),
      desired,
    );
    const members =
      plan.create.length === 0
        ? null
        : yield* phase(
            phases,
            "snapshotMs",
            sameMeshSnapshot(
              caller,
              mesh,
              ownsMesh,
              plan.create.map((rule) => rule.deviceId),
              plan.create.map((rule) => rule.vmId),
            ).pipe(Effect.catchAll(dependencyDown("mesh.sameMesh"))),
          );
    const createOne = (rule: DesiredRule) =>
      Effect.gen(function* () {
        const device = parseDeviceId(rule.deviceId);
        const vm = parseVmId(rule.vmId);
        if (members === null || Option.isNone(device) || Option.isNone(vm)) return yield* Effect.fail(unavailable());
        return yield* name(device.value, vm.value, (source, destination) =>
          Effect.gen(function* () {
            const sourceProof = members.device(source);
            const destinationProof = members.vm(destination);
            if (sourceProof === null || destinationProof === null) {
              return yield* Effect.fail(new Conflict({ message: "A device or VM left the mesh during the change; apply again" }));
            }
            const created = yield* upstream
              .createRule(mesh, source, destination, { source: sourceProof, destination: destinationProof }, { protocol: rule.protocol, port: rule.port, sourceCidr: rule.cidr })
              .pipe(Effect.mapError(ruleCreateError));
            return { rule, created, at: yield* now };
          }),
        );
      });
    const createsStarted = yield* Clock.currentTimeMillis;
    let providerMs = 0;
    let recordMs = 0;
    for (let start = 0; start < plan.create.length; start += RULE_RECORD_BATCH) {
      // Every create of the batch settles (none is left unrecorded by a sibling's failure), then the batch's rows go
      // in one insert, then the first failure, if any, stops the apply before any delete.
      const batchStarted = yield* Clock.currentTimeMillis;
      const settled = yield* Effect.forEach(plan.create.slice(start, start + RULE_RECORD_BATCH), (rule) => Effect.either(createOne(rule)), { concurrency: 8 });
      const made = settled.flatMap((result) => (Either.isRight(result) ? [result.right] : []));
      const recordStarted = yield* Clock.currentTimeMillis;
      providerMs += recordStarted - batchStarted;
      yield* store
        .recordRules(
          tenantId,
          made.map(({ rule, created, at }) => ({
            meshId: mesh.value,
            key: rule.key,
            upstreamRuleId: created.upstreamRuleId,
            deviceId: rule.deviceId,
            vmId: rule.vmId,
            protocol: rule.protocol,
            port: rule.port,
            createdAt: at,
          })),
        )
        .pipe(
          // Unrecorded, a rule could never be deleted by future ACL updates: discard every rule created in this batch
          // (both tunnel and address rules) at once, and log any whose discard fails for the operator.
          Effect.tapError(() =>
            Effect.forEach(
              made,
              ({ rule, created }) =>
                upstream.discardCreatedRule(created).pipe(
                  Effect.catchAll(() =>
                    logEvent(rule.cidr === null ? "mesh_rule_discard_failed" : "mesh_address_rule_discard_failed", {
                      meshId: mesh.value,
                      ruleKey: rule.key,
                    }),
                  ),
                ),
              { concurrency: 8, discard: true },
            ),
          ),
          Effect.catchAll(dependencyDown("mesh.recordRules")),
        );
      recordMs += (yield* Clock.currentTimeMillis) - recordStarted;
      const failed = settled.find(Either.isLeft);
      if (failed !== undefined) return yield* Effect.fail(failed.left);
    }
    if (plan.create.length > 0) {
      // Where a large apply's time goes (provider creates or database writes), readable in wrangler tail.
      yield* logEvent("mesh_rules_created", {
        meshId: mesh.value,
        created: String(plan.create.length),
        totalMs: String((yield* Clock.currentTimeMillis) - createsStarted),
        providerMs: String(providerMs),
        recordMs: String(recordMs),
      });
    }
    if (phases !== undefined) {
      phases.created = String(plan.create.length);
      phases.createMs = String(providerMs);
      phases.recordMs = String(recordMs);
      phases.removed = String(plan.remove.length);
    }
    yield* phase(phases, "removeMs", deleteRules(tenantId, mesh.value, plan.remove.map(({ proof }) => proof)));
    return { created: plan.create.length, deleted: plan.remove.length, ruleCount: desired.length };
  });

/**
 * The mesh's apply coverage, in the tenant's Durable Object beside its writer
 * lock: `wanted` counts VM attaches, `applied` is the highest count a landed
 * apply of the mesh's current state had read before it compiled. An attach
 * whose count is applied is reachable, so it answers without an apply of its
 * own: N concurrent attaches (one mesh per team) cost one or two applies, not N
 * one after another (10 Cloud creates answered from 7.8 s to 28.5 s on staging).
 */
const coverageKey = (meshId: string) => `mesh-apply:${meshId}`;

/**
 * Re-applies the mesh's current ACL after its devices or VMs changed, as the
 * mesh's writer. Every caller compiles the stored state, so each records its
 * landed apply as covering every attach counted before its read; a failed or
 * cut apply records nothing. Only attaches skip an apply when covered: an
 * enroll, an address publish (which also repairs missing rules) and a
 * revocation always apply, and an ACL change applies its own new document
 * (putMeshAcl) and so needs no count.
 */
const reconcileCurrent = <C, M>(caller: Named<C, Principal>, mesh: Named<M, MeshId>, ownsMesh: TenantOwnsResource<C, M>, phases?: Phases) =>
  Effect.gen(function* () {
    const store = yield* MeshStore;
    const limits = yield* TenantLimits;
    const tenantId = caller.value.tenantId;
    // Read before the ACL and the inventory: each attach counted up to here wrote its member row first, so this compile
    // reads it. Unreadable, the apply still runs and simply covers no one.
    const wanted = yield* limits.coverageWanted(tenantId, coverageKey(mesh.value)).pipe(Effect.option);
    const acl = yield* phase(phases, "aclMs", store.currentAcl(tenantId, mesh.value).pipe(Effect.catchAll(dependencyDown("mesh.currentAcl"))));
    const document = Option.match(acl, { onNone: () => EMPTY_ACL, onSome: (row) => row.document });
    const { result } = yield* phase(phases, "compileMs", compileFor(tenantId, mesh.value, document, false, [], phases));
    const desired = yield* compiled(result);
    const applied = yield* reconcile(caller, mesh, ownsMesh, desired, phases);
    if (Option.isSome(wanted)) {
      // Unrecorded, the attaches it covered each apply again (a no-op at the provider): slower, never wrong.
      yield* limits.coverageApplied(tenantId, coverageKey(mesh.value), wanted.value).pipe(
        Effect.catchAll(() => logEvent("mesh_apply_coverage_unrecorded", { meshId: mesh.value })),
      );
    }
    return applied;
  });

/** Billing (402) then the budget (429); runs `k` with the proof and releases the reservation afterwards. */
const withSlot = <C, K extends "mesh" | "device", A, E, R, E2, R2>(
  decision: Effect.Effect<
    { readonly _tag: "granted"; readonly proof: TenantMayCreate<C, K> } | { readonly _tag: "not_entitled" } | { readonly _tag: "over_budget"; readonly limit: number },
    E2,
    R2
  >,
  tenantId: Principal["tenantId"],
  budget: "mesh.perTenant" | "device.perMesh",
  k: (proof: TenantMayCreate<C, K>) => Effect.Effect<A, E, R>,
) =>
  Effect.gen(function* () {
    const decided = yield* decision.pipe(Effect.mapError(unavailable));
    if (decided._tag === "not_entitled") return yield* Effect.fail(new PaymentRequired({ message: "This team's plan does not include meshes" }));
    if (decided._tag === "over_budget") {
      return yield* Effect.fail(
        new QuotaExceeded({
          message:
            budget === "mesh.perTenant"
              ? `This team already has its limit of ${decided.limit} mesh${decided.limit === 1 ? "" : "es"}`
              : `This mesh already has its limit of ${decided.limit} devices`,
          budget,
        }),
      );
    }
    const limits = yield* TenantLimits;
    return yield* k(decided.proof).pipe(Effect.ensuring(limits.release(tenantId, decided.proof.reservationId)));
  });

export interface MeshWriterTiming {
  /** How long the lock outlives its holder's last renewal: what a writer that died without unlocking blocks the mesh for. */
  readonly leaseMs: number;
  /** How often a live writer renews its lease; well under `leaseMs`, so a slow renewal never lets it lapse. */
  readonly renewEveryMs: number;
  /** How long a change waits for the writer before it answers 409. */
  readonly waitMs: number;
}

/**
 * A short lease, renewed while the writer runs. The Workers runtime drops a
 * request's pending work when its client disconnects (outcome `canceled`), so
 * neither the unlock nor the next renewal runs: the lock then lapses within
 * one lease (30 s), not the five minutes a fixed lease had to allow for the
 * largest apply (500 rules, ~32 s). A live apply of any length keeps renewing.
 */
const MESH_WRITER_TIMING: MeshWriterTiming = { leaseMs: 30_000, renewEveryMs: 10_000, waitMs: 15_000 };

/**
 * Runs `effect` as the mesh's only writer of provider rules (DESIGN.md 4.1,
 * M4 decision): a lock in the tenant's Durable Object, held for the whole
 * read-compile-apply, so two reconciles (an ACL apply and an enroll, a VM
 * join or a revocation) never plan from different ACL versions or create the
 * same rule twice. A change that cannot get the lock in 15 s is a 409.
 *
 * The lease is renewed every `renewEveryMs` while `effect` runs. If a renewal
 * finds the lock taken by someone else, or no renewal has succeeded for
 * `leaseMs - renewEveryMs` (so the lease could lapse before the next one),
 * `effect` is interrupted and the change answers 503: it never keeps writing
 * once another writer may hold the lock. Reads that fence their own snapshot
 * (the member and receiver-policy reads) do not take this lock.
 */
export const withMeshWriter = <A, E, R>(tenantId: Principal["tenantId"], meshId: string, effect: Effect.Effect<A, E, R>, timing: MeshWriterTiming = MESH_WRITER_TIMING) =>
  Effect.gen(function* () {
    const holder = crypto.randomUUID();
    yield* acquireMeshWriter(tenantId, meshId, holder, null, timing);
    return yield* holdMeshWriter(tenantId, meshId, holder, effect, timing);
  });

/**
 * withMeshWriter for an attach counted as change `need` of the mesh's apply
 * coverage: while it waits for the lock, each try first asks whether an apply
 * that read its member row has landed, and if so it leaves the queue with
 * None and runs nothing. The check and the lock are one Durable Object call,
 * so an apply cannot land between them: an attach that takes the lock is not
 * yet covered and runs `effect` itself.
 */
const withMeshWriterUnlessCovered = <A, E, R>(tenantId: Principal["tenantId"], meshId: string, need: number, effect: Effect.Effect<A, E, R>, timing: MeshWriterTiming = MESH_WRITER_TIMING) =>
  Effect.gen(function* () {
    const holder = crypto.randomUUID();
    if ((yield* acquireMeshWriter(tenantId, meshId, holder, need, timing)) === "covered") return Option.none<A>();
    return Option.some(yield* holdMeshWriter(tenantId, meshId, holder, effect, timing));
  });

/** Waits up to `timing.waitMs` for the mesh's writer lock (409 past it), or, with `need`, until that change is covered. */
const acquireMeshWriter = (tenantId: Principal["tenantId"], meshId: string, holder: string, need: number | null, timing: MeshWriterTiming) =>
  Effect.gen(function* () {
    const limits = yield* TenantLimits;
    const key = `mesh-writer:${meshId}`;
    const started = yield* Clock.currentTimeMillis;
    let delayMs = 20;
    for (;;) {
      const outcome = need === null
        ? yield* limits.lock(tenantId, key, holder, timing.leaseMs).pipe(Effect.map((taken) => (taken ? "taken" : "busy")), Effect.catchAll(dependencyDown("limits.lock")))
        : yield* limits.lockUnlessCovered(tenantId, key, holder, timing.leaseMs, coverageKey(meshId), need).pipe(Effect.catchAll(dependencyDown("limits.lock")));
      if (outcome !== "busy") return outcome;
      if ((yield* Clock.currentTimeMillis) - started >= timing.waitMs) {
        return yield* Effect.fail(new Conflict({ message: "Another change to this mesh is in progress; retry" }));
      }
      yield* Effect.sleep(Duration.millis(delayMs));
      delayMs = Math.min(delayMs * 2, 400);
    }
  });

/** Runs `effect` as the holder of the mesh's writer lock, renewing its lease, then unlocks. */
const holdMeshWriter = <A, E, R>(tenantId: Principal["tenantId"], meshId: string, holder: string, effect: Effect.Effect<A, E, R>, timing: MeshWriterTiming) =>
  Effect.gen(function* () {
    const limits = yield* TenantLimits;
    const key = `mesh-writer:${meshId}`;
    const renewal: Effect.Effect<never, ServiceUnavailable> = Effect.gen(function* () {
      let renewedAt = yield* Clock.currentTimeMillis;
      for (;;) {
        yield* Effect.sleep(Duration.millis(timing.renewEveryMs));
        const kept = yield* Effect.either(limits.lock(tenantId, key, holder, timing.leaseMs));
        const at = yield* Clock.currentTimeMillis;
        if (Either.isRight(kept) && kept.right) {
          renewedAt = at;
          continue;
        }
        if (Either.isRight(kept) || at - renewedAt >= timing.leaseMs - timing.renewEveryMs) {
          yield* logEvent("mesh_writer_lease_lost", { meshId, cause: Either.isRight(kept) ? "taken" : "unrenewed" });
          return yield* Effect.fail(unavailable());
        }
      }
    });
    // Whichever ends first wins; the effect ending stops the renewals, and a lost lease interrupts the effect.
    return yield* Effect.raceFirst(effect, renewal).pipe(Effect.ensuring(limits.unlock(tenantId, key, holder)));
  });

/**
 * Revokes one device (DELETE and the G1 membership webhook): closes first, as
 * deleting the tunnel by its recorded id ends access and the provider deletes
 * the tunnel's rules with it; then the device's rule rows, ownership rows and
 * device row are marked deleted.
 */
const closeDevice = <C, D>(
  caller: Named<C, Principal>,
  device: Named<D, DeviceId>,
  proofs: { readonly owns: TenantOwnsResource<C, D>; readonly scope: KeyHasScope<C, "mesh:join">; readonly acts: CallerActsOnDevice<C, D> },
  row: MeshDeviceRow,
) =>
  Effect.gen(function* () {
    const tenantId = caller.value.tenantId;
    const store = yield* MeshStore;
    const upstream = yield* UpstreamMesh;
    // The device's enroll intent (migration 0018) is revoked first, while the device is still visible: a failure here
    // is a 503 a retried DELETE repeats, so a late repeat of the enroll never makes the device again.
    yield* store.revokeIntentOfDevice(tenantId, device.value, yield* now).pipe(Effect.catchAll(dependencyDown("mesh.revokeIntentOfDevice")));
    yield* upstream.deleteDeviceTunnel(device, proofs).pipe(
      Effect.catchIf((error) => error.status === 404, () => Effect.void),
      Effect.mapError(unavailable),
    );
    // Address rules name a cidr, not the tunnel, so the tunnel delete leaves them: delete them by their recorded ids,
    // as the mesh's writer, so a publish that is creating one finishes (and records it) first. The tunnel is already gone above, so a
    // revocation never waits for this lock to end access through the tunnel.
    const parsedMesh = parseMeshId(row.meshId);
    if (Option.isSome(parsedMesh)) {
      yield* name(parsedMesh.value, (mesh) =>
        withMeshWriter(
          tenantId,
          mesh.value,
          Effect.gen(function* () {
            const addressRules = yield* ownedDeviceAddressRules(caller, mesh, proofs.owns, device).pipe(Effect.catchAll(dependencyDown("mesh.listRules")));
            yield* Effect.forEach(
              addressRules,
              (rule) =>
                upstream.deleteRule(rule).pipe(
                  Effect.catchIf((error) => error.status === 404, () => Effect.void),
                  Effect.mapError(unavailable),
                ),
              { concurrency: 8, discard: true },
            );
            // Only after every address rule is gone (a failed delete leaves the device live, so DELETE and the G1
            // webhook can retry), and still as the writer, so a publish waiting for the lock finds no live device.
            yield* store.markDeviceDeleted(tenantId, device.value, yield* now).pipe(Effect.catchAll(dependencyDown("mesh.markDeviceDeleted")));
          }),
        ),
      );
    }
    const at = yield* now;
    const rules = yield* store.listRules(tenantId, row.meshId).pipe(Effect.catchAll(dependencyDown("mesh.listRules")));
    yield* store
      .markRulesDeleted(tenantId, row.meshId, rules.filter((rule) => rule.deviceId === device.value).map((rule) => rule.key), at)
      .pipe(Effect.catchAll(dependencyDown("mesh.markRulesDeleted")));
    const ownership = yield* OwnershipStore;
    yield* Effect.all([
      ownership.markDeleted(tenantId, "device", device.value, at),
      ownership.markDeleted(tenantId, "tunnel", row.tunnelId, at),
      store.markDeviceDeleted(tenantId, device.value, at),
    ]).pipe(Effect.catchAll(dependencyDown("mesh.deleteDevice")));
    // Its deletion is confirmed: the (revoked) intent no longer counts as committed, so after its tombstone it can be used again.
    yield* store.releaseCommitOfDevice(tenantId, device.value, at).pipe(Effect.catchAll(dependencyDown("mesh.releaseCommitOfDevice")));
  });

/** A refused install-key signature: stale or forged is 403, a replay 409. */
const signatureRefused = (reason: "stale" | "invalid" | "replayed") =>
  reason === "replayed"
    ? new Conflict({ message: "This signed request was already used; sign a new one" })
    : new Forbidden({
        message: reason === "stale" ? "The request's signedAt is more than 120 s from the server's clock; sign it again" : "The install-key signature does not verify",
      });

/** The peer map of the device in `row`: the VMs its ACL lets it reach, and on which ports. */
const peerMapOf = (tenantId: Principal["tenantId"], deviceId: string, row: MeshDeviceRow) =>
  Effect.gen(function* () {
    const store = yield* MeshStore;
    const acl = yield* store.currentAcl(tenantId, row.meshId).pipe(Effect.catchAll(dependencyDown("mesh.currentAcl")));
    const document = Option.match(acl, { onNone: () => EMPTY_ACL, onSome: (version) => version.document });
    const { result, members } = yield* compileFor(tenantId, row.meshId, document, false);
    const rules = result.ok ? result.rules : [];
    const peers = projectVmPeers(deviceId, members, rules).map((peer) => ({ ...peer, id: VmId_(peer.id) }));
    return new PeerMap({
      deviceId: DeviceId_(deviceId),
      meshId: MeshId_(row.meshId),
      aclVersion: Option.match(acl, { onNone: () => 0, onSome: (version) => version.version }),
      peers,
    });
  });

/** Reads one identity inventory while holding the mesh's ACL/removal writer lock. */
export const overlayPolicyOf = (tenantId: Principal["tenantId"], deviceId: string, row: { readonly meshId: string }) =>
  withMeshWriter(tenantId, row.meshId, Effect.gen(function* () {
    const store = yield* MeshStore;
    const acl = yield* store.currentAcl(tenantId, row.meshId).pipe(Effect.catchAll(dependencyDown("mesh.currentAcl")));
    const document = Option.match(acl, { onNone: () => EMPTY_ACL, onSome: (version) => version.document });
    const { result, members, devices } = yield* compileFor(tenantId, row.meshId, document, false);
    if (!result.ok) return yield* Effect.fail(unavailable());
    // Re-read the subject under the lock: an earlier ownership proof may have
    // raced a deletion or key rotation while waiting for the writer.
    const subject = devices.find((device) => device.deviceId === deviceId);
    if (subject === undefined || subject.installPublicKey === null) return yield* Effect.fail(deviceNotFound());
    // Old writers know only gateway rows. If a rolling deployment creates a
    // duplicate key across the two inventories, never attribute it to either id.
    const keyCounts = new Map<string, number>();
    for (const device of devices) keyCounts.set(device.wgPublicKey, (keyCounts.get(device.wgPublicKey) ?? 0) + 1);
    if (keyCounts.get(subject.wgPublicKey) !== 1) return yield* Effect.fail(unavailable());
    const owner = actorOf(subject.createdBy);
    if (Option.isNone(owner) || !(yield* ownerStillValid(tenantId, owner.value, true))) return yield* Effect.fail(deviceNotFound());
    const incident = new Set(result.overlayRules.flatMap((rule) => rule.sourceDeviceId === deviceId ? [rule.destinationDeviceId] : rule.destinationDeviceId === deviceId ? [rule.sourceDeviceId] : []));
    const candidates = devices.filter((device) => incident.has(device.deviceId) && device.installPublicKey !== null && keyCounts.get(device.wgPublicKey) === 1);
    const owners = [...new Set(candidates.map((device) => device.createdBy))];
    const ownerValidity = new Map(yield* Effect.forEach(owners, (createdBy) => Effect.gen(function* () {
      if (createdBy === subject.createdBy) return [createdBy, true] as const;
      const actor = actorOf(createdBy);
      return [createdBy, Option.isSome(actor) && (yield* ownerStillValid(tenantId, actor.value, true))] as const;
    }), { concurrency: 8 }));
    const identities = candidates.flatMap((device) => ownerValidity.get(device.createdBy) === true && device.installPublicKey !== null
      ? [{ deviceId: device.deviceId, wgPublicKey: device.wgPublicKey, installPublicKey: device.installPublicKey }]
      : []);
    const projection = {
      deviceId: DeviceId_(deviceId), meshId: MeshId_(row.meshId),
      wgPublicKey: subject.wgPublicKey, installPublicKey: subject.installPublicKey,
      aclVersion: Option.match(acl, { onNone: () => 0, onSome: (version) => version.version }),
      peers: projectOverlayPeers(deviceId, identities, result.overlayRules).map((peer) => ({ ...peer, deviceId: DeviceId_(peer.deviceId) })),
      vms: projectVmPeers(deviceId, members, result.rules).map((peer) => ({ ...peer, id: VmId_(peer.id) })),
    };
    const policyDigest = yield* sha256Hex(`cmux-device-overlay-policy-v1\n${JSON.stringify(projection)}`);
    return new OverlayPolicy({ ...projection, policyDigest });
  }));

const deviceOverlayPolicyOf = (tenantId: Principal["tenantId"], deviceId: string, row: { readonly meshId: string }) =>
  overlayPolicyOf(tenantId, deviceId, row).pipe(Effect.map((policy) => new DeviceOverlayPolicy({ ...policy, tenantId })));

/** The config of the tunnel `row` (the tunnel's device) owns, read from the provider; `notFound` is the route's 404. */
const tunnelConfigOf = <C, T>(
  caller: Named<C, Principal>,
  tunnel: Named<T, TunnelId>,
  scope: KeyHasScope<C, "mesh:read"> | KeyHasScope<C, "mesh:join">,
  row: MeshDeviceRow,
  notFound: () => NotFound,
) =>
  Effect.gen(function* () {
    const upstream = yield* UpstreamMesh;
    const owns = yield* tenantOwnsTunnel(caller, tunnel).pipe(Effect.catchAll(dependencyDown("ownership.find")));
    if (owns === null) return yield* Effect.fail(notFound());
    const acts = yield* callerActsOnTunnel(caller, tunnel, owns, row).pipe(Effect.mapError(unavailable));
    if (acts === null) return yield* Effect.fail(notFound());
    const info = yield* upstream.getTunnel(tunnel, { owns, scope, acts }).pipe(Effect.mapError((error) => (error.status === 404 ? notFound() : unavailable(error))));
    return toTunnel(row, info);
  });

/** Registers `newPublicKey` (which the install key signed: `holds`) as the device's WireGuard key, through the provider. */
const rotateWith = <C, D>(
  caller: Named<C, Principal>,
  device: Named<D, DeviceId>,
  proofs: {
    readonly owns: TenantOwnsResource<C, D>;
    readonly scope: KeyHasScope<C, "mesh:join">;
    readonly acts: CallerActsOnDevice<C, D>;
    readonly holds: DeviceHoldsKey<C, D>;
  },
  row: MeshDeviceRow,
  newPublicKey: string,
) =>
  withMeshWriter(caller.value.tenantId, row.meshId, Effect.gen(function* () {
    const tenantId = caller.value.tenantId;
    const store = yield* MeshStore;
    const upstream = yield* UpstreamMesh;
    const devices = yield* store.listDevices(tenantId, row.meshId).pipe(Effect.catchAll(dependencyDown("mesh.listDevices")));
    const servers = yield* store.listOverlayServers(tenantId, row.meshId).pipe(Effect.catchAll(dependencyDown("overlay.list")));
    if (!devices.some((current) => current.deviceId === device.value)) return yield* Effect.fail(deviceNotFound());
    if ([...devices, ...servers].some((other) => other.wgPublicKey === newPublicKey)) {
      return yield* Effect.fail(new Conflict({ message: "A device of this mesh already has this public key" }));
    }
    const info = yield* upstream.rotateTunnelKey(device, proofs).pipe(Effect.mapError((error) => (error.status === 404 ? deviceNotFound() : unavailable(error))));
    const at = yield* now;
    const recorded = yield* store.updateDeviceKey(tenantId, device.value, newPublicKey, at).pipe(Effect.catchAll(dependencyDown("mesh.updateDeviceKey")));
    if (!recorded) {
      // The provider has the new key but the row could not take it (a concurrent enroll took the key): the operator reconciles.
      yield* logEvent("mesh_rotate_record_failed", { deviceId: device.value });
      return yield* Effect.fail(unavailable());
    }
    return toTunnel({ ...row, wgPublicKey: newPublicKey }, info);
  }));

interface EnrollPayload {
  readonly name: string;
  readonly wgPublicKey: string;
  readonly installPublicKey: string;
  readonly signedAt: number;
  readonly nonce: string;
  readonly signature: string;
}

/**
 * Checks the enroll's install-key signature (within its 120 s window) and claims the signed message. With an intent the
 * message is bound to it: the exact same message with the same intent is accepted again (a caller retrying the device's
 * signed body), never with another intent or none.
 */
const verifyEnroll = <C, M>(caller: Named<C, Principal>, mesh: Named<M, MeshId>, payload: EnrollPayload, intentId?: string) =>
  deviceHoldsKey(
    caller,
    mesh,
    { purpose: "enroll", wgPublicKey: payload.wgPublicKey, installPublicKey: payload.installPublicKey, name: payload.name, signedAt: payload.signedAt, nonce: payload.nonce },
    payload.signature,
    null,
    intentId === undefined ? undefined : { meshId: mesh.value, intentId },
  ).pipe(Effect.catchAll(dependencyDown("mesh.claimSignedRequest")));

/**
 * Creates the device the install key signed for, owned by `caller`: the
 * device budget, then the provider tunnel with exactly the signed key, then
 * the rows, then the ACL, then the config. Used by the credential route and by
 * the enrollment-code route (where the caller is the code's creator).
 *
 * With an intent, the create is one attempt (migration 0018): claimed before anything is sent, marked sent just
 * before the provider create, and resolved only once nothing it made can be live. A provider that refused the create
 * outright, or a tunnel delete that was confirmed, resolves it and gives the claim back; any other failure (a lost
 * reply, a timeout, a failed delete) keeps the claim and the attempt for reconciliation (`reconcileAttempt`).
 */
const createDevice = <C, M>(
  caller: Named<C, Principal>,
  mesh: Named<M, MeshId>,
  proofs: { readonly owns: TenantOwnsResource<C, M>; readonly scope: KeyHasScope<C, "mesh:join"> },
  payload: EnrollPayload,
  holds: DeviceHoldsKey<C, M>,
  intentId?: string,
) =>
  withMeshWriter(caller.value.tenantId, mesh.value, Effect.gen(function* () {
    const principal = caller.value;
    const store = yield* MeshStore;
    const ownership = yield* OwnershipStore;
    const upstream = yield* UpstreamMesh;
    const existing = yield* store.listDevices(principal.tenantId, mesh.value).pipe(Effect.catchAll(dependencyDown("mesh.listDevices")));
    const servers = yield* store.listOverlayServers(principal.tenantId, mesh.value).pipe(Effect.catchAll(dependencyDown("overlay.list")));
    if ([...existing, ...servers].some((device) => device.wgPublicKey === payload.wgPublicKey)) {
      return yield* Effect.fail(new Conflict({ message: "A device with this public key is already in the mesh" }));
    }
    const cidr = yield* store.cidrOf(principal.tenantId, mesh.value).pipe(Effect.catchAll(dependencyDown("mesh.cidrOf")));
    if (Option.isNone(cidr)) return yield* Effect.fail(unavailable());
    return yield* withSlot(tenantMayCreateDevice(caller, mesh), principal.tenantId, "device.perMesh", (mayCreate) =>
      Effect.uninterruptible(
        name(newDeviceId(), (device) =>
          Effect.gen(function* () {
            const tunnelId = newTunnelId();
            const key = intentId === undefined ? null : { tenantId: principal.tenantId, meshId: mesh.value, intentId, deviceId: device.value };
            // Once this attempt holds nothing live; only a resolved attempt's claim is given back (below).
            const resolve = Effect.gen(function* () {
              if (key !== null) yield* store.resolveAttempt(key, yield* now).pipe(Effect.ignore);
            });
            // An intent is claimed (and its attempt recorded) before anything is sent; its commit (below) is the device row's insert.
            if (key !== null) {
              const who = yield* intentCaller(principal);
              const claimed = yield* store
                .claimDeviceIntent(key.tenantId, key.meshId, key.intentId, { deviceId: device.value, tunnelId }, who, yield* now)
                .pipe(Effect.catchAll(dependencyDown("mesh.claimDeviceIntent")));
              if (!claimed) return yield* Effect.fail(yield* intentRefusal(key.tenantId, key.meshId, key.intentId, who));
              // Under the attempt's row lock: a revoke (or a reconcile) that resolved it first means it never sends.
              const sending = yield* store.markAttemptSent(key, yield* now).pipe(Effect.catchAll(dependencyDown("mesh.markAttemptSent")));
              if (!sending) {
                yield* store.resolveUnsentAttempt(key, yield* now).pipe(Effect.ignore);
                return yield* Effect.fail(yield* intentRefusal(key.tenantId, key.meshId, key.intentId, null));
              }
            }
            const created = yield* upstream
              .createTunnel(mesh, { owns: proofs.owns, scope: proofs.scope, mayCreate, holds }, {
                tenantId: principal.tenantId,
                deviceId: device.value,
                routes: [cidr.value],
              })
              .pipe(
                // Only a provider answer that proves nothing was made resolves the attempt. A device id (and so the
                // tunnel's slug) is fresh per attempt and sent once, so a 409 is a refusal, never "this slug exists".
                Effect.tapError((error) =>
                  definitelyNotCreated(error)
                    ? resolve
                    : providerAnswered(error) && key !== null
                      ? Effect.flatMap(now, (at) => store.recordAttemptAnswer(key, null, at).pipe(Effect.ignore))
                      : Effect.void,
                ),
                Effect.mapError((error) => (error.status === 409 ? new Conflict({ message: "The tunnel could not be created for this mesh" }) : unavailable(error))),
              );
            if (key !== null) yield* store.recordAttemptAnswer(key, created.upstreamId, yield* now).pipe(Effect.ignore);
            const createdAt = yield* now;
            const createdBy = actorRef(principal.actor);
            const row: MeshDeviceRow = {
              deviceId: device.value,
              meshId: mesh.value,
              tunnelId,
              name: payload.name,
              wgPublicKey: payload.wgPublicKey,
              installPublicKey: payload.installPublicKey,
              createdBy,
              createdAt,
            };
            // A service key (cx-b4h.13) reaches only rows carrying its required labels: record them on the device and its
            // tunnel so the key that enrolled the device can rotate it, read its tunnel and delete it.
            const base = { tenantId: principal.tenantId, upstreamId: created.upstreamId, createdBy, createdAt, labels: principal.requiredLabels ?? {} };
            // Deletes the tunnel. Only a confirmed delete marks the ownership rows deleted and resolves the attempt; a
            // failed one leaves the rows live and the attempt open, so a revoke (or a later enroll) deletes it.
            const undo = (event: string) =>
              Effect.gen(function* () {
                const at = yield* now;
                yield* store.markDeviceDeleted(principal.tenantId, device.value, at).pipe(Effect.ignore);
                const discarded = yield* Effect.either(upstream.discardCreatedTunnel(created));
                // Without an intent nothing tracks the tunnel after this (as before 0018), so its rows go either way.
                if (Either.isRight(discarded) || key === null) {
                  yield* ownership.markDeleted(principal.tenantId, "device", device.value, at).pipe(Effect.ignore);
                  yield* ownership.markDeleted(principal.tenantId, "tunnel", tunnelId, at).pipe(Effect.ignore);
                  yield* resolve;
                }
                if (Either.isLeft(discarded)) yield* logEvent(key === null ? "mesh_tunnel_discard_failed" : "mesh_device_intent_cleanup_pending", { deviceId: device.value });
                yield* logEvent(event, { deviceId: device.value });
              });
            yield* Effect.all([
              ownership.record({ ...base, kind: "tunnel", cmuxId: tunnelId, displayName: null }),
              ownership.record({ ...base, kind: "device", cmuxId: device.value, displayName: payload.name }),
              ...(key === null ? [store.recordDevice(principal.tenantId, row)] : []),
            ]).pipe(
              Effect.tapError(() => undo("mesh_device_record_failed")),
              Effect.mapError(unavailable),
            );
            if (key !== null) {
              // One statement inserts the device row only while the intent is unrevoked and still this attempt's. A
              // revoke that won the row lock leaves it uninserted: delete the tunnel, so nothing this create made stays live.
              const committed = yield* store.commitDeviceIntent(key.tenantId, key.intentId, row, yield* now).pipe(
                Effect.tapError(() => undo("mesh_device_record_failed")),
                Effect.mapError(unavailable),
              );
              if (!committed) {
                yield* undo("mesh_device_intent_refused");
                return yield* Effect.fail(yield* intentRefusal(key.tenantId, key.meshId, key.intentId, null));
              }
            }
            // ACL first, then config: the device's rules exist before it learns its endpoint.
            yield* reconcileCurrent(caller, mesh, proofs.owns).pipe(
              Effect.tapError(() => undo("mesh_device_reconcile_failed")),
            );
            return new DeviceEnrollment({ device: toDevice(row), tunnel: toTunnel(row, created.info) });
          }).pipe(
            Effect.ensuring(
              key0(intentId, principal.tenantId, mesh.value, device.value, (key) =>
                Effect.gen(function* () {
                  const store = yield* MeshStore;
                  // The attempt's create is over: a later enroll may reconcile it at once.
                  yield* store.finishAttempt(key, yield* now).pipe(Effect.ignore);
                }),
              ),
            ),
            // A failed create gives its claim back only when its attempt is resolved; otherwise the claim stays (the
            // intent reads as in progress) until a reconcile confirms its tunnel is gone. A committed device that had to
            // be removed again (a failed ACL apply) is uncommitted either way.
            Effect.tapError(() =>
              key0(intentId, principal.tenantId, mesh.value, device.value, (key) =>
                Effect.gen(function* () {
                  const store = yield* MeshStore;
                  const attempt = yield* store.findAttempt(key).pipe(Effect.orElseSucceed(() => Option.none()));
                  const done = Option.isSome(attempt) && attempt.value.resolvedAt !== null;
                  yield* (done ? store.releaseDeviceIntent(key) : store.uncommitDeviceIntent(key)).pipe(Effect.ignore);
                }),
              ),
            ),
          ),
        ),
      ),
    );
  }));

/** Runs `effect` with the attempt key of an intent create; nothing without an intent. */
const key0 = <R>(
  intentId: string | undefined,
  tenantId: Principal["tenantId"],
  meshId: string,
  deviceId: string,
  effect: (key: { readonly tenantId: Principal["tenantId"]; readonly meshId: string; readonly intentId: string; readonly deviceId: string }) => Effect.Effect<void, never, R>,
): Effect.Effect<void, never, R> => (intentId === undefined ? Effect.void : effect({ tenantId, meshId, intentId, deviceId }));

/**
 * Failures of `createTunnel` that prove it made nothing: its network read, which runs before the create is sent, or a
 * create the provider answered with a 4xx other than 408 (a timeout). A 5xx, a 408, a transport error, or anything
 * after the provider answered (a minted key, an unresolvable endpoint) may have left a tunnel.
 */
const definitelyNotCreated = (error: { readonly operation: string; readonly status: number | null }) =>
  error.operation === "getNetwork" ||
  (error.operation === "createTunnel" && error.status !== null && error.status >= 400 && error.status < 500 && error.status !== 408);

/**
 * Failures of `createTunnel` after the provider itself answered its create (its own error status, or a reply that
 * minted a key or named an unresolvable endpoint): the request was processed, so a tunnel the provider does not have at
 * its slug afterwards will not appear. A timeout, a lost connection or a gateway status (408, 502, 503, 504) is no
 * answer: the request may still be processed after the Worker gave up on it.
 */
const providerAnswered = (error: { readonly operation: string; readonly status: number | null }) =>
  (error.operation === "createTunnel" && error.status !== null && ![408, 502, 503, 504].includes(error.status)) ||
  error.operation === "createTunnel.mintedKey" ||
  // The endpoint lookup runs after the provider answered the create with a tunnel (its rollback delete is
  // createTunnel.resolve, which never propagates): the create was processed, so nothing more can land.
  error.operation === "resolveEndpoint" ||
  error.operation === "createTunnel.resolve";

/** The caller as the intent authorization predicate (`authorizes`, migration 0018) sees it. */
const intentCaller = (principal: Principal) =>
  Effect.map(isTenantAdmin(principal).pipe(Effect.mapError(unavailable)), (admin): IntentCaller => ({
    ref: actorRef(principal.actor),
    labels: principal.requiredLabels ?? {},
    admin,
    allowlist: principal.resourceAllowlist === null ? null : [...principal.resourceAllowlist],
  }));

/**
 * Why an intent could not be claimed, reconciled or committed: a caller the shared predicate refuses (404, as a revoke
 * answers it, checked first so it never learns the intent's state), its tombstone (409 with its code), or another
 * create holding it (409, retry). `caller` is null only where the caller already holds the intent's claim.
 */
const intentRefusal = (tenantId: Principal["tenantId"], meshId: string, intentId: string, caller: IntentCaller | null) =>
  Effect.gen(function* () {
    const store = yield* MeshStore;
    const row = yield* store.findDeviceIntent(tenantId, meshId, intentId).pipe(Effect.catchAll(dependencyDown("mesh.findDeviceIntent")));
    const at = yield* now;
    // The predicate before the state: a caller it refuses never learns the intent is revoked.
    if (caller !== null && Option.isSome(row) && !authorizes(row.value, caller)) return intentNotFound();
    if (intentState(row, at) === "revoked") return intentRevoked();
    // A reconcile holds the intent: no claim is taken until it ends (its lease bounds the wait).
    if (Option.isSome(row) && reconcileLive(row.value, at)) return intentReconciling();
    return intentInProgress();
  });

/** What reconciling one attempt found: nothing of it live (and whether this call deleted a tunnel), or not yet known. */
type AttemptOutcome = { readonly _tag: "resolved"; readonly deleted: boolean } | { readonly _tag: "pending" };

/** The reconcile lost its lease (it lapsed and another reconcile took the row over): stop, write nothing more, retry. */
const reconcileLost = () => new ServiceUnavailable({ message: "Another reconcile of this intentId took over; retry" });

/**
 * Settles one attempt the reconcile holding `token` fenced (its intent's claim ended, or tombstoned), so the attempt
 * can neither send nor commit any more. Each step first renews the lease, and every write carries the token and the
 * fence, so a reconcile whose lease lapsed writes nothing. One that never sent is resolved under its row lock. One that
 * sent is looked up at the provider by the slug its create used: a tunnel found there is deleted (a failed delete is a
 * 503), and none found resolves it only when the provider answered its create or `INTENT_SEND_GRACE_MS` passed since
 * it sent; before that it stays pending. Past the grace this is when the revoke may answer, not proof that nothing will
 * land: a tunnel that lands later is the tunnel orphan sweep's (src/upstream/orphan-sweep.ts), and a resolved attempt
 * never commits. Only this attempt's own ownership rows are marked deleted, and a revoked intent's commit of the
 * device is released.
 */
const reconcileAttempt = <C, M>(
  caller: Named<C, Principal>,
  mesh: Named<M, MeshId>,
  proofs: { readonly owns: TenantOwnsResource<C, M>; readonly scope: KeyHasScope<C, "mesh:join"> },
  attempt: IntentAttemptRow,
  token: string,
): Effect.Effect<AttemptOutcome, ServiceUnavailable, MeshStore | OwnershipStore | UpstreamMesh> =>
  Effect.gen(function* () {
    const store = yield* MeshStore;
    const tenantId = caller.value.tenantId;
    const key = { tenantId, meshId: attempt.meshId, intentId: attempt.intentId, deviceId: attempt.deviceId };
    const renew = Effect.gen(function* () {
      const held = yield* store.renewReconcile(tenantId, attempt.meshId, attempt.intentId, token, yield* now).pipe(Effect.catchAll(dependencyDown("mesh.renewReconcile")));
      if (!held) return yield* Effect.fail(reconcileLost());
    });
    yield* renew;
    // Read again: another reconcile may have settled it since it was fenced (nothing more to do then).
    const latest = yield* store.findAttempt(key).pipe(Effect.catchAll(dependencyDown("mesh.findAttempt")));
    if (Option.isNone(latest) || latest.value.resolvedAt !== null) return { _tag: "resolved", deleted: false } as const;
    let current = latest.value;
    if (current.sentAt === null) {
      if (yield* store.resolveFencedAttempt(key, token, true, yield* now).pipe(Effect.catchAll(dependencyDown("mesh.resolveFencedAttempt")))) {
        return { _tag: "resolved", deleted: false } as const;
      }
      // It sent (or was resolved, or the lease lapsed) between the read and the write.
      yield* renew;
      const again = yield* store.findAttempt(key).pipe(Effect.catchAll(dependencyDown("mesh.findAttempt")));
      if (Option.isNone(again) || again.value.resolvedAt !== null) return { _tag: "resolved", deleted: false } as const;
      current = again.value;
    }
    const parsed = parseDeviceId(current.deviceId);
    if (Option.isNone(parsed)) return yield* Effect.fail(unavailable());
    const upstream = yield* UpstreamMesh;
    const found = yield* name(parsed.value, (device) =>
      upstream.findDeviceTunnel(mesh, device, proofs, { tenantId }).pipe(Effect.mapError(unavailable)),
    );
    let deleted = false;
    if (Option.isSome(found)) {
      yield* renew;
      yield* upstream.discardCreatedTunnel(found.value).pipe(Effect.mapError(unavailable));
      deleted = true;
    } else if (!absenceIsFinal(current, yield* now)) {
      return { _tag: "pending" } as const;
    }
    yield* renew;
    const at = yield* now;
    const ownership = yield* OwnershipStore;
    yield* Effect.all([
      ownership.markDeleted(tenantId, "device", current.deviceId, at),
      ownership.markDeleted(tenantId, "tunnel", current.tunnelId, at),
      store.markDeviceDeleted(tenantId, current.deviceId, at),
    ]).pipe(Effect.catchAll(dependencyDown("mesh.resolveAttempt")));
    // The device is hidden and its tunnel gone: a revoked intent's commit of it is released here too. A device delete
    // whose release failed after it hid the device leaves the attempt open and the intent committed, and this is the
    // retry that ends both (the release resolves the device's attempts in the same statement).
    yield* store.releaseCommitOfDevice(tenantId, current.deviceId, at).pipe(Effect.catchAll(dependencyDown("mesh.releaseCommitOfDevice")));
    const resolved = yield* store.resolveFencedAttempt(key, token, false, at).pipe(Effect.catchAll(dependencyDown("mesh.resolveFencedAttempt")));
    if (!resolved) {
      const settled = yield* store.findAttempt(key).pipe(Effect.catchAll(dependencyDown("mesh.findAttempt")));
      if (Option.isNone(settled) || settled.value.resolvedAt === null) return yield* Effect.fail(reconcileLost());
    }
    yield* logEvent("mesh_device_intent_attempt_resolved", { deviceId: current.deviceId, deleted: String(deleted) });
    return { _tag: "resolved", deleted } as const;
  });

/**
 * Before an enroll (whose signature already verified) claims an intent, it settles the intent's earlier attempts. The
 * transition is one compare-and-set (`beginReconcile`), under the same authorization predicate a revoke uses: it ends a
 * claim only on an uncommitted intent, only when that claim's create finished or is older than the stale window, and
 * only for the claimant or a tenant admin carrying its labels and allowed its devices. Cleanup runs only after it.
 * A committed intent (also one that committed between this enroll's first read and the compare-and-set) takes the
 * replay path. Anything still possibly live refuses the enroll (409, retry); a caller the predicate refuses gets 404.
 */
const reconcileBeforeClaim = <C, M>(
  caller: Named<C, Principal>,
  mesh: Named<M, MeshId>,
  proofs: { readonly owns: TenantOwnsResource<C, M>; readonly scope: KeyHasScope<C, "mesh:join"> },
  intentId: string,
) =>
  Effect.gen(function* () {
    const store = yield* MeshStore;
    const tenantId = caller.value.tenantId;
    const who = yield* intentCaller(caller.value);
    const intent = yield* store.findDeviceIntent(tenantId, mesh.value, intentId).pipe(Effect.catchAll(dependencyDown("mesh.findDeviceIntent")));
    if (Option.isNone(intent)) return { _tag: "claim" } as const;
    const before = yield* store.listOpenAttempts(tenantId, mesh.value, intentId).pipe(Effect.catchAll(dependencyDown("mesh.listOpenAttempts")));
    // Nothing to settle: the claim's own write applies the predicate.
    if (intent.value.deviceId === null && before.length === 0) return { _tag: "claim" } as const;
    // Reconciling is a claim: the token and the fence go onto the row in the same write that ends the old claim.
    const token = crypto.randomUUID();
    const ended = yield* store
      .beginReconcile(tenantId, mesh.value, intentId, who, { token, mode: "enroll" }, yield* now)
      .pipe(Effect.catchAll(dependencyDown("mesh.beginReconcile")));
    if (Option.isNone(ended)) {
      const again = yield* store.findDeviceIntent(tenantId, mesh.value, intentId).pipe(Effect.catchAll(dependencyDown("mesh.findDeviceIntent")));
      if (Option.isSome(again) && again.value.committedAt !== null && again.value.revokedAt === null && again.value.deviceId !== null) {
        return { _tag: "replay", deviceId: again.value.deviceId } as const;
      }
      return yield* Effect.fail(yield* intentRefusal(tenantId, mesh.value, intentId, who));
    }
    // Only the attempts the compare-and-set fenced, read in its own statement: none of them can still commit, none unsent
    // can still send, and no claim is taken while the token's lease runs. The token is cleared however this ends.
    return yield* Effect.gen(function* () {
      for (const attempt of ended.value.fenced) {
        const outcome = yield* reconcileAttempt(caller, mesh, proofs, attempt, token);
        if (outcome._tag === "pending") return yield* Effect.fail(intentInProgress());
      }
      return { _tag: "claim" } as const;
    }).pipe(Effect.ensuring(store.endReconcile(tenantId, mesh.value, intentId, token).pipe(Effect.ignore)));
  });

/**
 * Deletes the live device a committed intent made, under the device delete rules; false (nothing done) when its device
 * row is gone already, so its attempt is reconciled at the provider instead.
 */
const closeCommittedDevice = <C>(caller: Named<C, Principal>, scope: KeyHasScope<C, "mesh:join">, deviceId: string) =>
  Effect.gen(function* () {
    const parsed = parseDeviceId(deviceId);
    if (Option.isNone(parsed)) return false;
    return yield* name(parsed.value, (device) =>
      Effect.gen(function* () {
        const store = yield* MeshStore;
        const row = yield* store.getDevice(caller.value.tenantId, device.value).pipe(Effect.catchAll(dependencyDown("mesh.getDevice")));
        if (Option.isNone(row)) return false;
        const owns = yield* tenantOwnsDevice(caller, device).pipe(Effect.catchAll(dependencyDown("ownership.find")));
        if (owns === null) return yield* Effect.fail(intentNotFound());
        const acts = yield* callerActsOnDevice(caller, device, owns, row.value).pipe(Effect.mapError(unavailable));
        if (acts === null) return yield* Effect.fail(intentNotFound());
        yield* closeDevice(caller, device, { owns, scope, acts }, row.value);
        return true;
      }),
    );
  });

/** Enrolls a device into `mesh` for `caller` (the credential route): the signature, then `createDevice`. */
const enrollInto = <C, M>(
  caller: Named<C, Principal>,
  mesh: Named<M, MeshId>,
  proofs: { readonly owns: TenantOwnsResource<C, M>; readonly scope: KeyHasScope<C, "mesh:join"> },
  payload: EnrollPayload & { readonly intentId?: string | undefined },
) =>
  Effect.gen(function* () {
    const intentId = payload.intentId;
    let revoked = false;
    if (intentId !== undefined) {
      const store = yield* MeshStore;
      const found = yield* store.findDeviceIntent(caller.value.tenantId, mesh.value, intentId).pipe(Effect.catchAll(dependencyDown("mesh.findDeviceIntent")));
      // The shared authorization predicate first: a caller it refuses gets the answer of an intent that does not exist,
      // whatever the intent's state, so another member never learns that an intent exists, is committed or is revoked.
      if (Option.isSome(found) && !authorizes(found.value, yield* intentCaller(caller.value))) return yield* Effect.fail(intentNotFound());
      const state = intentState(found, yield* now);
      // A repeat of a committed intent answers its device before the signature: it sends the same signed body, whose
      // nonce the first try already claimed, possibly more than 120 s ago. It creates nothing, and answers only under
      // the device read rules and for the same keys.
      if (state === "committed" && Option.isSome(found) && found.value.deviceId !== null) {
        return yield* replayIntent(caller, proofs.scope, found.value.deviceId, payload);
      }
      revoked = state === "revoked";
    }
    // The signature before anything that changes an intent or tells its tombstone: an enroll that may not create a
    // device settles nothing, and a forged one learns nothing (403). A resend of the same signed body with the same
    // intent passes; whether it may create anything is then decided by the intent's compare-and-set and claim (an
    // earlier attempt must be resolved first).
    const held = yield* verifyEnroll(caller, mesh, payload, intentId);
    if (held._tag !== "held") return yield* Effect.fail(signatureRefused(held._tag));
    // Only now, to the intent's authorized and signed caller: the tombstone (409 mesh.device.intent_revoked).
    if (revoked) return yield* Effect.fail(intentRevoked());
    if (intentId !== undefined) {
      // A claim still held, or open attempts of earlier creates: reconcile them, or refuse while any may be live.
      const next = yield* reconcileBeforeClaim(caller, mesh, proofs, intentId);
      if (next._tag === "replay") return yield* replayIntent(caller, proofs.scope, next.deviceId, payload);
    }
    return yield* createDevice(caller, mesh, proofs, payload, held.proof, intentId);
  });

/**
 * A repeat of a committed intent answers the device it made, under the device read rules (labels, and only its
 * enrolling principal or a tenant admin), and only for the same keys. A device deleted since then refuses.
 */
const replayIntent = <C>(caller: Named<C, Principal>, scope: KeyHasScope<C, "mesh:join">, deviceId: string, payload: EnrollPayload) =>
  Effect.gen(function* () {
    const parsedDevice = parseDeviceId(deviceId);
    if (Option.isNone(parsedDevice)) return yield* Effect.fail(intentRevoked());
    return yield* name(parsedDevice.value, (device) =>
      Effect.gen(function* () {
        const store = yield* MeshStore;
        const row = yield* store.getDevice(caller.value.tenantId, device.value).pipe(Effect.catchAll(dependencyDown("mesh.getDevice")));
        if (Option.isNone(row)) return yield* Effect.fail(intentRevoked());
        const owns = yield* tenantOwnsDevice(caller, device).pipe(Effect.catchAll(dependencyDown("ownership.find")));
        if (owns === null) return yield* Effect.fail(intentNotFound());
        const acts = yield* callerActsOnDevice(caller, device, owns, row.value).pipe(Effect.mapError(unavailable));
        if (acts === null) return yield* Effect.fail(intentNotFound());
        if (row.value.wgPublicKey !== payload.wgPublicKey || row.value.installPublicKey !== payload.installPublicKey) {
          return yield* Effect.fail(new Conflict({ message: "This intentId already enrolled a device with other keys" }));
        }
        const parsedTunnel = parseTunnelId(row.value.tunnelId);
        if (Option.isNone(parsedTunnel)) return yield* Effect.fail(unavailable());
        const tunnel = yield* name(parsedTunnel.value, (named) => tunnelConfigOf(caller, named, scope, row.value, tunnelNotFound));
        return new DeviceEnrollment({ device: toDevice(row.value), tunnel });
      }),
    );
  });

/**
 * The unauthenticated enrollment-code route (M2, M3). The code is the
 * credential: found by its SHA-256 for this mesh, unused and unexpired, in a
 * tenant with the experiment on, made by a principal that can still act (a
 * team member, or an API key that was not revoked). The enroll then runs as
 * the code's creator with only `mesh:join` and `mesh:read`, so the device
 * belongs to the creator.
 *
 * Burn and restore (M3): any authentication failure burns the code (another
 * mesh's path, a creator that can no longer act, a forged or stale signature,
 * a replayed request), the brute-force guard. A valid request then claims the
 * code before the device budget and the provider tunnel; if either (or
 * anything after them) fails, the claim is given back, so the user keeps a
 * usable code. A transient store error before the code is checked leaves it
 * as it was.
 */
export const meshEnrollHandlers = HttpApiBuilder.group(CmuxVmApi, "meshEnroll", (handlers) =>
  handlers.handle("codeEnrollDevice", ({ path, payload }) =>
    Effect.gen(function* () {
      const config = yield* MeshConfig;
      if (!config.experiment) return yield* Effect.fail(experimentOff());
      const store = yield* MeshStore;
      const codeSha256 = yield* sha256Hex(payload.code);
      const burn = Effect.flatMap(now, (at) => store.burnEnrollmentCode(codeSha256, at)).pipe(Effect.catchAll(dependencyDown("mesh.burnEnrollmentCode")));
      const refuse = <E>(error: E) => Effect.zipRight(burn, Effect.fail(error));
      const parsed = parseMeshId(path.meshId);
      if (Option.isNone(parsed)) return yield* refuse(experimentOff());
      const found = yield* store.findEnrollmentCode(codeSha256, parsed.value, yield* now).pipe(Effect.catchAll(dependencyDown("mesh.findEnrollmentCode")));
      // Not this mesh's live code: a code of another mesh presented here is burned (burning an unknown hash does nothing).
      if (Option.isNone(found)) return yield* refuse(experimentOff());
      if (!(yield* meshEnabledFor(found.value.tenantId, found.value.createdBy))) return yield* Effect.fail(experimentOff());
      const code = found.value;
      const actor = actorOf(code.createdBy);
      if (Option.isNone(actor)) return yield* refuse(experimentOff());
      const creator = actor.value;
      if (!(yield* ownerStillValid(code.tenantId, creator))) return yield* refuse(experimentOff());
      const principal: Principal = {
        tenantId: code.tenantId,
        actor: creator,
        scopes: new Set<Scope>(["mesh:join", "mesh:read"]),
        resourceAllowlist: null,
        credentialExpiresAt: code.expiresAt,
      };
      return yield* name(principal, (caller) =>
        Effect.gen(function* () {
          const scope = keyHasScope(caller, "mesh:join");
          if (scope === null) return yield* Effect.fail(missingScope("mesh:join"));
          yield* rateLimit(principal, "mesh");
          return yield* name(parsed.value, (mesh) =>
            audited(
              "device.create",
              mesh.value,
              Effect.gen(function* () {
                const owns = yield* tenantOwnsMesh(caller, mesh).pipe(Effect.catchAll(dependencyDown("ownership.find")));
                if (owns === null) return yield* refuse(meshNotFound());
                const held = yield* verifyEnroll(caller, mesh, payload);
                if (held._tag !== "held") return yield* refuse(signatureRefused(held._tag));
                const usedAt = yield* now;
                const used = yield* store.consumeEnrollmentCode(codeSha256, mesh.value, usedAt).pipe(Effect.catchAll(dependencyDown("mesh.consumeEnrollmentCode")));
                if (!used) return yield* Effect.fail(experimentOff());
                const restore = store.restoreEnrollmentCode(codeSha256, usedAt).pipe(
                  Effect.catchAll(() => logEvent("mesh_enrollment_code_restore_failed", { meshId: mesh.value })),
                );
                const enrollment = yield* createDevice(caller, mesh, { owns, scope }, payload, held.proof).pipe(Effect.onError(() => restore));
                yield* store.recordEnrollmentCodeDevice(codeSha256, enrollment.device.id).pipe(Effect.ignore);
                return enrollment;
              }),
              (enrollment) => enrollment.device.id,
            ),
          );
        }),
      ).pipe(Effect.provideService(CurrentPrincipal, principal));
    }),
  ),
);

export const meshHandlers = HttpApiBuilder.group(CmuxVmApi, "mesh", (handlers) =>
  handlers
    .handle("createMeshIntent", ({ payload, headers }) =>
      withMeshCaller("mesh:write", "mesh", (caller, scope) => audited("mesh.create", null, Effect.gen(function* () {
        yield* requireAdmin(caller.value, "mesh:write");
        return yield* createMeshWithKey(caller, scope, headers["idempotency-key"], payload);
      }), (mesh) => mesh.id)),
    )
    .handle("createMesh", ({ payload, headers }) =>
      withMeshCaller("mesh:write", "mesh", (caller, scope) =>
        audited(
          "mesh.create",
          null,
          Effect.gen(function* () {
            const principal = caller.value;
            yield* requireAdmin(principal, "mesh:write");
            if (headers["idempotency-key"] !== undefined) return yield* createMeshWithKey(caller, scope, headers["idempotency-key"], payload);
            if (principal.resourceAllowlist !== null || !carriesRequiredLabels(principal, {})) return yield* Effect.fail(new Forbidden({ message: "This credential cannot create this mesh" }));
            const store = yield* MeshStore;
            const ownership = yield* OwnershipStore;
            const upstream = yield* UpstreamMesh;
            return yield* withSlot(tenantMayCreateMesh(caller), principal.tenantId, "mesh.perTenant", (mayCreate) =>
              Effect.uninterruptible(
                name(newMeshId(), (mesh) =>
                  Effect.gen(function* () {
                    let cidr: string | null = null;
                    for (let attempt = 0; attempt < 8 && cidr === null; attempt++) {
                      const slot = Math.floor(Math.random() * MESH_SLOTS);
                      const candidate = slotCidr(slot);
                      const claimed = yield* store.claimSlot(principal.tenantId, mesh.value, slot, candidate).pipe(Effect.catchAll(dependencyDown("mesh.claimSlot")));
                      if (claimed) cidr = candidate;
                    }
                    if (cidr === null) return yield* Effect.fail(unavailable());
                    const claimedCidr = cidr;
                    const releaseSlot = store.releaseSlot(principal.tenantId, mesh.value).pipe(Effect.ignore);
                    const created = yield* upstream
                      .createNetwork(mesh, { scope, mayCreate }, { tenantId: principal.tenantId, cidr: claimedCidr })
                      .pipe(Effect.tapError(() => releaseSlot), Effect.mapError(unavailable));
                    const createdAt = yield* now;
                    yield* ownership
                      .record({
                        tenantId: principal.tenantId,
                        kind: "mesh",
                        cmuxId: mesh.value,
                        upstreamId: created.upstreamId,
                        createdBy: actorRef(principal.actor),
                        createdAt,
                        displayName: payload.displayName ?? null,
                        labels: {},
                      })
                      .pipe(
                        Effect.tapError(() =>
                          upstream.discardCreatedNetwork(created).pipe(
                            Effect.catchAll(() => logEvent("mesh_network_discard_failed", { meshId: mesh.value })),
                            Effect.zipRight(releaseSlot),
                          ),
                        ),
                        Effect.mapError(unavailable),
                      );
                    return toMesh(mesh.value, payload.displayName ?? null, claimedCidr, createdAt);
                  }),
                ),
              ),
            );
          }),
          (mesh) => mesh.id,
        ),
      ),
    )
    .handle("listMeshes", () =>
      withMeshCaller("mesh:read", "read", (caller) =>
        Effect.gen(function* () {
          const principal = caller.value;
          const ownership = yield* OwnershipStore;
          const store = yield* MeshStore;
          const rows = yield* ownership
            .listPage(principal.tenantId, "mesh", { limit: 100, after: null, only: principal.resourceAllowlist, labels: principal.requiredLabels ?? null })
            .pipe(Effect.catchAll(dependencyDown("ownership.list")));
          const items = yield* Effect.forEach(rows, (row) =>
            Effect.map(store.cidrOf(principal.tenantId, row.cmuxId).pipe(Effect.catchAll(dependencyDown("mesh.cidrOf"))), (cidr) =>
              toMesh(row.cmuxId, row.displayName, Option.getOrElse(cidr, () => ""), row.createdAt),
            ),
          );
          return new MeshList({ items });
        }),
      ),
    )
    .handle("getMesh", ({ path }) =>
      withOwnedMesh(path.meshId, "mesh:read", "read", (caller, mesh, proofs) =>
        Effect.gen(function* () {
          const ownership = yield* OwnershipStore;
          const store = yield* MeshStore;
          const row = yield* ownership.find(caller.value.tenantId, "mesh", mesh.value).pipe(Effect.catchAll(dependencyDown("ownership.find")));
          if (Option.isNone(row)) return yield* Effect.fail(meshNotFound());
          const cidr = yield* store.cidrOf(caller.value.tenantId, mesh.value).pipe(Effect.catchAll(dependencyDown("mesh.cidrOf")));
          return toMesh(mesh.value, proofs.owns.displayName, Option.getOrElse(cidr, () => ""), row.value.createdAt);
        }),
      ),
    )
    .handle("deleteMesh", ({ path }) =>
      withOwnedMesh(path.meshId, "mesh:write", "mesh", (caller, mesh, proofs) =>
        audited(
          "mesh.delete",
          mesh.value,
          withMeshWriter(caller.value.tenantId, mesh.value, Effect.gen(function* () {
            const principal = caller.value;
            yield* requireAdmin(principal, "mesh:write");
            const store = yield* MeshStore;
            const upstream = yield* UpstreamMesh;
            const devices = yield* store.listDevices(principal.tenantId, mesh.value).pipe(Effect.catchAll(dependencyDown("mesh.listDevices")));
            const members = yield* store.listMembers(principal.tenantId, mesh.value).pipe(Effect.catchAll(dependencyDown("mesh.listMembers")));
            const servers = yield* store.listOverlayServers(principal.tenantId, mesh.value).pipe(Effect.catchAll(dependencyDown("overlay.list")));
            if (devices.length > 0 || members.length > 0 || servers.length > 0) {
              return yield* Effect.fail(new Conflict({ message: "Remove the mesh's devices and VMs first" }));
            }
            const creationKey = proofs.owns.labels[MESH_CREATION_LABEL];
            const limits = yield* TenantLimits;
            const fence = (op: "cancel" | "cancelled") => creationKey === undefined ? Effect.void :
              limits.meshCreation(principal.tenantId, { op, key: creationKey, meshId: mesh.value }).pipe(
                Effect.mapError(unavailable), Effect.flatMap((result) => result.state === "record" ? Effect.void : Effect.fail(unavailable())),
              );
            yield* fence("cancel");
            yield* upstream.deleteNetwork(mesh, proofs).pipe(
              Effect.catchIf((error) => error.status === 404, () => Effect.void),
              Effect.mapError((error) => (error.status === 409 ? new Conflict({ message: "The mesh still has members; retry shortly" }) : unavailable(error))),
            );
            const at = yield* now;
            yield* (yield* OwnershipStore).markDeleted(principal.tenantId, "mesh", mesh.value, at).pipe(Effect.catchAll(dependencyDown("ownership.delete")));
            yield* store.releaseSlot(principal.tenantId, mesh.value).pipe(Effect.catchAll(dependencyDown("mesh.releaseSlot")));
            yield* fence("cancelled");
          })),
        ),
      ),
    )
    .handle("enrollDevice", ({ path, payload }) =>
      withOwnedMesh(path.meshId, "mesh:join", "mesh", (caller, mesh, proofs) =>
        audited(
          "device.create",
          mesh.value,
          enrollInto(caller, mesh, proofs, payload),
          (enrollment) => enrollment.device.id,
        ),
      ),
    )
    .handle("createEnrollmentCode", ({ path }) =>
      withOwnedMesh(path.meshId, "mesh:join", "mesh", (caller, mesh) =>
        audited(
          "enrollment_code.create",
          mesh.value,
          Effect.gen(function* () {
            const principal = caller.value;
            // A redeemed code runs as its creator without the creator's required labels (codeEnrollDevice rebuilds the
            // principal from created_by alone), so a labelled key (service or agent) never makes one: fail closed.
            if (principal.requiredLabels !== undefined) {
              return yield* Effect.fail(new Forbidden({ message: "A credential confined to labels cannot create enrollment codes" }));
            }
            const store = yield* MeshStore;
            const config = yield* MeshConfig;
            const started = yield* Clock.currentTimeMillis;
            const recent = yield* store
              .enrollmentCodesSince(principal.tenantId, mesh.value, new Date(started - 3_600_000))
              .pipe(Effect.catchAll(dependencyDown("mesh.enrollmentCodesSince")));
            if (recent.length >= config.budgets.enrollmentCodesPerHour) {
              const oldest = recent.reduce((min, at) => (at < min ? at : min), recent[0] ?? new Date(started));
              return yield* Effect.fail(
                new QuotaExceeded({
                  message: `This mesh made ${recent.length} enrollment codes in the last hour; the limit is ${config.budgets.enrollmentCodesPerHour}`,
                  retryAfterSeconds: Math.max(1, Math.ceil((oldest.getTime() + 3_600_000 - started) / 1000)),
                  budget: "enrollmentCode.perMeshPerHour",
                }),
              );
            }
            // 128 random bits; only the SHA-256 is stored, the code is shown once.
            const code = `mec_${randomIdBody()}`;
            const createdAt = new Date(started);
            const expiresAt = new Date(started + ENROLLMENT_CODE_TTL_MS);
            yield* store
              .insertEnrollmentCode({
                codeSha256: yield* sha256Hex(code),
                tenantId: principal.tenantId,
                meshId: mesh.value,
                createdBy: actorRef(principal.actor),
                createdAt,
                expiresAt,
              })
              .pipe(Effect.catchAll(dependencyDown("mesh.insertEnrollmentCode")));
            return new EnrollmentCode({ code, meshId: MeshId_(mesh.value), expiresAt: expiresAt.toISOString() });
          }),
        ),
      ),
    )
    .handle("rotateDeviceKey", ({ path, payload }) =>
      withOwnedDevice(path.deviceId, "mesh:join", "mesh", (caller, device, proofs, row) =>
        audited(
          "device.rotate_key",
          device.value,
          Effect.gen(function* () {
            if (row.installPublicKey === null) {
              return yield* Effect.fail(new Conflict({ message: "This device was enrolled without an install key; enroll it again to rotate its key" }));
            }
            const held = yield* deviceHoldsKey(
              caller,
              device,
              { purpose: "rotate-key", wgPublicKey: payload.newPublicKey, installPublicKey: row.installPublicKey, name: "", signedAt: payload.signedAt, nonce: payload.nonce },
              payload.signature,
              row.installPublicKey,
            ).pipe(Effect.catchAll(dependencyDown("mesh.claimSignedRequest")));
            if (held._tag !== "held") return yield* Effect.fail(signatureRefused(held._tag));
            return yield* rotateWith(caller, device, { ...proofs, holds: held.proof }, row, payload.newPublicKey);
          }),
        ),
      ),
    )
    .handle("listDevices", ({ path }) =>
      withOwnedMesh(path.meshId, "mesh:read", "read", (caller, mesh) =>
        Effect.gen(function* () {
          const store = yield* MeshStore;
          const rows = yield* store.listDevices(caller.value.tenantId, mesh.value).pipe(Effect.catchAll(dependencyDown("mesh.listDevices")));
          // A tenant admin sees every device; any other principal only the devices it enrolled (cx-0op.4).
          const own = rows.filter((row) => enrolledBy(caller.value, row));
          const all = own.length === rows.length || (yield* isTenantAdmin(caller.value).pipe(Effect.mapError(unavailable)));
          return new DeviceList({ items: (all ? rows : own).map(toDevice) });
        }),
      ),
    )
    .handle("getDevice", ({ path }) => withOwnedDevice(path.deviceId, "mesh:read", "read", (_caller, _device, _proofs, row) => Effect.succeed(toDevice(row))))
    .handle("revokeDeviceIntent", ({ path }) =>
      withOwnedMesh(path.meshId, "mesh:join", "mesh", (caller, mesh, proofs) =>
        audited(
          "device_intent.revoke",
          mesh.value,
          Effect.gen(function* () {
            const principal = caller.value;
            const intentId = Schema.decodeUnknownOption(DeviceIntentId)(path.intentId);
            if (Option.isNone(intentId)) return yield* Effect.fail(intentNotFound());
            const store = yield* MeshStore;
            const at = yield* now;
            const who = yield* intentCaller(principal);
            // The device delete rules are part of the tombstone's own write, before anything else is answered: it changes
            // the row only for its claimant or a tenant admin, carrying the row's labels, and for a key confined to
            // resources only when every attempt's device is in its allowlist. Anyone else gets 404 and writes nothing,
            // also when a claim lands between this caller's check and its write. An unused intent is tombstoned with
            // this caller as its owner.
            const revoked = yield* store
              .revokeDeviceIntent(principal.tenantId, mesh.value, intentId.value, who, at)
              .pipe(Effect.catchAll(dependencyDown("mesh.revokeDeviceIntent")));
            if (Option.isNone(revoked)) return yield* Effect.fail(intentNotFound());
            // The tombstone ends every claim: no attempt of this intent can commit, and none that has not sent can send.
            // Settling them is a reconcile like an enroll's: the token and fence go onto the row first (a reconcile already
            // holding it answers 503, retry), and only the fenced attempts are settled. The answer is a final 200 only
            // when none of them can still be live.
            const token = crypto.randomUUID();
            const fencing = yield* store
              .beginReconcile(principal.tenantId, mesh.value, intentId.value, who, { token, mode: "revoke" }, yield* now)
              .pipe(Effect.catchAll(dependencyDown("mesh.beginReconcile")));
            if (Option.isNone(fencing)) return yield* Effect.fail(intentReconciling());
            const { deleted, pending } = yield* Effect.gen(function* () {
              let deleted = false;
              let pending = false;
              for (const attempt of fencing.value.fenced) {
                const committed = revoked.value.committedAt !== null && revoked.value.deviceId === attempt.deviceId;
                if (committed) {
                  // A create that committed before the tombstone made a device: delete it like DELETE /v1/devices does
                  // (which resolves its attempt once the delete is confirmed; a failed tunnel delete answers 503).
                  const held = yield* store.renewReconcile(principal.tenantId, mesh.value, intentId.value, token, yield* now).pipe(Effect.catchAll(dependencyDown("mesh.renewReconcile")));
                  if (!held) return yield* Effect.fail(reconcileLost());
                  if (yield* closeCommittedDevice(caller, proofs.scope, attempt.deviceId)) {
                    deleted = true;
                    continue;
                  }
                }
                const outcome = yield* reconcileAttempt(caller, mesh, proofs, attempt, token);
                if (outcome._tag === "pending") pending = true;
                else deleted ||= outcome.deleted;
              }
              return { deleted, pending };
            }).pipe(Effect.ensuring(store.endReconcile(principal.tenantId, mesh.value, intentId.value, token).pipe(Effect.ignore)));
            // A create that sent its provider call and has not answered, with no tunnel at its slug yet: it may still land.
            if (pending) return yield* Effect.fail(new ServiceUnavailable({ message: "An enroll with this intentId may still be creating its tunnel; retry the revoke" }));
            return new DeviceIntentRevocation({ deleted });
          }),
        ),
      ),
    )
    .handle("deleteDevice", ({ path }) =>
      withOwnedDevice(path.deviceId, "mesh:join", "mesh", (caller, device, proofs, row) =>
        audited(
          "device.delete",
          device.value,
          closeDevice(caller, device, proofs, row),
        ),
      ),
    )
    .handle("getDevicePeers", ({ path }) =>
      withOwnedDevice(path.deviceId, "mesh:join", "read", (caller, device, _proofs, row) => peerMapOf(caller.value.tenantId, device.value, row)),
    )
    .handle("getDeviceOverlayPolicy", ({ path }) =>
      withOwnedDevice(path.deviceId, "mesh:join", "read", (caller, device, _proofs, row) => deviceOverlayPolicyOf(caller.value.tenantId, device.value, row)),
    )
    .handle("getTunnel", ({ path }) =>
      withMeshCaller("mesh:read", "read", (caller, scope) =>
        Effect.gen(function* () {
          const parsed = parseTunnelId(path.tunnelId);
          if (Option.isNone(parsed)) return yield* Effect.fail(tunnelNotFound());
          const store = yield* MeshStore;
          return yield* name(parsed.value, (tunnel) =>
            Effect.gen(function* () {
              const row = yield* store.getDeviceByTunnel(caller.value.tenantId, tunnel.value).pipe(Effect.catchAll(dependencyDown("mesh.getDeviceByTunnel")));
              if (Option.isNone(row)) return yield* Effect.fail(tunnelNotFound());
              return yield* tunnelConfigOf(caller, tunnel, scope, row.value, tunnelNotFound);
            }),
          );
        }),
      ),
    )
    .handle("getMeshVm", ({ path }) =>
      withOwnedMesh(path.meshId, "mesh:read", "read", (caller, mesh, proofs) =>
        Effect.gen(function* () {
          const scope = keyHasScope(caller, "vm:read");
          if (scope === null) return yield* Effect.fail(missingScope("vm:read"));
          const parsed = parseVmId(path.vmId);
          if (Option.isNone(parsed)) return yield* Effect.fail(vmNotFound());
          // No writer lock: the address refresh is a compare-and-set on this exact attachment (a 409 if it changed), and a
          // reconcile never reads a member's address. A read under the lock queued behind every apply, and a cancelled one leaked it.
          return yield* name(parsed.value, (vm) =>
            readMeshMember(caller, mesh, vm, { ownsMesh: proofs.owns, meshScope: proofs.scope, vmScope: scope }));
        }),
      ),
    )
    .handle("getVmReceiverPolicy", ({ path }) =>
      withOwnedMesh(path.meshId, "mesh:read", "read", (caller, mesh, proofs) => Effect.gen(function* () {
        const scope = keyHasScope(caller, "vm:read");
        if (scope === null) return yield* Effect.fail(missingScope("vm:read"));
        const parsed = parseVmId(path.vmId);
        if (Option.isNone(parsed)) return yield* Effect.fail(vmNotFound());
        // No writer lock: readVmReceiverPolicy compiles the mesh's stored state twice around its owner lookups and refuses
        // (503) unless both snapshots and the ACL match, so it answers only from one consistent committed state.
        return yield* name(parsed.value, (vm) => audited("mesh.vm.receiver_policy", vm.value,
          readVmReceiverPolicy(caller, mesh, vm, { ownsMesh: proofs.owns, meshScope: proofs.scope, vmScope: scope })));
      })),
    )
    .handle("attachMeshVm", ({ path }) =>
      Effect.gen(function* () {
      // The handler's entry, before the caller gate, the rate limit and the mesh ownership read: the mesh_vm_attach
      // line's entered_at, with each of those timed (gateMs, rateMs, ownsMeshMs) and preMs in all. The audit write
      // runs after the attach, so timedAttach times it (auditMs) inside totalMs.
      const entered = yield* Clock.currentTimeMillis;
      const phases: Phases = {};
      return yield* timedAttach(phases, (begin) => withOwnedMesh(path.meshId, "mesh:write", "mesh", (caller, mesh, proofs) =>
        audited(
          "mesh.vm.attach",
          mesh.value,
          Effect.gen(function* () {
            const vmScope = keyHasScope(caller, "vm:write");
            if (vmScope === null) return yield* Effect.fail(missingScope("vm:write"));
            const parsed = parseVmId(path.vmId);
            if (Option.isNone(parsed)) return yield* Effect.fail(vmNotFound());
            const store = yield* MeshStore;
            const upstream = yield* UpstreamMesh;
            const tenantId = caller.value.tenantId;
            // Where an attach's time goes (ownership reads, the provider attach, the writer lock, the rule creates, the
            // audit write), logged once as mesh_vm_attach for wrangler tail.
            const started = yield* begin;
            Object.assign(phases, { meshId: mesh.value, vmId: path.vmId, enteredAt: String(entered), preMs: String(started - entered) });
            return yield* name(parsed.value, (vm) =>
              Effect.gen(function* () {
                const ownsVm = yield* phase(phases, "ownsVmMs", tenantOwnsVm(caller, vm).pipe(Effect.catchAll(dependencyDown("ownership.find"))));
                if (ownsVm === null) return yield* Effect.fail(vmNotFound());
                const current = yield* phase(phases, "memberOfMs", store.memberOf(tenantId, vm.value).pipe(Effect.catchAll(dependencyDown("mesh.memberOf"))));
                if (Option.isSome(current) && current.value.meshId !== mesh.value) {
                  return yield* Effect.fail(new Conflict({ message: "This VM is already in another mesh" }));
                }
                let member = Option.getOrNull(current);
                if (member === null) {
                  const attached = yield* phase(phases, "upstreamAttachMs", upstream
                    .attachVm(mesh, vm, { ownsMesh: proofs.owns, ownsVm, meshScope: proofs.scope, vmScope })
                    .pipe(
                      Effect.mapError((error) =>
                        error.status === 404 ? vmNotFound() : error.status === 409 ? new Conflict({ message: "This VM cannot join the mesh right now" }) : unavailable(error),
                      ),
                    ));
                  const row = { meshId: mesh.value, vmId: vm.value, ipv4: attached.ipv4, attachedAt: yield* now };
                  const inserted = yield* phase(phases, "attachMemberMs", store.attachMember(tenantId, row).pipe(Effect.catchAll(dependencyDown("mesh.attachMember"))));
                  if (!inserted) return yield* Effect.fail(new Conflict({ message: "This VM joined a mesh at the same time; retry" }));
                  member = row;
                }
                // Counted after the member row is written (a retry whose row exists counts again): an apply that reads
                // the count at or past `need` reads the row too, so its landing makes this VM reachable.
                const limits = yield* TenantLimits;
                const need = yield* limits.coverageWant(tenantId, coverageKey(mesh.value)).pipe(Effect.catchAll(dependencyDown("limits.coverageWant")));
                const lockStarted = yield* Clock.currentTimeMillis;
                const ran = yield* phase(phases, "writerMs", withMeshWriterUnlessCovered(tenantId, mesh.value, need, Effect.gen(function* () {
                  phases.lockMs = String((yield* Clock.currentTimeMillis) - lockStarted);
                  return yield* reconcileCurrent(caller, mesh, proofs.owns, phases);
                })));
                if (Option.isNone(ran)) phases.coveredMs = String((yield* Clock.currentTimeMillis) - lockStarted);
                return new MeshMember({
                  meshId: MeshId_(member.meshId),
                  vmId: VmId_(member.vmId),
                  ipv4: member.ipv4,
                  attachedAt: member.attachedAt.toISOString(),
                });
              }),
            );
          }),
        ),
      phases));
      }),
    )
    .handle("detachMeshVm", ({ path }) =>
      withOwnedMesh(path.meshId, "mesh:write", "mesh", (caller, mesh, proofs) =>
        audited(
          "mesh.vm.detach",
          mesh.value,
          Effect.gen(function* () {
            const vmScope = keyHasScope(caller, "vm:write");
            if (vmScope === null) return yield* Effect.fail(missingScope("vm:write"));
            const parsed = parseVmId(path.vmId);
            if (Option.isNone(parsed)) return yield* Effect.fail(vmNotFound());
            const store = yield* MeshStore;
            const upstream = yield* UpstreamMesh;
            const tenantId = caller.value.tenantId;
            return yield* name(parsed.value, (vm) =>
              Effect.gen(function* () {
                const ownsVm = yield* tenantOwnsVm(caller, vm).pipe(Effect.catchAll(dependencyDown("ownership.find")));
                if (ownsVm === null) return yield* Effect.fail(vmNotFound());
                const current = yield* store.memberOf(tenantId, vm.value).pipe(Effect.catchAll(dependencyDown("mesh.memberOf")));
                if (Option.isNone(current) || current.value.meshId !== mesh.value) return yield* Effect.fail(vmNotFound());
                yield* withMeshWriter(
                  tenantId,
                  mesh.value,
                  Effect.gen(function* () {
                    // The VM's rules go first: they name the VM, not the network, so leaving would not remove them.
                    const rules = yield* ownedMeshRules(caller, mesh, proofs.owns).pipe(Effect.catchAll(dependencyDown("mesh.listRules")));
                    yield* deleteRules(tenantId, mesh.value, rules.filter((proof) => proof.rule.vmId === vm.value));
                    yield* upstream.detachVm(vm, { ownsVm, vmScope }).pipe(
                      Effect.catchIf((error) => error.status === 404, () => Effect.void),
                      Effect.mapError(unavailable),
                    );
                    yield* store.detachMember(tenantId, mesh.value, vm.value, yield* now).pipe(Effect.catchAll(dependencyDown("mesh.detachMember")));
                  }),
                );
              }),
            );
          }),
        ),
      ),
    )
    .handle("getMeshAcl", ({ path }) =>
      withOwnedMesh(path.meshId, "acl:read", "read", (caller, mesh) =>
        Effect.gen(function* () {
          const store = yield* MeshStore;
          const acl = yield* store.currentAcl(caller.value.tenantId, mesh.value).pipe(Effect.catchAll(dependencyDown("mesh.currentAcl")));
          return Option.match(acl, {
            onNone: () => new Acl({ meshId: MeshId_(mesh.value), version: 0, rules: [], updatedAt: null }),
            onSome: (row) =>
              new Acl({ meshId: MeshId_(mesh.value), version: row.version, rules: row.document.rules, updatedAt: row.createdAt.toISOString() }),
          });
        }),
      ),
    )
    .handle("putMeshAcl", ({ path, payload }) =>
      withOwnedMesh(path.meshId, "acl:write", "mesh", (caller, mesh, proofs) =>
        audited(
          "acl.apply",
          mesh.value,
          Effect.gen(function* () {
            const principal = caller.value;
            yield* requireAdmin(principal, "acl:write");
            const store = yield* MeshStore;
            const config = yield* MeshConfig;
            const started = yield* Clock.currentTimeMillis;
            const windowStart = new Date(started - 60_000);
            const recent = yield* store.aclVersionsSince(principal.tenantId, mesh.value, windowStart).pipe(Effect.catchAll(dependencyDown("mesh.aclVersionsSince")));
            if (recent.length >= config.budgets.aclAppliesPerMinute) {
              const oldest = recent.reduce((min, at) => (at < min ? at : min), recent[0] ?? new Date(started));
              return yield* Effect.fail(
                new QuotaExceeded({
                  message: `This mesh's ACL changed ${recent.length} times in the last minute; the limit is ${config.budgets.aclAppliesPerMinute}`,
                  retryAfterSeconds: Math.max(1, Math.ceil((oldest.getTime() + 60_000 - started) / 1000)),
                  budget: "aclApply.perMeshPerMinute",
                }),
              );
            }
            // One writer per mesh (DESIGN.md 4.1): the version check, the insert and the apply run under the mesh's writer lock.
            return yield* withMeshWriter(
              principal.tenantId,
              mesh.value,
              Effect.gen(function* () {
                const current = yield* store.currentAcl(principal.tenantId, mesh.value).pipe(Effect.catchAll(dependencyDown("mesh.currentAcl")));
                const currentVersion = Option.match(current, { onNone: () => 0, onSome: (row) => row.version });
                if (payload.expectedVersion !== currentVersion) {
                  return yield* Effect.fail(new Conflict({ message: `The ACL is at version ${currentVersion}; read it and apply again` }));
                }
                const document: AclDocument = { rules: payload.rules };
                const { result } = yield* compileFor(principal.tenantId, mesh.value, document, true);
                const desired = yield* compiled(result);
                const sha256 = yield* Effect.promise(() => crypto.subtle.digest("SHA-256", new TextEncoder().encode(JSON.stringify(document)))).pipe(
                  Effect.map((digest) => Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, "0")).join("")),
                );
                const version = currentVersion + 1;
                // Rules first, then the version: an apply cut short (the caller's request cancelled, a provider error)
                // leaves the old version current, so the same apply can be sent again and creates only the rules still
                // missing. Committed first, a cut apply left a version whose rules never all existed, and a caller that
                // read its own version back took the change as made (the device was listed, its traffic dropped).
                const applied = yield* reconcile(caller, mesh, proofs.owns, desired);
                const inserted = yield* store
                  .insertAcl(principal.tenantId, mesh.value, { version, document, sha256, author: actorRef(principal.actor), createdAt: new Date(started) })
                  .pipe(Effect.catchAll(dependencyDown("mesh.insertAcl")));
                if (!inserted) return yield* Effect.fail(new Conflict({ message: "Another ACL change was applied at the same time; read it and apply again" }));
                const finished = yield* Clock.currentTimeMillis;
                return new AclApplied({
                  meshId: MeshId_(mesh.value),
                  version,
                  ruleCount: applied.ruleCount,
                  rulesCreated: applied.created,
                  rulesDeleted: applied.deleted,
                  applyMs: Math.max(0, Math.round(finished - started)),
                  ...(result.ok && result.overlayRules.length > 0 ? { overlayRuleCount: result.overlayRules.length } : {}),
                });
              }),
            );
          }),
        ),
      ),
    ),
);

interface SignedDeviceFields {
  readonly purpose: "peers" | "tunnel" | "rotate-key" | "address" | "overlay-policy";
  /** The WireGuard key the request registers: the new key on rotate-key, empty for the others. */
  readonly wgPublicKey: string;
  /** The message's name line: the address exactly as sent for address, empty for the others. */
  readonly name: string;
  readonly signedAt: number;
  readonly nonce: string;
  readonly signature: string;
}

/**
 * A device-signed request (M3, cx-0op.5): a device without a credential acts
 * on itself with its install-key signature. The device is found by its id in
 * any tenant (the tenant comes from the device, never from the request); the
 * experiment must be on for that tenant; the device must have an install key;
 * its owner (the principal that enrolled it, or made its code) must still be
 * able to act. The signature must be by that install key over exactly this
 * request with this device as target. Every one of those failures is the same
 * 404, so the route tells a stranger nothing about a device id; only the
 * holder of the install key learns "stale" (403) or "replayed" (409).
 *
 * The request then runs as the device's owner with only `mesh:join` and
 * `mesh:read`, restricted to this device and its tunnel, and every handler
 * still proves tenant ownership and CallerActsOnDevice as the credential
 * routes do.
 */
const withSignedDevice = <A, E, R>(
  rawId: string,
  request: SignedDeviceFields,
  rateClass: RateClass,
  k: <C, D>(
    caller: Named<C, Principal>,
    device: Named<D, DeviceId>,
    proofs: {
      readonly owns: TenantOwnsResource<C, D>;
      readonly scope: KeyHasScope<C, "mesh:join">;
      readonly acts: CallerActsOnDevice<C, D>;
      readonly holds: DeviceHoldsKey<C, D>;
    },
    row: MeshDeviceRow,
  ) => Effect.Effect<A, E, R>,
) =>
  Effect.gen(function* () {
    const config = yield* MeshConfig;
    if (!config.experiment) return yield* Effect.fail(experimentOff());
    const parsed = parseDeviceId(rawId);
    if (Option.isNone(parsed)) return yield* Effect.fail(experimentOff());
    const store = yield* MeshStore;
    const found = yield* store.findDeviceForSignedRequest(parsed.value).pipe(Effect.catchAll(dependencyDown("mesh.findDeviceForSignedRequest")));
    if (Option.isNone(found) || !(yield* meshEnabledFor(found.value.tenantId, found.value.createdBy))) return yield* Effect.fail(experimentOff());
    const { tenantId, ...row } = found.value;
    const installPublicKey = row.installPublicKey;
    if (installPublicKey === null) return yield* Effect.fail(experimentOff());
    const owner = actorOf(row.createdBy);
    if (Option.isNone(owner)) return yield* Effect.fail(experimentOff());
    if (!(yield* ownerStillValid(tenantId, owner.value, request.purpose === "overlay-policy"))) return yield* Effect.fail(experimentOff());
    const principal: Principal = {
      tenantId,
      actor: owner.value,
      scopes: new Set<Scope>(["mesh:join", "mesh:read"]),
      resourceAllowlist: new Set([row.deviceId, row.tunnelId]),
      credentialExpiresAt: null,
      // Audited as the device, for its owner (cx-0op.7).
      actingDevice: row.deviceId,
    };
    return yield* name(principal, parsed.value, (caller, device) =>
      Effect.gen(function* () {
        const held = yield* deviceHoldsKey(
          caller,
          device,
          { purpose: request.purpose, wgPublicKey: request.wgPublicKey, installPublicKey, name: request.name, signedAt: request.signedAt, nonce: request.nonce },
          request.signature,
          installPublicKey,
        ).pipe(Effect.catchAll(dependencyDown("mesh.claimSignedRequest")));
        if (held._tag === "invalid") return yield* Effect.fail(experimentOff());
        if (held._tag !== "held") return yield* Effect.fail(signatureRefused(held._tag));
        yield* rateLimit(principal, rateClass);
        const scope = keyHasScope(caller, "mesh:join");
        if (scope === null) return yield* Effect.fail(experimentOff());
        const owns = yield* tenantOwnsDevice(caller, device).pipe(Effect.catchAll(dependencyDown("ownership.find")));
        if (owns === null) return yield* Effect.fail(experimentOff());
        const acts = yield* callerActsOnDevice(caller, device, owns, row).pipe(Effect.mapError(unavailable));
        if (acts === null) return yield* Effect.fail(experimentOff());
        return yield* k(caller, device, { owns, scope, acts, holds: held.proof }, row);
      }),
    ).pipe(Effect.provideService(CurrentPrincipal, principal));
  });

/** The device-signed routes (M3): a device's own peer map, tunnel config and key rotation, without a credential. */
export const meshDeviceHandlers = HttpApiBuilder.group(CmuxVmApi, "meshDevice", (handlers) =>
  handlers
    .handle("signedDeviceOverlayPolicy", ({ path, payload }) =>
      withSignedDevice(path.deviceId, { purpose: "overlay-policy", wgPublicKey: "", name: "", ...payload }, "read", (caller, device, _proofs, row) =>
        deviceOverlayPolicyOf(caller.value.tenantId, device.value, row),
      ),
    )
    .handle("signedDevicePeers", ({ path, payload }) =>
      withSignedDevice(path.deviceId, { purpose: "peers", wgPublicKey: "", name: "", ...payload }, "read", (caller, device, _proofs, row) =>
        peerMapOf(caller.value.tenantId, device.value, row),
      ),
    )
    .handle("signedDeviceTunnel", ({ path, payload }) =>
      withSignedDevice(path.deviceId, { purpose: "tunnel", wgPublicKey: "", name: "", ...payload }, "read", (caller, _device, proofs, row) =>
        Effect.gen(function* () {
          const parsed = parseTunnelId(row.tunnelId);
          if (Option.isNone(parsed)) return yield* Effect.fail(experimentOff());
          return yield* name(parsed.value, (tunnel) => tunnelConfigOf(caller, tunnel, proofs.scope, row, experimentOff));
        }),
      ),
    )
    .handle("signedDeviceRotateKey", ({ path, payload }) =>
      withSignedDevice(
        path.deviceId,
        { purpose: "rotate-key", wgPublicKey: payload.newPublicKey, name: "", signedAt: payload.signedAt, nonce: payload.nonce, signature: payload.signature },
        "mesh",
        (caller, device, proofs, row) => audited("device.rotate_key", device.value, rotateWith(caller, device, proofs, row, payload.newPublicKey)),
      ),
    )
    .handle("signedDeviceAddress", ({ path, payload }) =>
      Effect.gen(function* () {
        // Checked before the signature: a refused address never spends the request's nonce.
        const address = payload.publicIpv6 === null ? null : parseDeviceIpv6(payload.publicIpv6);
        if (payload.publicIpv6 !== null && address === null) {
          return yield* Effect.fail(new BadRequest({ message: "publicIpv6 must be one global unicast IPv6 address (no prefix, zone or IPv4 form), or null" }));
        }
        // The server cannot prove the device owns the address, but a request that came over IPv6 must come from the
        // published address's /64 (Cloudflare sets cf-connecting-ip to the client address).
        const request = yield* HttpServerRequest.HttpServerRequest;
        const source = request.headers["cf-connecting-ip"];
        if (address !== null && source !== undefined && outsideSourceSlash64(address, source)) {
          return yield* Effect.fail(new BadRequest({ message: "publicIpv6 must be in the /64 this request came from" }));
        }
        return yield* withSignedDevice(
          path.deviceId,
          { purpose: "address", wgPublicKey: "", name: payload.publicIpv6 ?? "", signedAt: payload.signedAt, nonce: payload.nonce, signature: payload.signature },
          "mesh",
          (caller, device, _proofs, row) => audited("device.publish_address", device.value, publishAddress(caller, device, row, address)),
        );
      }),
    ),
);

/**
 * Stores the device's address and re-applies its mesh's ACL under the mesh's
 * writer lock, so the address rules follow it: a new address's rules are
 * created before the old ones are deleted (reconcile's order), and a cleared
 * address deletes them. Always reconciles, so a publish after a failed apply
 * heals; an unchanged address makes no provider call.
 */
const publishAddress = <C, D>(caller: Named<C, Principal>, device: Named<D, DeviceId>, row: MeshDeviceRow, address: string | null) =>
  Effect.gen(function* () {
    const tenantId = caller.value.tenantId;
    const parsedMesh = parseMeshId(row.meshId);
    if (Option.isNone(parsedMesh)) return yield* Effect.fail(experimentOff());
    const store = yield* MeshStore;
    const config = yield* MeshConfig;
    // The device's signature allows it only itself; the mesh's own reconcile acts for the device's owner, as a revocation does.
    const owner: Principal = { ...caller.value, scopes: new Set<Scope>(["mesh:join", "mesh:read", "mesh:write"]), resourceAllowlist: null };
    return yield* name(owner, parsedMesh.value, (ownerCaller, mesh) =>
      // Everything runs as the mesh's writer: the change check, the store and the reconcile, so two publishes of one
      // device never both pass the interval check and a device close never interleaves with them.
      withMeshWriter(
        tenantId,
        mesh.value,
        Effect.gen(function* () {
          const stored = yield* store.getDeviceAddress(tenantId, device.value).pipe(Effect.catchAll(dependencyDown("mesh.getDeviceAddress")));
          if (Option.isNone(stored)) return yield* Effect.fail(experimentOff());
          const previous = stored.value;
          const changed = previous.publicIpv6 !== address;
          // Each change reconciles the whole mesh: one device may change its address once per interval. Publishing the
          // same address is not a change; it still reconciles, so it restores a rule that is missing.
          const nowMs = yield* Clock.currentTimeMillis;
          const sinceMs = nowMs - (previous.at?.getTime() ?? 0);
          if (changed && previous.at !== null && sinceMs < config.budgets.addressChangeIntervalMs) {
            return yield* Effect.fail(
              new QuotaExceeded({
                message: "This device changed its address too recently; retry later",
                retryAfterSeconds: Math.max(1, Math.ceil((config.budgets.addressChangeIntervalMs - sinceMs) / 1000)),
                budget: "address.perDevice",
              }),
            );
          }
          const ownsMesh = yield* tenantOwnsMesh(ownerCaller, mesh).pipe(Effect.catchAll(dependencyDown("ownership.find")));
          if (ownsMesh === null) return yield* Effect.fail(experimentOff());
          if (changed) {
            const set = yield* store.setDeviceAddress(tenantId, device.value, address, new Date(nowMs)).pipe(Effect.catchAll(dependencyDown("mesh.setDeviceAddress")));
            if (!set) return yield* Effect.fail(experimentOff());
          }
          // A refused apply (a rule budget, the provider) puts the previous address and its time back, so one device's
          // address never blocks its mesh's later reconciles and a retry is not charged as a change; rules this attempt
          // created are surplus to the next reconcile, which deletes them.
          yield* reconcileCurrent(ownerCaller, mesh, ownsMesh).pipe(
            Effect.tapError(() =>
              changed
                ? Effect.gen(function* () {
                    const restored = yield* store.setDeviceAddress(tenantId, device.value, previous.publicIpv6, previous.at).pipe(Effect.either);
                    if (restored._tag === "Left") yield* logEvent("mesh_address_restore_failed", { deviceId: device.value });
                  })
                : Effect.void,
            ),
          );
          return new DeviceAddress({ deviceId: DeviceId_(device.value), publicIpv6: address });
        }),
      ),
    );
  });

/** The audit actor of a revocation the Stack team-membership webhook made (G1). */
export const MEMBERSHIP_WEBHOOK_ACTOR = "system:stack-membership-webhook";
/** The audit actor of a revocation the Stack `user.deleted` webhook made (G1). */
export const USER_DELETED_WEBHOOK_ACTOR = "system:stack-user-deleted-webhook";

/** What one webhook revocation did. */
export interface RevocationResult {
  readonly devicesRevoked: number;
  readonly meshesReapplied: number;
  readonly serversRevoked: number;
}

/**
 * G1 (cx-0op.6): a user left team `tenantId`; the webhook message first
 * reached the Worker at `eventAt` (every retry of it keeps that time).
 *
 * 1. The shared membership cache is revoked at `eventAt`: no isolate trusts a
 *    "member" answer asked before the event again.
 * 2. Each device the user enrolled in that tenant at or before `eventAt` is
 *    closed and each affected mesh re-applied (closeUserDevices), also when
 *    the user was added back before this delivery or its retry: a removal
 *    cuts the devices that existed then (an admin may remove a user to cut a
 *    lost laptop), and a re-add does not bring them back. A device enrolled
 *    after the event passed a membership check after it and stays; if the
 *    user was removed again, that removal's own event revokes it.
 * 3. Stack is never asked: its answer would change nothing, and every event
 *    would cost a Stack call. So an event for a team outside the mesh
 *    allowlist, without devices, or for a user Stack no longer knows is a
 *    recorded 200, never a 503 that Svix would retry until it disables the
 *    endpoint. Revocation does not depend on the allowlist: a tenant that
 *    left it still has its devices revoked.
 *
 * Idempotent: a retry finds no live device from before the event.
 */
export const revokeMemberDevices = (tenantId: Principal["tenantId"], userId: UserId, eventAt: Date) =>
  Effect.gen(function* () {
    const cache = yield* MembershipCache;
    yield* cache.revoke(tenantId, userId, eventAt).pipe(Effect.catchAll(dependencyDown("membership.revoke")));
    const devices = yield* closeUserDevices(tenantId, userId, eventAt, MEMBERSHIP_WEBHOOK_ACTOR);
    const serversRevoked = yield* revokeUserOverlayServers(tenantId, userId, eventAt, MEMBERSHIP_WEBHOOK_ACTOR);
    const result: RevocationResult = { ...devices, serversRevoked };
    return result;
  });

/**
 * G1 (cx-0op.6): Stack deleted the user. Every tenant's cached "member"
 * answer for the user is revoked, then every device the user enrolled is
 * closed, in each tenant the event lists and each tenant where the Worker
 * holds a live device of the user (the event's team list may be stale or
 * partial). Stack is never asked about a deleted user, and a deleted user's id
 * is never reused, so there is no re-add check and no time cutoff. Idempotent.
 */
export const revokeDeletedUser = (userId: UserId, listedTenants: ReadonlyArray<Principal["tenantId"]>, eventAt: Date) =>
  Effect.gen(function* () {
    const cache = yield* MembershipCache;
    const store = yield* MeshStore;
    yield* cache.revokeUser(userId, eventAt).pipe(Effect.catchAll(dependencyDown("membership.revokeUser")));
    const withDevices = yield* store
      .listTenantsWithDevicesCreatedBy(actorRef({ kind: "session", userId }))
      .pipe(Effect.catchAll(dependencyDown("mesh.listTenantsWithDevicesCreatedBy")));
    const withServers = yield* store
      .listTenantsWithOverlayServersCreatedBy(actorRef({ kind: "session", userId }))
      .pipe(Effect.catchAll(dependencyDown("overlay.listTenantsCreatedBy")));
    const tenants = [...new Set([...listedTenants, ...withDevices, ...withServers])];
    let devicesRevoked = 0;
    let meshesReapplied = 0;
    let serversRevoked = 0;
    for (const tenantId of tenants) {
      const done = yield* closeUserDevices(tenantId, userId, null, USER_DELETED_WEBHOOK_ACTOR);
      devicesRevoked += done.devicesRevoked;
      meshesReapplied += done.meshesReapplied;
      serversRevoked += yield* revokeUserOverlayServers(tenantId, userId, null, USER_DELETED_WEBHOOK_ACTOR);
    }
    const result: RevocationResult = { devicesRevoked, meshesReapplied, serversRevoked };
    return result;
  });

/**
 * Revokes every live provider-free overlay server `userId` enrolled in
 * `tenantId` (created at or before `cutoff`; null: all), one audit row per
 * server as `auditActor` for the user. Servers have no tunnel or provider
 * firewall rule, and policy reads compile live, so nothing is re-applied: the
 * server leaves every peer's policy and its own signed reads answer 404, also
 * after the user is added back.
 */
const revokeUserOverlayServers = (tenantId: Principal["tenantId"], userId: UserId, cutoff: Date | null, auditActor: string) =>
  Effect.gen(function* () {
    const store = yield* MeshStore;
    const audit = yield* AuditStore;
    const ownerRef = actorRef({ kind: "session", userId });
    const at = yield* now;
    const revoked = yield* store.revokeOverlayServersCreatedBy(tenantId, ownerRef, cutoff, at).pipe(Effect.catchAll(dependencyDown("overlay.revokeCreatedBy")));
    for (const row of revoked) {
      const entry = { tenantId, actor: auditActor, ownerActor: ownerRef, action: "overlay_server.revoke", cmuxId: row.deviceId, outcome: "ok", at };
      yield* audit.append(entry).pipe(
        Effect.catchAll(() => Effect.sync(() => console.error(JSON.stringify({ event: "cmux_vm_audit_fallback", ...entry, at: entry.at.toISOString() })))),
      );
    }
    return revoked.length;
  });

/**
 * Closes every live device `userId` enrolled in `tenantId` (created at or
 * before `cutoff`; null: all): each tunnel deleted by its recorded id and its
 * rows marked deleted, one audit row per device as `auditActor` for the user;
 * then each affected mesh's ACL is recompiled and re-applied under the mesh's
 * writer lock. Devices enrolled by an API key are not the user's; they stop
 * when that key is revoked or expires.
 */
const closeUserDevices = (tenantId: Principal["tenantId"], userId: UserId, cutoff: Date | null, auditActor: string) =>
  Effect.gen(function* () {
    const store = yield* MeshStore;
    const audit = yield* AuditStore;
    const owner: Principal["actor"] = { kind: "session", userId };
    const ownerRef = actorRef(owner);
    const live = yield* store.listDevicesCreatedBy(tenantId, ownerRef).pipe(Effect.catchAll(dependencyDown("mesh.listDevicesCreatedBy")));
    const devices = cutoff === null ? live : live.filter((row) => row.createdAt.getTime() <= cutoff.getTime());
    // The revocation acts with the owner's identity on the owner's own devices, so the same proofs as DELETE hold.
    const principal: Principal = {
      tenantId,
      actor: owner,
      scopes: new Set<Scope>(["mesh:join", "mesh:read", "mesh:write"]),
      resourceAllowlist: null,
      credentialExpiresAt: null,
    };
    const write = (cmuxId: string, outcome: string) =>
      Effect.gen(function* () {
        const entry = { tenantId, actor: auditActor, ownerActor: ownerRef, action: "device.revoke", cmuxId, outcome, at: yield* now };
        yield* audit.append(entry).pipe(
          Effect.catchAll(() => Effect.sync(() => console.error(JSON.stringify({ event: "cmux_vm_audit_fallback", ...entry, at: entry.at.toISOString() })))),
        );
      });
    const meshes = new Set<string>();
    yield* name(principal, (caller) =>
      Effect.gen(function* () {
        const scope = keyHasScope(caller, "mesh:join");
        if (scope === null) return yield* Effect.fail(unavailable());
        for (const row of devices) {
          const parsed = parseDeviceId(row.deviceId);
          if (Option.isNone(parsed)) continue;
          meshes.add(row.meshId);
          yield* name(parsed.value, (device) =>
            Effect.gen(function* () {
              const owns = yield* tenantOwnsDevice(caller, device).pipe(Effect.catchAll(dependencyDown("ownership.find")));
              // No ownership row: the device was already closed; finish its device row.
              if (owns === null) {
                yield* store.markDeviceDeleted(tenantId, device.value, yield* now).pipe(Effect.catchAll(dependencyDown("mesh.markDeviceDeleted")));
                return;
              }
              const acts = yield* callerActsOnDevice(caller, device, owns, row).pipe(Effect.mapError(unavailable));
              if (acts === null) return yield* Effect.fail(unavailable());
              yield* closeDevice(caller, device, { owns, scope, acts }, row).pipe(
                Effect.tap(() => write(device.value, "ok")),
                Effect.tapError(() => write(device.value, "ServiceUnavailable")),
              );
            }),
          );
        }
        for (const meshId of meshes) {
          const parsedMesh = parseMeshId(meshId);
          if (Option.isNone(parsedMesh)) continue;
          yield* name(parsedMesh.value, (mesh) =>
            Effect.gen(function* () {
              const ownsMesh = yield* tenantOwnsMesh(caller, mesh).pipe(Effect.catchAll(dependencyDown("ownership.find")));
              if (ownsMesh === null) return;
              yield* withMeshWriter(tenantId, mesh.value, reconcileCurrent(caller, mesh, ownsMesh));
            }),
          );
        }
      }),
    );
    const result: Omit<RevocationResult, "serversRevoked"> = { devicesRevoked: devices.length, meshesReapplied: meshes.size };
    return result;
  });
