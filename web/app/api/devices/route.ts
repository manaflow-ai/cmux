// Device registry — register a Mac/host (and its running cmux app instance) and
// list the team's registered devices so a phone can auto-pair on reload, and
// withdraw one owned app instance when its host stops advertising.
//
// Auth: Stack Bearer + X-Stack-Refresh-Token from the native client (same as
// /api/device-tokens). Team scope: the caller picks a team via `X-Cmux-Team-Id`
// (or `?teamId=`); the route rejects a team the caller is not a member of and
// otherwise defaults to the caller's selected/billing team.
//
// The registry is a best-effort rendezvous layer. It is NOT authoritative on
// pairing — a phone keeps its own local paired-Mac store and falls back to it
// when the registry is unreachable, so pairing survives the cloud being down.

import { and, desc, eq, sql } from "drizzle-orm";
import * as Effect from "effect/Effect";
import { env } from "../../env";
import { cloudDb } from "../../../db/client";
import { deviceAppInstances, devices } from "../../../db/schema";
import { jsonResponse } from "../../../services/vms/routeHelpers";
import {
  discoveryRegistrationTouchInterval,
  filterDiscoverableDevices,
  registrationDiscoveryLabels,
} from "../../../services/iroh/registryDiscovery";
import {
  unauthorized,
  verifyRequest,
  verifyRequestFromSnapshot,
  type AuthedUser,
} from "../../../services/vms/auth";
import { requestedVmTeamIdFromRequest } from "../../../services/vms/routeHelpers";
import {
  manualRoutesAreValid,
  routesContainLoopback,
} from "./route-classification";
import {
  AccountDeletionMutationBlockedError,
  assertAccountDeletionUserMutationAllowed,
} from "../../../services/account/deletionLock";
import { sanitizeServerPublishedRoutes } from "../../../services/iroh/publicationPolicy";
import { enforceNativeIngressRateLimit } from "../../../services/nativeIngressRateLimit";
import {
  presenceTouchIntervalMs,
  registrationIsUnchanged,
} from "../../../services/devices/registrationNoOp";
import { recordRegistrationNoOp } from "../../../services/auth/authTelemetry";
import { authProviderErrorResponse } from "../../../services/vms/authErrors";
import { withdrawDeviceInstance } from "../../../services/iroh/deviceRegistryWithdrawal";


const MAX_REQUEST_BYTES = 16 * 1024;
const MAX_DEVICES_PER_TEAM = 200;
// A device's app instances are keyed by `(deviceId, tag)`, and `tag` is
// client-supplied, so cap instances per device to keep one device from creating
// unbounded rows (and an unbounded GET response) by varying the tag.
const MAX_INSTANCES_PER_DEVICE = 25;
const MAX_ROUTES = 16;
const MAX_TAG_LENGTH = 64;
const UUID_RE =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

const ALLOWED_PLATFORMS = new Set(["mac", "ios", "linux", "windows"]);

async function enforceDeviceRegistryIngressLimit(request: Request): Promise<Response | null> {
  return enforceNativeIngressRateLimit({
    request,
    route: "devices.registry",
    ruleId: env.CMUX_DEVICE_REGISTRY_RATE_LIMIT_ID,
  });
}

type TeamResolution =
  | { ok: true; teamId: string }
  | { ok: false; response: Response };

/**
 * Resolve the team this request operates on and reject teams the caller is not a
 * member of. A requested team (`X-Cmux-Team-Id` / `?teamId=`) must appear in the
 * caller's verified team list; with no request team we default to the caller's
 * selected team, then the billing team (which is the user id for a solo account
 * with no team), so single-team callers need no header.
 */
function resolveTeam(request: Request, user: AuthedUser): TeamResolution {
  const requested = requestedVmTeamIdFromRequest(request);
  if (requested) {
    const isMember = user.teamIds.includes(requested) || requested === user.id;
    if (!isMember) {
      return {
        ok: false,
        response: jsonResponse({ error: "team_not_found" }, 403),
      };
    }
    return { ok: true, teamId: requested };
  }
  return { ok: true, teamId: user.selectedTeamId ?? user.billingTeamId };
}

async function readBoundedJson(
  request: Request,
): Promise<{ ok: true; value: Record<string, unknown> } | { ok: false; status: number }> {
  const lengthHeader = request.headers.get("content-length");
  if (lengthHeader && Number(lengthHeader) > MAX_REQUEST_BYTES) {
    return { ok: false, status: 413 };
  }
  const body = request.body;
  if (!body) return { ok: false, status: 400 };
  const reader = body.getReader();
  const chunks: Uint8Array[] = [];
  let totalBytes = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      if (!value) continue;
      totalBytes += value.byteLength;
      if (totalBytes > MAX_REQUEST_BYTES) {
        await reader.cancel().catch(() => {});
        return { ok: false, status: 413 };
      }
      chunks.push(value);
    }
  } catch {
    await reader.cancel().catch(() => {});
    return { ok: false, status: 400 };
  } finally {
    reader.releaseLock();
  }
  const bytes = new Uint8Array(totalBytes);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(new TextDecoder().decode(bytes));
  } catch {
    return { ok: false, status: 400 };
  }
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
    return { ok: false, status: 400 };
  }
  return { ok: true, value: parsed as Record<string, unknown> };
}

function trimmedString(value: unknown): string {
  return typeof value === "string" ? value.trim() : "";
}

function recordOrEmpty(value: unknown): Record<string, unknown> {
  return value && typeof value === "object" && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : {};
}

/**
 * Keep only structurally valid route entries (a plain object), bounded by
 * `MAX_ROUTES`. Legacy route semantics remain client-owned so the server stays
 * forward-compatible with non-Iroh route kinds. Iroh entries cross the stricter
 * publication policy after this structural bound.
 */
function routesArray(value: unknown): unknown[] {
  if (!Array.isArray(value)) return [];
  return value
    .filter((entry) => entry !== null && typeof entry === "object" && !Array.isArray(entry))
    .slice(0, MAX_ROUTES);
}


/**
 * Register (or refresh) a device and its running cmux app instance. Idempotent
 * per `(deviceId)` for the machine row and per `(deviceId, tag)` for the
 * instance row, so a relaunch updates routes in place rather than duplicating.
 */
export async function POST(request: Request): Promise<Response> {
  const rateLimitResponse = await enforceDeviceRegistryIngressLimit(request);
  if (rateLimitResponse) return rateLimitResponse;
  let user: Awaited<ReturnType<typeof verifyRequest>>;
  try {
    user = await verifyRequestFromSnapshot(request, {
      requestedTeamId: requestedVmTeamIdFromRequest(request),
    });
  } catch (error) {
    return authProviderErrorResponse(error, "devices.post.auth");
  }
  if (!user) return unauthorized();

  const team = resolveTeam(request, user);
  if (!team.ok) return team.response;

  const body = await readBoundedJson(request);
  if (!body.ok) return jsonResponse({ error: "invalid_request" }, body.status);

  const deviceUuid = trimmedString(body.value.deviceId).toLowerCase();
  const platform = trimmedString(body.value.platform).toLowerCase();
  const displayName = trimmedString(body.value.displayName) || null;
  const rawLabels = recordOrEmpty(body.value.labels);
  // `manual` is a server-controlled trust marker: it gates loopback/attachability
  // validation AND is what `cmux remotes` uses to scope list/remove. Strip any
  // client-supplied `manual` from the labels so a caller cannot set
  // `labels.manual: true` while omitting the top-level `manual` flag to bypass
  // route validation yet still have the row treated as a manual remote.
  const { manual: _ignoredManualLabel, ...labels } = rawLabels;
  void _ignoredManualLabel;
  const tag = trimmedString(body.value.tag) || "default";
  const routes = sanitizeServerPublishedRoutes(routesArray(body.value.routes));
  const instanceLabels = registrationDiscoveryLabels(
    recordOrEmpty(body.value.instanceLabels), body.value.discoveryLease,
  );
  // `manual: true` marks a user-initiated remote added through the cmux CLI
  // (`cmux remotes add`) rather than a Mac self-registering its own live
  // routes. The Mac self-registration legitimately advertises a `debug_loopback`
  // route in DEBUG builds (for iOS Simulator dev pairing), so loopback
  // rejection must be scoped to the manual path: a phone can never dial a
  // manually-entered `127.0.0.1`/`localhost` host, so reject it here as the
  // server-side trust boundary, mirroring the QR/deep-link loopback refusal.
  const manual = body.value.manual === true;

  if (!UUID_RE.test(deviceUuid)) {
    return jsonResponse({ error: "invalid_device_id" }, 400);
  }
  if (!ALLOWED_PLATFORMS.has(platform)) {
    return jsonResponse({ error: "invalid_platform" }, 400);
  }
  if (tag.length > MAX_TAG_LENGTH) {
    return jsonResponse({ error: "invalid_tag" }, 400);
  }
  if (manual && routesContainLoopback(routes)) {
    return jsonResponse({ error: "loopback_route_rejected" }, 400);
  }
  // For a user-initiated manual remote, enforce the full attach-route schema on
  // the server (non-empty array; every entry a `tailscale` host:port with a
  // 1-65535 port and a numeric Tailscale peer host). This is the server-side
  // mirror of the CLI/app check, so a direct authenticated API caller cannot
  // register a remote that lists but cannot connect (empty routes, port 0, wrong
  // kind, or a non-Tailscale host). Scoped to the manual path: the Mac's own
  // self-registration advertises its real live routes and is not subject to it.
  if (manual && !manualRoutesAreValid(routes)) {
    return jsonResponse({ error: "non_attachable_route_rejected" }, 400);
  }
  // Persist the manual marker on the device so `cmux remotes` can scope list and
  // remove to user-added remotes only, and never touch a self-registered Mac's
  // registry row (deleting that would break the phone's reconnect). Stored in
  // `labels` so it survives in GET without a schema change.
  const deviceLabels = manual ? { ...labels, manual: true } : labels;

  const db = cloudDb();
  const now = new Date();

  let registered: {
    error: "device_not_owned" | "too_many_devices" | "too_many_instances" | null;
    unchanged?: boolean;
  };
  try {
    registered = await db.transaction(async (tx) => {
      await assertAccountDeletionUserMutationAllowed(tx, user.id);
      // Serialize concurrent registrations for the same team so the per-team cap
      // is enforced without a race (mirrors the device-tokens advisory lock).
      await tx.execute(sql`select pg_advisory_xact_lock(hashtextextended(${team.teamId}, 7))`);

      // A Mac re-registers whenever its advertised route set changes, and it
      // compares route hints that carry observation timestamps. This route
      // strips those before storing, so a shipped Mac re-POSTs byte-identical
      // rows for as long as it runs, and no client update can change that.
      // Answer it here, under the lock so the comparison is against the row a
      // concurrent registration cannot be mid-way through changing, and skip
      // the two upserts and their WAL.
      const [stored] = await tx
        .select({
          userId: devices.userId,
          platform: devices.platform,
          displayName: devices.displayName,
          labels: devices.labels,
          instanceRoutes: deviceAppInstances.routes,
          instanceLabels: deviceAppInstances.labels,
          lastSeenAt: deviceAppInstances.lastSeenAt,
        })
        .from(devices)
        .innerJoin(deviceAppInstances, eq(deviceAppInstances.deviceId, devices.id))
        .where(and(
          eq(devices.teamId, team.teamId),
          eq(devices.deviceUuid, deviceUuid),
          eq(deviceAppInstances.tag, tag),
        ))
        .limit(1);
      if (
        registrationIsUnchanged({
          stored: stored ?? null,
          incoming: {
            userId: user.id,
            platform,
            displayName,
            labels: deviceLabels,
            instanceRoutes: routes,
            instanceLabels,
          },
          now,
          touchIntervalMs: discoveryRegistrationTouchInterval(instanceLabels, presenceTouchIntervalMs()),
        })
      ) {
        return { error: null, unchanged: true as const };
      }

      // Device identity is per team: a row keyed by (teamId, deviceUuid). The
      // same cmux device UUID registering under a different team is a separate,
      // legitimate row (a Mac in two teams), so there is no cross-team conflict to
      // guard against. Team B creating its own row cannot read or mutate team A's.
      const [existingDevice] = await tx
        .select({ id: devices.id, userId: devices.userId })
        .from(devices)
        .where(and(eq(devices.teamId, team.teamId), eq(devices.deviceUuid, deviceUuid)))
        .limit(1);

      // Only the user who registered a device row may update it. GET exposes
      // device UUIDs to every team member, so without this a co-member could POST
      // another member's device UUID and overwrite its attach routes (redirecting
      // that user's phone reconnect at their own host). This keeps route
      // population owned by the registering user, matching the pre-registry trust
      // boundary where only the user's own pairing populated their phone's routes.
      // Cryptographic proof-of-possession (so even the same user must prove they
      // hold the device) is the deferred key-pinning phase.
      if (existingDevice && existingDevice.userId !== user.id) {
        return { error: "device_not_owned" as const };
      }

      if (!existingDevice) {
        const [{ total }] = await tx
          .select({ total: sql<number>`count(*)::int` })
          .from(devices)
          .where(eq(devices.teamId, team.teamId));
        if (Number(total) >= MAX_DEVICES_PER_TEAM) {
          return { error: "too_many_devices" as const };
        }
      }

      const [deviceRow] = await tx
        .insert(devices)
        .values({
          teamId: team.teamId,
          deviceUuid,
          userId: user.id,
          platform,
          displayName,
          labels: deviceLabels,
          lastSeenAt: now,
          updatedAt: now,
        })
        .onConflictDoUpdate({
          target: [devices.teamId, devices.deviceUuid],
          set: {
            userId: user.id,
            platform,
            displayName,
            labels: deviceLabels,
            lastSeenAt: now,
            updatedAt: now,
          },
        })
        .returning({ id: devices.id });
      const deviceRowId = deviceRow.id;

      // Cap instances per device row. `tag` is client-supplied and the instance
      // key is `(deviceId, tag)`, so without this a single device could create
      // unbounded rows by varying the tag. Re-registering an existing tag is an
      // update (the onConflict below), so only a genuinely new tag counts.
      const [existingInstance] = await tx
        .select({ id: deviceAppInstances.id })
        .from(deviceAppInstances)
        .where(and(eq(deviceAppInstances.deviceId, deviceRowId), eq(deviceAppInstances.tag, tag)))
        .limit(1);
      if (!existingInstance) {
        const [{ total }] = await tx
          .select({ total: sql<number>`count(*)::int` })
          .from(deviceAppInstances)
          .where(eq(deviceAppInstances.deviceId, deviceRowId));
        if (Number(total) >= MAX_INSTANCES_PER_DEVICE) {
          return { error: "too_many_instances" as const };
        }
      }

      await tx
        .insert(deviceAppInstances)
        .values({
          deviceId: deviceRowId,
          teamId: team.teamId,
          tag,
          routes,
          labels: instanceLabels,
          lastSeenAt: now,
          updatedAt: now,
        })
        .onConflictDoUpdate({
          target: [deviceAppInstances.deviceId, deviceAppInstances.tag],
          set: {
            teamId: team.teamId,
            routes,
            labels: instanceLabels,
            lastSeenAt: now,
            updatedAt: now,
          },
        });

      return { error: null };
    });
  } catch (error) {
    if (error instanceof AccountDeletionMutationBlockedError) {
      return jsonResponse({ error: "account_deletion_in_progress" }, 409);
    }
    throw error;
  }

  if (registered.error === "device_not_owned") {
    return jsonResponse({ error: "device_not_owned" }, 403);
  }
  if (registered.error === "too_many_devices") {
    return jsonResponse({ error: "too_many_devices" }, 429);
  }
  if (registered.error === "too_many_instances") {
    return jsonResponse({ error: "too_many_instances" }, 429);
  }
  if (registered.unchanged) recordRegistrationNoOp();

  return jsonResponse({ ok: true, deviceId: deviceUuid, teamId: team.teamId, tag });
}

type DeviceListRow = {
  id: string;
  deviceUuid: string;
  platform: string;
  displayName: string | null;
  labels: Record<string, unknown>;
  lastSeenAt: Date;
};

/**
 * List the team's registered devices and their app instances, so a phone can
 * find the Mac it last paired with and refresh routes on reload.
 */
export async function GET(request: Request): Promise<Response> {
  const rateLimitResponse = await enforceDeviceRegistryIngressLimit(request);
  if (rateLimitResponse) return rateLimitResponse;
  let user: Awaited<ReturnType<typeof verifyRequest>>;
  try {
    user = await verifyRequestFromSnapshot(request, {
      requestedTeamId: requestedVmTeamIdFromRequest(request),
    });
  } catch (error) {
    return authProviderErrorResponse(error, "devices.get.auth");
  }
  if (!user) return unauthorized();

  const team = resolveTeam(request, user);
  if (!team.ok) return team.response;

  const db = cloudDb();

  const deviceRows = (await db
    .select({
      id: devices.id,
      deviceUuid: devices.deviceUuid,
      platform: devices.platform,
      displayName: devices.displayName,
      labels: devices.labels,
      lastSeenAt: devices.lastSeenAt,
    })
    .from(devices)
    .where(eq(devices.teamId, team.teamId))
    .orderBy(desc(devices.lastSeenAt))) as DeviceListRow[];

  const instanceRows = await db
    .select({
      deviceId: deviceAppInstances.deviceId,
      tag: deviceAppInstances.tag,
      routes: deviceAppInstances.routes,
      labels: deviceAppInstances.labels,
      lastSeenAt: deviceAppInstances.lastSeenAt,
    })
    .from(deviceAppInstances)
    .where(eq(deviceAppInstances.teamId, team.teamId))
    .orderBy(desc(deviceAppInstances.lastSeenAt));

  const instancesByDevice = new Map<string, typeof instanceRows>();
  for (const row of instanceRows) {
    const list = instancesByDevice.get(row.deviceId) ?? [];
    list.push(row);
    instancesByDevice.set(row.deviceId, list);
  }

  const devicesPayload = deviceRows.map((device) => ({
    // The phone matches its stored `macDeviceID` (the cmux device UUID) against
    // this, so expose `deviceUuid`, not the internal surrogate row id.
    deviceId: device.deviceUuid,
    platform: device.platform,
    displayName: device.displayName,
    labels: device.labels,
    lastSeenAt: device.lastSeenAt.toISOString(),
    instances: (instancesByDevice.get(device.id) ?? []).map((instance) => ({
      tag: instance.tag,
      routes: sanitizeServerPublishedRoutes(
        Array.isArray(instance.routes) ? instance.routes : [],
      ),
      labels: instance.labels,
      lastSeenAt: instance.lastSeenAt.toISOString(),
    })),
  }));

  const response = jsonResponse({ teamId: team.teamId, devices: filterDiscoverableDevices(devicesPayload) });
  response.headers.set("Cache-Control", "private, no-store");
  return response;
}

/** Withdraw one owned native app instance without deleting its device or siblings. */
export async function PATCH(request: Request): Promise<Response> {
  const rateLimitResponse = await enforceDeviceRegistryIngressLimit(request);
  if (rateLimitResponse) return rateLimitResponse;
  let user: Awaited<ReturnType<typeof verifyRequest>>;
  try {
    user = await verifyRequest(request, {
      requestedTeamId: requestedVmTeamIdFromRequest(request),
      allowCookie: false,
    });
  } catch (error) {
    return authProviderErrorResponse(error, "devices.patch.auth");
  }
  if (!user) return unauthorized();
  const team = resolveTeam(request, user);
  if (!team.ok) return team.response;
  const body = await readBoundedJson(request);
  if (!body.ok) return jsonResponse({ error: "invalid_request" }, body.status);
  const deviceUuid = trimmedString(body.value.deviceId).toLowerCase();
  const tag = trimmedString(body.value.tag);
  if (!UUID_RE.test(deviceUuid)) return jsonResponse({ error: "invalid_device_id" }, 400);
  if (!tag || tag.length > MAX_TAG_LENGTH) return jsonResponse({ error: "invalid_tag" }, 400);

  return Effect.runPromise(withdrawDeviceInstance({
    deviceUuid,
    tag,
    teamId: team.teamId,
    userId: user.id,
  }).pipe(Effect.match({
    // Withdrawal is idempotent. A caller with no such device in this team has
    // nothing published there, which is the state it asked for. Every build
    // on a Mac shares one device id, so a second account on that Mac reaches
    // this case; shipped clients repeat a non-2xx withdrawal on every status
    // tick, and the old 403 cost one Stack verification per tick forever.
    onSuccess: (result) => jsonResponse({ ok: true, withdrawn: result.kind === "withdrawn" }),
    onFailure: (error) => error instanceof AccountDeletionMutationBlockedError
      ? jsonResponse({ error: "account_deletion_in_progress" }, 409)
      : jsonResponse({ error: "internal_error" }, 500),
  })));
}

/**
 * Unregister a device (e.g. when the user forgets/decommissions a Mac). Removes
 * the machine row and cascades its app instances. Team-scoped so a caller can
 * only delete devices in a team they belong to.
 */
export async function DELETE(request: Request): Promise<Response> {
  const rateLimitResponse = await enforceDeviceRegistryIngressLimit(request);
  if (rateLimitResponse) return rateLimitResponse;
  let user: Awaited<ReturnType<typeof verifyRequest>>;
  try {
    // Unregistering a device removes a row other members of the team can see,
    // so it verifies live rather than trusting an identity snapshot that could
    // be up to a TTL behind a team removal. It is user-initiated and rare.
    user = await verifyRequest(request, {
      requestedTeamId: requestedVmTeamIdFromRequest(request),
      allowCookie: false,
    });
  } catch (error) {
    return authProviderErrorResponse(error, "devices.delete.auth");
  }
  if (!user) return unauthorized();

  const team = resolveTeam(request, user);
  if (!team.ok) return team.response;

  const body = await readBoundedJson(request);
  if (!body.ok) return jsonResponse({ error: "invalid_request" }, body.status);

  const deviceUuid = trimmedString(body.value.deviceId).toLowerCase();
  if (!UUID_RE.test(deviceUuid)) {
    return jsonResponse({ error: "invalid_device_id" }, 400);
  }

  // Delete only the caller's own row for this device in this team. Scoping by
  // userId (not just team) mirrors the POST ownership guard, so a co-member who
  // sees the device UUID via GET cannot remove another member's registered Mac
  // and break their phone reconnect. Never touches another team's row for the
  // same physical Mac.
  const db = cloudDb();
  const deletedRows = await db
    .delete(devices)
    .where(
      and(
        eq(devices.deviceUuid, deviceUuid),
        eq(devices.teamId, team.teamId),
        eq(devices.userId, user.id),
      ),
    )
    .returning({ id: devices.id });

  // Report whether a row was actually removed. The delete is intentionally a
  // no-op (not an error) when the device does not exist or belongs to another
  // member, but the CLI needs `deleted` to avoid printing success when nothing
  // was removed (e.g. `cmux remotes remove <not-owned-uuid>`).
  return jsonResponse({ ok: true, deleted: deletedRows.length });
}
