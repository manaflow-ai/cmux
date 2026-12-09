// cmux device presence service — worker entry.
//
// Routes (all JSON unless noted):
//   GET  /healthz                         liveness, no auth
//   POST /v1/presence/heartbeat           announce an app instance (15s cadence)
//   GET  /v1/presence/snapshot            one-shot presence map
//   GET  /v1/presence/subscribe           WebSocket upgrade or SSE stream:
//                                         snapshot first, then online/offline/seen
//   GET  /v1/connectivity/subscribe       quiet account route-revision stream
//   POST /v1/connectivity/invalidate      publish one account route revision
//   GET  /v1/control/socket               account control-plane WebSocket:
//                                         revisioned directory/hint/pass facts
//   POST /v1/control/devices/revoke       flip one device's revoked flag
//                                         ({endpointId, revoked}); the DO
//                                         broadcasts, closes that device's
//                                         sockets, and refuses its mints
//   POST /v1/replies                      park one phone inline-notification reply
//   GET  /v1/replies?macDeviceId=…        pending replies for one Mac
//   POST /v1/replies/ack                  remove processed replies
//   POST /v1/sync/vms                     backend-only Cloud machine list
//                                         publication ({teamId, ops}); the
//                                         DO broadcasts `vms` sync deltas
//   GET  /releases/v1/socket?feed=<id>    PUBLIC release push WebSocket: the
//                                         newest build of one allowlisted
//                                         appcast, then one frame per new build
//   POST /releases/v1/poke?feed=<id>      PUBLIC: re-read that appcast (coalesced)
//   GET  /releases/v1/latest?feed=<id>    PUBLIC: the current release frame
//   cron (every minute)                   pokes every release feed (self-heal)
//
// Auth on every /v1 route: `Authorization: Bearer <Stack access token>` plus
// optional `X-Cmux-Team-Id` / `?teamId=` team scoping, verified in auth.ts the
// same way web/app/api verifies native callers. The worker resolves the team,
// derives the per-team Durable Object from the VERIFIED team id, and forwards;
// the DO never sees unauthenticated input. The /releases/v1 routes are the one
// exception: public, carrying only what the public appcasts already show
// (releaseFeedRoute.ts).

import {
  bearerToken,
  cacheDeadline,
  requestedTeamIdFromRequest,
  resolveTeamId,
  tokenExpiryMs,
  verifyRequest,
  type AuthedUser,
  type AuthEnv,
} from "./auth";
import { MAX_SUBSCRIBE_AGE_MS, TeamPresence } from "./do";
import { AccountControlPlane, type ControlPlaneEnv } from "./controlPlaneDo";
import { MAX_CONTROL_SOCKET_AGE_MS, parseRevocationRequest } from "./controlPlane";
import {
  isConnectivityPublisherAuthorized,
  isVmsPublisherAuthorized,
  parseConnectivityInvalidation,
  parseHeartbeat,
  readBoundedJson,
} from "./validate";
import { MAX_PAIRED_MAC_BACKUP_BYTES, normalizeClientScope, parsePairedMacBackup } from "./syncPairedMacs";
import { MAX_VM_PUBLISH_BYTES, parseVmPublish } from "./syncVms";
import {
  MAX_PHONE_REPLY_BODY_BYTES,
  parsePhoneReply,
  parsePhoneReplyAck,
  parsePhoneReplyTarget,
} from "./replies";
import {
  MAX_LEGACY_PHONE_REPLY_BODY_BYTES,
  parseLegacyPhoneReply,
  parseLegacyPhoneReplyAck,
} from "./legacyReplies";
import { captureSentryException } from "./sentry";
import { rateLimitedJson } from "./retryAfterResponse";
import { WorkspacePresence } from "./workspacePresenceDo";
import { workspacePresenceRoute } from "./workspacePresenceRoute";
import { ReleaseFeed } from "./releaseFeedDo";
import { RELEASE_ROUTE_PREFIX, pokeAllReleaseFeeds, releaseFeedRoute } from "./releaseFeedRoute";

export { TeamPresence, AccountControlPlane, WorkspacePresence, ReleaseFeed };

export interface Env extends AuthEnv, ControlPlaneEnv {
  TEAM_PRESENCE: DurableObjectNamespace<TeamPresence>;
  ACCOUNT_CONTROL_PLANE: DurableObjectNamespace<AccountControlPlane>;
  WORKSPACE_PRESENCE: DurableObjectNamespace<WorkspacePresence>;
  RELEASE_FEED: DurableObjectNamespace<ReleaseFeed>;
  CONNECTIVITY_INVALIDATION_SECRET?: string;
  /** Service secret for `POST /v1/sync/vms`; must equal the web backend's
   * `CMUX_PRESENCE_VMS_PUBLISHER_SECRET`. */
  VMS_PUBLISHER_SECRET?: string;
}

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json" },
  });
}

function unauthorized(): Response {
  return json({ error: "unauthorized" }, 401);
}

/** The account-scoped connectivity DO: one instance per Stack user, owning the
 * account's live subscriber sockets AND its phone reply inbox, so a nudge and
 * the sockets it targets can never disagree about which object owns them. */
function connectivityStub(env: Env, userId: string): DurableObjectStub<TeamPresence> {
  return env.TEAM_PRESENCE.get(env.TEAM_PRESENCE.idFromName(`connectivity:user:${userId}`));
}

/** The account-scoped device presence room behind My Devices: one instance per
 * Stack user, fed by every heartbeat that user sends (whatever team it names)
 * and read by `/v1/presence/subscribe?scope=account`. Only the verified user's
 * own heartbeats reach it, so it can never list another account's device, and
 * a device stays visible whichever team each client has selected. */
function userDevicesStub(env: Env, userId: string): DurableObjectStub<TeamPresence> {
  return env.TEAM_PRESENCE.get(env.TEAM_PRESENCE.idFromName(`devices:user:${userId}`));
}

async function resolveTeamOr403(
  request: Request,
  env: Env,
): Promise<
  | { ok: true; teamId: string; user: AuthedUser; stub: DurableObjectStub<TeamPresence> }
  | { ok: false; response: Response }
> {
  const user = await verifyRequest(request, env);
  if (!user) return { ok: false, response: unauthorized() };
  const team = resolveTeamId(requestedTeamIdFromRequest(request), user);
  if (!team.ok) return { ok: false, response: json({ error: "team_not_found" }, 403) };
  const stub = env.TEAM_PRESENCE.get(env.TEAM_PRESENCE.idFromName(team.teamId));
  return { ok: true, teamId: team.teamId, user, stub };
}

const worker = {
  async fetch(request: Request, env: Env, ctx?: ExecutionContext): Promise<Response> {
    const url = new URL(request.url);

    if (url.pathname === "/healthz") {
      return json({ ok: true, service: "cmux-presence" });
    }

    if (url.pathname.startsWith(RELEASE_ROUTE_PREFIX)) {
      return releaseFeedRoute(request, env);
    }

    if (url.pathname === "/v1/workspace-presence") {
      return workspacePresenceRoute(request, env);
    }

    if (url.pathname === "/v1/connectivity/subscribe") {
      if (request.method !== "GET") return json({ error: "method_not_allowed" }, 405);
      const user = await verifyRequest(request, env);
      if (!user) return unauthorized();
      const token = bearerToken(request);
      const expiresAt = cacheDeadline(
        Date.now(),
        token ? tokenExpiryMs(token) : null,
        MAX_SUBSCRIBE_AGE_MS,
      );
      const headers = new Headers(request.headers);
      headers.set("x-connectivity-account-id", user.id);
      headers.set("x-presence-expires-at", String(Math.floor(expiresAt)));
      const stub = connectivityStub(env, user.id);
      return stub.fetch(new Request(request.url, { method: "GET", headers }));
    }

    if (url.pathname === "/v1/control/socket") {
      // Account control plane: one WebSocket carrying revisioned facts
      // (directory, hint updates, relay passes). Auth is checked on the
      // WebSocket upgrade here, and the DO is derived from the VERIFIED user
      // id. The worker forwards the verified token's expiry, capped at 15
      // minutes, so the DO can end the socket and require a fresh upgrade.
      // The DO keeps only this connection's bearer for upstream broker calls.
      if (request.method !== "GET") return json({ error: "method_not_allowed" }, 405);
      if (request.headers.get("upgrade")?.toLowerCase() !== "websocket") {
        return json({ error: "websocket_required" }, 400);
      }
      const namespace = request.headers.get("x-cmux-app-namespace")?.trim();
      if (namespace && !/^[A-Za-z0-9._:-]{1,255}$/.test(namespace)) {
        return json({ error: "invalid_client_namespace" }, 400);
      }
      // The socket mints relay credentials: never from a cached success.
      const user = await verifyRequest(request, env, { fresh: true });
      if (!user) return unauthorized();
      const token = bearerToken(request);
      const expiresAt = cacheDeadline(
        Date.now(),
        token ? tokenExpiryMs(token) : null,
        MAX_CONTROL_SOCKET_AGE_MS,
      );
      const headers = new Headers(request.headers);
      headers.set("x-control-account-id", user.id);
      headers.set("x-control-expires-at", String(Math.floor(expiresAt)));
      const stub = env.ACCOUNT_CONTROL_PLANE.get(
        env.ACCOUNT_CONTROL_PLANE.idFromName(`control:user:${user.id}`),
      );
      return stub.fetch(new Request(request.url, { method: "GET", headers }));
    }

    if (url.pathname === "/v1/control/devices/revoke") {
      // Account-owner device revocation. Same Stack bearer verification as the
      // control-plane socket route; the target DO is derived from the VERIFIED
      // user id, the forwarded headers are rebuilt from scratch, and only the
      // strict-parsed body travels — a client-supplied account id has no
      // channel here.
      if (request.method !== "POST") return json({ error: "method_not_allowed" }, 405);
      const user = await verifyRequest(request, env, { fresh: true });
      if (!user) return unauthorized();
      const body = await readBoundedJson(request, 1_024);
      if (!body.ok) return json({ error: "invalid_request" }, body.status);
      const parsed = parseRevocationRequest(body.value);
      if (parsed === null) return json({ error: "invalid_request" }, 400);
      const headers = new Headers();
      headers.set("x-control-account-id", user.id);
      headers.set("content-type", "application/json");
      const stub = env.ACCOUNT_CONTROL_PLANE.get(
        env.ACCOUNT_CONTROL_PLANE.idFromName(`control:user:${user.id}`),
      );
      return stub.fetch(new Request(request.url, {
        method: "POST",
        headers,
        body: JSON.stringify(parsed),
      }));
    }

    if (url.pathname === "/v1/connectivity/invalidate") {
      if (request.method !== "POST") return json({ error: "method_not_allowed" }, 405);
      if (!await isConnectivityPublisherAuthorized(
        request,
        env.CONNECTIVITY_INVALIDATION_SECRET,
      )) return unauthorized();
      const user = await verifyRequest(request, env);
      if (!user) return unauthorized();
      const body = await readBoundedJson(request, 1_024);
      if (!body.ok) return json({ error: "invalid_request" }, body.status);
      const parsed = parseConnectivityInvalidation(body.value);
      if (!parsed.ok) return json({ error: parsed.error }, 400);
      const stub = connectivityStub(env, user.id);
      return json(await stub.invalidateConnectivity(
        user.id,
        parsed.invalidation.revision,
      ));
    }

    // Phone reply inbox: the phone parks an inline notification reply with one
    // authenticated POST; the Mac fetches and acks over the same account scope.
    // All three routes use the account's connectivity DO instance — the one
    // already holding the account's live WebSockets — so the enqueue nudge and
    // the sockets can never disagree about which object owns them.
    if (url.pathname === "/v1/replies") {
      const user = await verifyRequest(request, env);
      if (!user) return unauthorized();
      const stub = connectivityStub(env, user.id);
      if (request.method === "POST") {
        const body = await readBoundedJson(request, MAX_LEGACY_PHONE_REPLY_BODY_BYTES);
        if (!body.ok) return json({ error: "invalid_request" }, body.status);
        const parsed = parseLegacyPhoneReply(body.value);
        if (!parsed.ok) return json({ error: parsed.error }, 400);
        const result = await stub.enqueueLegacyPhoneReply(user.id, parsed.reply);
        if (!result.ok) {
          if (result.error === "too_many_pending") return rateLimitedJson({ error: result.error });
          return json({ error: result.error }, 409);
        }
        return json(result);
      }
      if (request.method === "GET") {
        const macDeviceId = url.searchParams.get("macDeviceId")?.trim();
        if (!macDeviceId) {
          return json({ error: "invalid_mac_device_id" }, 400);
        }
        return json({ replies: await stub.listLegacyPhoneReplies(macDeviceId) });
      }
      return json({ error: "method_not_allowed" }, 405);
    }

    if (url.pathname === "/v1/replies/e2e") {
      const user = await verifyRequest(request, env);
      if (!user) return unauthorized();
      const stub = connectivityStub(env, user.id);
      if (request.method === "POST") {
        const body = await readBoundedJson(request, MAX_PHONE_REPLY_BODY_BYTES);
        if (!body.ok) return json({ error: "invalid_request" }, body.status);
        const parsed = parsePhoneReply(body.value, { accountID: user.id });
        if (!parsed.ok) return json({ error: parsed.error }, 400);
        const result = await stub.enqueuePhoneReply(user.id, parsed.reply);
        if (!result.ok) {
          if (result.error === "too_many_pending") return rateLimitedJson({ error: result.error });
          return json({ error: result.error }, result.error === "account_mismatch" ? 403 : 409);
        }
        return json(result);
      }
      if (request.method === "GET") {
        const target = parsePhoneReplyTarget({
          macDeviceId: url.searchParams.get("macDeviceId"),
          macInstanceTag: url.searchParams.get("macInstanceTag"),
          macBuildID: url.searchParams.get("macBuildID"),
        });
        if (!target) return json({ error: "invalid_mac_device_id" }, 400);
        return json({ replies: await stub.listPhoneReplies(target) });
      }
      return json({ error: "method_not_allowed" }, 405);
    }

    if (url.pathname === "/v1/replies/ack") {
      if (request.method !== "POST") return json({ error: "method_not_allowed" }, 405);
      const user = await verifyRequest(request, env);
      if (!user) return unauthorized();
      const body = await readBoundedJson(request, MAX_LEGACY_PHONE_REPLY_BODY_BYTES);
      if (!body.ok) return json({ error: "invalid_request" }, body.status);
      const parsed = parseLegacyPhoneReplyAck(body.value);
      if (!parsed.ok) return json({ error: parsed.error }, 400);
      const stub = connectivityStub(env, user.id);
      return json(await stub.ackLegacyPhoneReplies(parsed.replyIds));
    }

    if (url.pathname === "/v1/replies/e2e/ack") {
      if (request.method !== "POST") return json({ error: "method_not_allowed" }, 405);
      const user = await verifyRequest(request, env);
      if (!user) return unauthorized();
      const body = await readBoundedJson(request, MAX_PHONE_REPLY_BODY_BYTES);
      if (!body.ok) return json({ error: "invalid_request" }, body.status);
      const parsed = parsePhoneReplyAck(body.value);
      if (!parsed.ok || !parsed.target) return json({ error: "invalid_reply_target" }, 400);
      const stub = connectivityStub(env, user.id);
      return json(await stub.ackPhoneReplies(parsed.replyIds, parsed.target));
    }

    if (url.pathname === "/v1/presence/heartbeat") {
      if (request.method !== "POST") return json({ error: "method_not_allowed" }, 405);
      const team = await resolveTeamOr403(request, env);
      if (!team.ok) return team.response;
      const body = await readBoundedJson(request);
      if (!body.ok) return json({ error: "invalid_request" }, body.status);
      const parsed = parseHeartbeat(body.value);
      if (!parsed.ok) return json({ error: parsed.error }, 400);
      // The verified user id rides along so the DO can pin and enforce device
      // ownership (a co-member must not be able to spoof this device).
      // Mirror into the user's device room after the response. Best-effort: the
      // team room's answer stays the response, and the mirror never delays or
      // fails the beat.
      const mirror = userDevicesStub(env, team.user.id)
        .heartbeat(team.user.id, team.user.id, parsed.beat)
        .then((mirrored) => {
          if ("error" in mirrored) {
            console.warn("user devices heartbeat rejected", mirrored.status, mirrored.error);
          }
        })
        .catch((error: unknown) =>
          captureSentryException(env, team.user.id, error, {
            durable_object: "TeamPresence",
            operation: "user_devices_heartbeat",
          }),
        );
      ctx?.waitUntil(mirror);
      const result = await team.stub.heartbeat(team.teamId, team.user.id, parsed.beat);
      if (!ctx) await mirror;
      if ("error" in result) {
        return result.status === 429
          ? rateLimitedJson({ error: result.error })
          : json({ error: result.error }, result.status);
      }
      return json(result);
    }

    if (url.pathname === "/v1/sync/paired-macs") {
      // The per-user saved-host backup. Both directions are scoped to the
      // verified user (passed to the DO, never client input):
      //   POST  back up the caller's saved-host list (upsert/delete ops)
      //   GET   read it back (the sign-in restore path on a fresh install)
      const team = await resolveTeamOr403(request, env);
      if (!team.ok) return team.response;
      const rawClientScope = request.headers.get("x-cmux-client-scope");
      const trimmedClientScope = rawClientScope?.trim() ?? "";
      if (trimmedClientScope && normalizeClientScope(trimmedClientScope) === null) {
        return json({ error: "invalid_client_scope" }, 400);
      }
      const clientScope = trimmedClientScope || null;
      // Both responses echo the VERIFIED resolved team (never client input
      // passed through) so the phone can persist which per-team DO its
      // records were actually stored in: a nil-team request is resolved
      // server-side, and the client needs that resolution to route a later
      // delete tombstone to the same backup instead of re-resolving nil at
      // delete time (which can drift to a different team's DO).
      if (request.method === "GET") {
        return json(await team.stub.listPairedMacs(team.teamId, team.user.id, clientScope));
      }
      if (request.method !== "POST") return json({ error: "method_not_allowed" }, 405);
      // A full backup reconcile can far exceed the 16 KiB heartbeat cap, so size
      // the bound to the declared paired-Mac limits instead of dropping it.
      const body = await readBoundedJson(request, MAX_PAIRED_MAC_BACKUP_BYTES);
      if (!body.ok) return json({ error: "invalid_request" }, body.status);
      const parsed = parsePairedMacBackup(body.value);
      if (!parsed.ok) return json({ error: parsed.error }, 400);
      const result = await team.stub.backupPairedMacs(
        team.teamId,
        team.user.id,
        parsed.ops,
        clientScope,
        parsed.expectedRevision,
      );
      if (!result.ok) return json({ error: result.error }, result.status);
      return json(result);
    }

    if (url.pathname === "/v1/sync/vms") {
      // Backend-only Cloud machine list publication. Service-to-service auth
      // only: the web backend (route handlers and cron reconcilers, which
      // have no user bearer) proves itself with the shared publisher secret
      // and names the list scope (`ownerTeamId`) in the body. The DO is
      // derived from that trusted team id exactly like a verified team.
      if (request.method !== "POST") return json({ error: "method_not_allowed" }, 405);
      if (!await isVmsPublisherAuthorized(request, env.VMS_PUBLISHER_SECRET)) return unauthorized();
      const body = await readBoundedJson(request, MAX_VM_PUBLISH_BYTES);
      if (!body.ok) return json({ error: "invalid_request" }, body.status);
      const parsed = parseVmPublish(body.value);
      if (!parsed.ok) return json({ error: parsed.error }, 400);
      const stub = env.TEAM_PRESENCE.get(env.TEAM_PRESENCE.idFromName(parsed.teamId));
      return json(await stub.publishVms(parsed.teamId, parsed.ops));
    }

    if (url.pathname === "/v1/presence/snapshot") {
      if (request.method !== "GET") return json({ error: "method_not_allowed" }, 405);
      const team = await resolveTeamOr403(request, env);
      if (!team.ok) return team.response;
      return new Response(await team.stub.snapshot(team.teamId), {
        headers: { "content-type": "application/json", "cache-control": "private, no-store" },
      });
    }

    if (url.pathname === "/v1/presence/subscribe") {
      if (request.method !== "GET") return json({ error: "method_not_allowed" }, 405);
      // `scope=account` reads the signed-in user's own devices (My Devices),
      // independent of team. Any other value keeps the team-scoped stream.
      let target: { scopeId: string; userId: string; stub: DurableObjectStub<TeamPresence> };
      if (url.searchParams.get("scope") === "account") {
        const user = await verifyRequest(request, env);
        if (!user) return unauthorized();
        target = { scopeId: user.id, userId: user.id, stub: userDevicesStub(env, user.id) };
      } else {
        const team = await resolveTeamOr403(request, env);
        if (!team.ok) return team.response;
        target = { scopeId: team.teamId, userId: team.user.id, stub: team.stub };
      }
      // Forward to the DO with the verified team id and a stream deadline
      // (token expiry capped at MAX_SUBSCRIBE_AGE_MS) so a revoked token or
      // removed member cannot keep an old stream alive indefinitely. Both
      // headers are set from verified values only, never passed through.
      const token = bearerToken(request);
      const expiresAt = cacheDeadline(
        Date.now(),
        token ? tokenExpiryMs(token) : null,
        MAX_SUBSCRIBE_AGE_MS,
      );
      const headers = new Headers(request.headers);
      headers.set("x-presence-team-id", target.scopeId);
      headers.set("x-presence-expires-at", String(Math.floor(expiresAt)));
      // Forward the verified user id so the DO can scope the per-user
      // `pairedMacs` backup collection to its owner. Set from the verified value
      // only, never passed through from the client.
      headers.set("x-presence-user-id", target.userId);
      return target.stub.fetch(new Request(request.url, { method: "GET", headers }));
    }

    return json({ error: "not_found" }, 404);
  },
} satisfies ExportedHandler<Env>;

export default {
  async fetch(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
    try {
      return await worker.fetch(request, env, ctx);
    } catch (error) {
      await captureSentryException(env, "cloudflare-worker", error, {
        durable_object: "worker-router",
        operation: "fetch",
        path: new URL(request.url).pathname,
        method: request.method,
      });
      return json({ error: "internal_error" }, 500);
    }
  },

  // The minute cron (wrangler.toml [triggers]): each tick pokes every release
  // feed once and ends; the feed objects coalesce it with publisher pokes.
  async scheduled(_controller: ScheduledController, env: Env, ctx: ExecutionContext): Promise<void> {
    ctx.waitUntil(pokeAllReleaseFeeds(env));
  },
} satisfies ExportedHandler<Env>;
