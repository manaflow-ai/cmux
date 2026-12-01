/**
 * HTTP surface of SSH remotes (SshRemotes.ts, docs/ssh-remotes.md).
 *
 * Management (JSON, this engine's own credentials with full-control scopes):
 *   GET  /api/cmux/ssh/hosts                 hosts from ~/.ssh/config and known_hosts
 *   POST /api/cmux/ssh/resolve     {alias}   ssh -G resolution of an alias
 *   POST /api/cmux/ssh/ensure      {target, pair?}  copy the bundle, start, tunnel, pair
 *   POST /api/cmux/ssh/disconnect  {target}  stop the server this engine started, forget the host
 *   GET  /api/cmux/ssh/remotes               saved remotes
 *
 * Proxy: /api/cmux/ssh/remotes/<key>/<path> forwards HTTP and WebSocket requests to the remote
 * engine over the SSH tunnel and adds the remote bearer token this engine holds. A client uses
 * `<this engine>/api/cmux/ssh/remotes/<key>/` as the remote environment's base URL.
 */
import {
  AuthEnvironmentMaintainScope,
  AuthFilesystemWriteScope,
  AuthOrchestrationOperateScope,
  AuthOrchestrationReadScope,
  AuthProvidersManageScope,
  AuthSettingsWriteScope,
  AuthTerminalOperateScope,
  DesktopSshEnvironmentTargetSchema,
} from "@cmux-engine/contracts";
import * as ByteSize from "effect/ByteSize";
import * as Effect from "effect/Effect";
import * as Option from "effect/Option";
import * as Schema from "effect/Schema";
import {
  HttpClient,
  HttpClientRequest,
  HttpMethod,
  HttpRouter,
  HttpServerRequest,
  HttpServerResponse,
} from "effect/http";
import * as HttpIncomingMessage from "effect/http/HttpIncomingMessage";
import * as Socket from "effect/socket/Socket";
import * as NodeHttpServerRequest from "@effect/platform-node/NodeHttpServerRequest";

import * as EnvironmentAuth from "../auth/EnvironmentAuth.ts";
import { upstreamWebSocketConstructor } from "../device/DeviceHubProxy.ts";
import { requestUrl } from "../requestUrl.ts";
import { SSH_REMOTES_ROUTE_PREFIX, type SshRemoteError, SshRemotes } from "./SshRemotes.ts";

// A remote machine runs agents with full access there, so only a client with full control of
// this engine may add one or reach one.
const REQUIRED_SCOPES = [
  AuthOrchestrationReadScope,
  AuthOrchestrationOperateScope,
  AuthEnvironmentMaintainScope,
  AuthSettingsWriteScope,
  AuthProvidersManageScope,
  AuthTerminalOperateScope,
  AuthFilesystemWriteScope,
] as const;

const NO_STORE = { "cache-control": "no-store" };

const jsonError = (status: number, reason: string, message: string) =>
  HttpServerResponse.jsonUnsafe({ error: { reason, message } }, { status, headers: NO_STORE });

const errorResponse = (error: SshRemoteError) =>
  jsonError(
    error.reason === "not-found" ? 404 : error.reason === "internal" ? 500 : 502,
    error.reason,
    error.message,
  );

/**
 * This engine's own credentials: a `wsTicket` (WebSocket clients), else the Authorization header
 * or session cookie. A proxied WebSocket may carry a ticket the remote engine issued (the client
 * asked the remote for one through this proxy); that ticket fails here, so the header is tried
 * next, as the cmux app's bridge sends it.
 */
const authenticateOwner = Effect.gen(function* () {
  const request = yield* HttpServerRequest.HttpServerRequest;
  const serverAuth = yield* EnvironmentAuth.EnvironmentAuth;
  const session = yield* serverAuth.authenticateWebSocketUpgrade(request, "rpc").pipe(
    Effect.catch((error) =>
      request.headers.authorization === undefined && request.headers.cookie === undefined
        ? Effect.fail(error)
        : serverAuth.authenticateHttpRequest(request),
    ),
    Effect.option,
  );
  if (Option.isNone(session))
    return jsonError(401, "unauthorized", "Sign in to this engine first.");
  const missing = REQUIRED_SCOPES.filter((scope) => !session.value.scopes.includes(scope));
  if (missing.length > 0) {
    return jsonError(
      403,
      "forbidden",
      `Remote machines need full control (missing ${missing.join(", ")}).`,
    );
  }
  return null;
});

const readBody = Effect.fn("readBody")(function* <A, E>(
  decode: (input: unknown) => Effect.Effect<A, E>,
) {
  const request = yield* HttpServerRequest.HttpServerRequest;
  const json = yield* request.json.pipe(
    Effect.provideService(HttpIncomingMessage.MaxBodySize, ByteSize.bytes(64 * 1024)),
  );
  return yield* decode(json);
}, Effect.option);

const EnsureBody = Schema.decodeUnknownEffect(
  Schema.Struct({
    target: DesktopSshEnvironmentTargetSchema,
    pair: Schema.optionalKey(Schema.Boolean),
  }),
);
const TargetBody = Schema.decodeUnknownEffect(
  Schema.Struct({ target: DesktopSshEnvironmentTargetSchema }),
);
const ResolveBody = Schema.decodeUnknownEffect(Schema.Struct({ alias: Schema.String }));

const guarded = Effect.fn("guarded")(function* <E, R>(
  handler: Effect.Effect<HttpServerResponse.HttpServerResponse, E, R>,
) {
  const denied = yield* authenticateOwner;
  if (denied !== null) return denied;
  return yield* handler;
});

const badRequest = jsonError(400, "bad-request", "The request body is not valid.");

const hostsHandler = guarded(
  Effect.gen(function* () {
    const remotes = yield* SshRemotes;
    return yield* remotes.discoverHosts.pipe(
      Effect.map((hosts) => HttpServerResponse.jsonUnsafe(hosts, { headers: NO_STORE })),
      Effect.catch((error) => Effect.succeed(jsonError(500, "internal", error.message))),
    );
  }),
);

const resolveHandler = guarded(
  Effect.gen(function* () {
    const body = yield* readBody(ResolveBody);
    if (Option.isNone(body)) return badRequest;
    const remotes = yield* SshRemotes;
    const target = yield* remotes.resolveHost(body.value.alias.trim());
    return HttpServerResponse.jsonUnsafe(target, { headers: NO_STORE });
  }),
);

const ensureHandler = guarded(
  Effect.gen(function* () {
    const body = yield* readBody(EnsureBody);
    if (Option.isNone(body)) return badRequest;
    const remotes = yield* SshRemotes;
    return yield* remotes.ensure(body.value.target, { pair: body.value.pair === true }).pipe(
      Effect.map((ensured) => HttpServerResponse.jsonUnsafe(ensured, { headers: NO_STORE })),
      Effect.catchTag("SshRemoteError", (error) => Effect.succeed(errorResponse(error))),
    );
  }),
);

const disconnectHandler = guarded(
  Effect.gen(function* () {
    const body = yield* readBody(TargetBody);
    if (Option.isNone(body)) return badRequest;
    const remotes = yield* SshRemotes;
    return yield* remotes.disconnect(body.value.target).pipe(
      Effect.as(HttpServerResponse.empty({ status: 204, headers: NO_STORE })),
      Effect.catchTag("SshRemoteError", (error) => Effect.succeed(errorResponse(error))),
    );
  }),
);

const listHandler = guarded(
  Effect.gen(function* () {
    const remotes = yield* SshRemotes;
    return HttpServerResponse.jsonUnsafe(yield* remotes.list, { headers: NO_STORE });
  }),
);

// ---------- proxy ----------

const DROPPED_REQUEST_HEADERS = new Set([
  "host",
  "connection",
  "upgrade",
  "sec-websocket-key",
  "sec-websocket-version",
  "sec-websocket-extensions",
  "sec-websocket-protocol",
  "cookie",
  "authorization",
  "dpop",
  "content-length",
  "accept-encoding",
  "origin",
  "x-forwarded-proto",
  "x-forwarded-for",
  "x-forwarded-host",
]);

const DROPPED_RESPONSE_HEADERS = new Set([
  "content-encoding",
  "transfer-encoding",
  "connection",
  // The body is re-streamed; a stale length would cut it or hang the client.
  "content-length",
  // The remote's session cookie must never land on this engine's origin.
  "set-cookie",
  "clear-site-data",
]);

const forwardHeaders = (request: HttpServerRequest.HttpServerRequest, bearerToken: string) => {
  const headers: Record<string, string> = {};
  for (const [name, value] of Object.entries(request.headers)) {
    if (DROPPED_REQUEST_HEADERS.has(name) || value === undefined) continue;
    headers[name] = value;
  }
  headers.authorization = `Bearer ${bearerToken}`;
  return headers;
};

const pumpFrames =
  /* Frame pumping runs continuously; a span per frame stream adds no diagnostic value. */
  Effect.fnUntraced(function* (source: Socket.Socket, sink: Socket.Writer) {
    const { pull } = yield* source.reader;
    while (true) {
      yield* sink.writeAll(yield* pull);
    }
  });

const proxyWebSocket = Effect.fn("SshRemotesProxy.webSocket")(function* (
  request: HttpServerRequest.HttpServerRequest,
  upstreamUrl: string,
  headers: Readonly<Record<string, string>>,
) {
  const transport = NodeHttpServerRequest.toIncomingMessage(request).socket;
  const protocols = (request.headers["sec-websocket-protocol"] ?? "")
    .split(",")
    .map((protocol) => protocol.trim())
    .filter((protocol) => protocol.length > 0);
  const client = yield* request.upgrade;
  const upstream = yield* Socket.makeWebSocket(upstreamUrl, {
    openTimeout: "10 seconds",
    ...(protocols.length > 0 ? { protocols } : {}),
    headers: { ...headers },
  }).pipe(Effect.provide(upstreamWebSocketConstructor));
  yield* Effect.scoped(
    Effect.gen(function* () {
      const writeToClient = yield* client.writer;
      const writeToUpstream = yield* upstream.writer;
      return yield* Effect.raceFirst(
        pumpFrames(upstream, writeToClient),
        pumpFrames(client, writeToUpstream),
      );
    }),
  ).pipe(
    Effect.onInterrupt(() => Effect.sync(() => transport.destroy())),
    Effect.ignoreCause,
  );
  return HttpServerResponse.empty();
});

const proxyHttp = Effect.fn("SshRemotesProxy.http")(function* (
  request: HttpServerRequest.HttpServerRequest,
  upstreamUrl: string,
  headers: Readonly<Record<string, string>>,
) {
  const httpClient = HttpClient.withScope(yield* HttpClient.HttpClient);
  const method = request.method;
  if (!HttpMethod.isHttpMethod(method)) {
    return HttpServerResponse.text("Method Not Allowed", { status: 405 });
  }
  const upstreamRequest = HttpClientRequest.make(method)(upstreamUrl).pipe(
    HttpClientRequest.setHeaders(headers),
    method === "GET" || method === "HEAD"
      ? (self) => self
      : HttpClientRequest.bodyStream(request.stream, {
          contentType: request.headers["content-type"],
        }),
  );
  const response = yield* httpClient.execute(upstreamRequest);
  const responseHeaders: Record<string, string> = {};
  for (const [name, value] of Object.entries(response.headers)) {
    if (DROPPED_RESPONSE_HEADERS.has(name) || value === undefined) continue;
    responseHeaders[name] = value;
  }
  // This engine's compression middleware must not re-encode a streamed proxy body.
  responseHeaders["cache-control"] =
    `${responseHeaders["cache-control"] ?? "no-store"}, no-transform`;
  return HttpServerResponse.stream(response.stream, {
    status: response.status,
    headers: responseHeaders,
    ...(responseHeaders["content-type"] ? { contentType: responseHeaders["content-type"] } : {}),
  });
});

const PROXY_PREFIX = `${SSH_REMOTES_ROUTE_PREFIX}/remotes/`;

const proxyHandler = Effect.gen(function* () {
  const request = yield* HttpServerRequest.HttpServerRequest;
  const url = requestUrl(request);
  if (Option.isNone(url)) return HttpServerResponse.text("Bad Request", { status: 400 });
  const rest = url.value.pathname.slice(PROXY_PREFIX.length);
  const slash = rest.indexOf("/");
  const key = slash < 0 ? rest : rest.slice(0, slash);
  if (!/^[0-9a-f]{16}$/u.test(key)) return jsonError(404, "not-found", "Unknown remote machine.");
  const remotePath = slash < 0 ? "/" : rest.slice(slash);
  const denied = yield* authenticateOwner;
  if (denied !== null) return denied;
  const remotes = yield* SshRemotes;
  const upstream = yield* remotes.upstream(key).pipe(
    Effect.map((success) => ({ ok: true as const, success })),
    Effect.catchTag("SshRemoteError", (failure) => Effect.succeed({ ok: false as const, failure })),
  );
  if (!upstream.ok) return errorResponse(upstream.failure);
  // This engine's ticket authenticated the request; the remote gets the bearer token instead.
  const search = new URLSearchParams(url.value.search);
  search.delete("wsTicket");
  search.delete("dpop");
  const query = search.size > 0 ? `?${search.toString()}` : "";
  const upstreamUrl = new URL(`${remotePath.slice(1)}${query}`, upstream.success.httpBaseUrl);
  const headers = forwardHeaders(request, upstream.success.bearerToken);
  if (request.headers.upgrade?.toLowerCase() === "websocket") {
    upstreamUrl.protocol = "ws:";
    return yield* proxyWebSocket(request, upstreamUrl.toString(), headers);
  }
  return yield* proxyHttp(request, upstreamUrl.toString(), headers).pipe(
    Effect.catch((error) =>
      remotes
        .forget(key)
        .pipe(
          Effect.as(
            jsonError(502, "unreachable", `The remote machine did not answer: ${String(error)}`),
          ),
        ),
    ),
  );
});

/**
 * Route handlers read the one `SshRemotes` this layer is built with (tunnels and remote tokens
 * live in it), so it is resolved once here instead of per request.
 */
export const layer = HttpRouter.addAll(
  Effect.gen(function* () {
    const remotes = yield* SshRemotes;
    const provide = <E, R>(handler: Effect.Effect<HttpServerResponse.HttpServerResponse, E, R>) =>
      Effect.provideService(handler, SshRemotes, remotes);
    return [
      HttpRouter.route("GET", `${SSH_REMOTES_ROUTE_PREFIX}/hosts`, provide(hostsHandler)),
      HttpRouter.route("POST", `${SSH_REMOTES_ROUTE_PREFIX}/resolve`, provide(resolveHandler)),
      HttpRouter.route("POST", `${SSH_REMOTES_ROUTE_PREFIX}/ensure`, provide(ensureHandler)),
      HttpRouter.route(
        "POST",
        `${SSH_REMOTES_ROUTE_PREFIX}/disconnect`,
        provide(disconnectHandler),
      ),
      HttpRouter.route("GET", `${SSH_REMOTES_ROUTE_PREFIX}/remotes`, provide(listHandler)),
      HttpRouter.route("*", `${PROXY_PREFIX}*`, provide(proxyHandler)),
    ];
  }),
);
