/**
 * Raw provider transport for the snapshot and terminal clients: JSON requests
 * and WebSocket upgrades with the provider key attached. Like live.ts, lint
 * lets only src/upstream/, src/proofs/ and src/index.ts import it. Only the
 * live upstream client modules call this, and only with an upstream id taken from a minted
 * TenantOwnsResource proof (or returned by a create the caller was proven to
 * be allowed). The key never leaves this closure.
 */
import { Effect, Redacted } from "effect";
import { upstreamIdOf, type TenantOwnsResource } from "../proofs/tenant-owns-resource.ts";
import { UpstreamError } from "./client.ts";
import { awaitBackground, BACKGROUND_AFTER_HEADER, BACKGROUND_AFTER_SECS, DEFAULT_BACKGROUND_POLL_MS } from "./live-background.ts";
import { jsonItemsScanner } from "./json-items.ts";
import type { UpstreamConfig } from "./live.ts";
import { timedUpstream } from "./timing.ts";

const MAX_RESPONSE_BYTES = 1024 * 1024;
const MAX_FAILURE_PREFIX_CHARS = 8 * 1024;

/** The provider's create overload answer (429): its infrastructure is overloaded or its start queue timed out. */
export const OVERLOADED_TEXT = /infrastructure\s+overloaded|capacity\s+queue\s+wait\s+expired/i;
/**
 * The provider's answer when the tenant's private network (VPC) has no address for one more VM. Seen verbatim in
 * production 2026-11-28 01:26-04:19Z from prime-interface's direct create with `vpcs:[{vpcId}]`:
 * "409 conflict: no free addresses in 10.166.100.0/24". The other phrasings cover the same exhaustion in other words.
 */
export const NETWORK_FULL_TEXT =
  /no\s+free\s+(?:ip\s+)?addresses|(?:private\s+network|vpc|subnet)\b[^\n]{0,60}\b(?:is\s+full|exhausted|out\s+of\s+(?:ip\s+)?addresses)/i;

/** Read only enough of a failed create response to classify known capacity answers; never keeps the text. */
const createFailureKind = async (response: Response): Promise<UpstreamError["kind"]> => {
  if (response.body === null) return undefined;
  const reader = response.body.getReader();
  const decoder = new TextDecoder();
  let prefix = "";
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      prefix += decoder.decode(value, { stream: true });
      if (prefix.length >= MAX_FAILURE_PREFIX_CHARS) break;
    }
  } catch {
    return undefined;
  } finally {
    await reader.cancel().catch(() => undefined);
    reader.releaseLock();
  }
  if (NETWORK_FULL_TEXT.test(prefix)) return "network_full";
  if (response.status === 429 && OVERLOADED_TEXT.test(prefix)) return "capacity_overloaded";
  return undefined;
};

/**
 * What one provider call's answers were, for a log line (vm_create): statuses, counts and ms only, never ids, bodies,
 * provider text or the key. `sendStatus` is the first answer's HTTP status ("none": no answer, then `sendError` says
 * whether the call's own timeout cut it or the connection failed), `sendMs` when it came; with background requests,
 * `polls` and `pollFails` count the polls of a 202 and `lastPollStatus` is the last one's status. Staging 2026-11-28
 * 15:14-15:29Z: 45 of 69 creates failed at createMs ~44 s with none of this on their line, so a create the provider
 * held, accepted then never finished, or answered 503 all read the same (cmuxterm-hq#37692).
 */
export interface CallTrail {
  sendStatus?: number | "none";
  sendError?: "timeout" | "network";
  sendMs?: number;
  polls?: number;
  pollFails?: number;
  lastPollStatus?: number | "none";
}

export interface UpstreamHttp {
  /** A JSON request. Resolves with the parsed body, or `null` for an empty (204) response. */
  readonly json: (
    operation: string,
    method: "GET" | "POST" | "PATCH" | "PUT" | "DELETE",
    path: string,
    body?: unknown,
    options?: {
      readonly timeoutMs?: number;
      /**
       * Sends x-freestyle-background-after-secs: a request the provider is still working on after
       * BACKGROUND_AFTER_SECS answers 202, and its stored response is polled until this epoch ms
       * (live-background.ts). Without it, a request held past the provider's edge cut (about 120 s)
       * or `timeoutMs` loses its answer while the provider carries on.
       */
      readonly backgroundUntil?: number;
      /** With `backgroundUntil`: seconds before the provider answers 202 (default BACKGROUND_AFTER_SECS). */
      readonly backgroundAfterSecs?: number;
      /** Filled with what the provider answered (CallTrail), however the call ends. */
      readonly trail?: CallTrail;
    },
  ) => Effect.Effect<unknown, UpstreamError>;
  /**
   * A GET of a JSON object whose `field` is an array of objects, read as it streams in (src/upstream/json-items.ts):
   * resolves with what `keep` returned for each item, in order. The 1 MiB cap of `json` does not apply; each item is
   * capped instead, and so is the whole reply.
   */
  readonly items: <A>(
    operation: string,
    path: string,
    field: string,
    keep: (item: unknown) => A,
    options: { readonly timeoutMs: number; readonly maxItemChars: number; readonly maxChars: number },
  ) => Effect.Effect<ReadonlyArray<A>, UpstreamError>;
  /** A WebSocket upgrade. Resolves with the provider's end of the socket, not yet accepted. */
  readonly upgrade: (operation: string, path: string) => Effect.Effect<WebSocket, UpstreamError>;
}

export function makeUpstreamHttp(config: UpstreamConfig): UpstreamHttp {
  const base = new URL(config.baseUrl);
  if (base.protocol !== "https:" || base.username || base.password || base.search || base.hash || base.pathname !== "/") {
    throw new Error("upstream base URL must be a bare HTTPS origin");
  }
  const send = config.fetch ?? ((request: Request) => fetch(request));
  const timeoutMs = config.timeoutMs ?? 10_000;
  const authorization = () => `Bearer ${Redacted.value(config.apiKey)}`;

  /** A 2xx response (body unread); any other status, or no answer, is an UpstreamError. */
  const request = (
    operation: string,
    method: string,
    path: string,
    init: { readonly body?: unknown; readonly timeoutMs: number; readonly headers?: Record<string, string>; readonly trail?: CallTrail },
  ): Effect.Effect<Response, UpstreamError> =>
    Effect.tryPromise({
      try: async () => {
        const headers: Record<string, string> = {
          ...init.headers,
          authorization: authorization(),
          accept: "application/json",
        };
        if (init.body !== undefined) headers["content-type"] = "application/json";
        const response = await send(
          new Request(new URL(path, base), {
            method,
            headers,
            ...(init.body === undefined ? {} : { body: JSON.stringify(init.body) }),
            redirect: "manual",
            signal: AbortSignal.timeout(init.timeoutMs),
          }),
        );
        if (!response.ok) {
          const kind = operation === "createVm" && (response.status === 429 || response.status === 409)
            ? await createFailureKind(response)
            : undefined;
          if (kind !== undefined) return { ok: false as const, status: response.status, kind };
          await response.body?.cancel();
          return { ok: false as const, status: response.status };
        }
        return { ok: true as const, response };
      },
      catch: (error) => {
        if (init.trail !== undefined) init.trail.sendError = error instanceof Error && error.name === "TimeoutError" ? "timeout" : "network";
        return new UpstreamError({ operation, status: null });
      },
    }).pipe(
      Effect.flatMap((result) =>
        result.ok ? Effect.succeed(result.response) : Effect.fail(new UpstreamError({ operation, status: result.status, ...(result.kind === undefined ? {} : { kind: result.kind }) })),
      ),
    );

  const parse = (operation: string, response: Response): Effect.Effect<unknown, UpstreamError> =>
    Effect.tryPromise({
      try: async () => {
        const bytes = new Uint8Array(await response.arrayBuffer());
        if (bytes.byteLength > MAX_RESPONSE_BYTES) return { ok: false as const, status: response.status };
        if (bytes.byteLength === 0) return { ok: true as const, body: null };
        const parsed: unknown = JSON.parse(new TextDecoder().decode(bytes));
        return { ok: true as const, body: parsed };
      },
      catch: () => new UpstreamError({ operation, status: response.status }),
    }).pipe(
      Effect.flatMap((result) =>
        result.ok ? Effect.succeed(result.body) : Effect.fail(new UpstreamError({ operation, status: result.status })),
      ),
    );

  const json: UpstreamHttp["json"] = (operation, method, path, body, options) => {
    const until = options?.backgroundUntil;
    const trail = options?.trail;
    const startedAt = Date.now();
    const answered = (status: number | "none") => Effect.sync(() => {
      if (trail === undefined) return;
      trail.sendStatus = status;
      trail.sendMs = Date.now() - startedAt;
    });
    const sent = request(operation, method, path, {
      body,
      timeoutMs: options?.timeoutMs ?? timeoutMs,
      ...(until === undefined ? {} : { headers: { [BACKGROUND_AFTER_HEADER]: String(options?.backgroundAfterSecs ?? BACKGROUND_AFTER_SECS) } }),
      ...(trail === undefined ? {} : { trail }),
    }).pipe(
      Effect.tap((response) => answered(response.status)),
      Effect.tapError((error) => answered(error.status ?? "none")),
    );
    const settled = until === undefined ? sent : sent.pipe(Effect.flatMap((response) => response.status === 202
      ? awaitBackground((op, at, init) => request(op, init.method, at, { timeoutMs: init.timeoutMs }), operation, response, base.origin, until, config.backgroundPollMs ?? DEFAULT_BACKGROUND_POLL_MS, config.backgroundOutageMs, trail)
      : Effect.succeed(response)));
    return settled.pipe(Effect.flatMap((response) => parse(operation, response)), timedUpstream);
  };

  const items: UpstreamHttp["items"] = (operation, path, field, keep, options) =>
    Effect.tryPromise({
      try: async () => {
        const response = await send(
          new Request(new URL(path, base), {
            method: "GET",
            headers: { authorization: authorization(), accept: "application/json" },
            redirect: "manual",
            signal: AbortSignal.timeout(options.timeoutMs),
          }),
        );
        if (!response.ok || response.body === null) {
          await response.body?.cancel();
          return { ok: false as const, status: response.status };
        }
        const kept: Array<ReturnType<typeof keep>> = [];
        const scanner = jsonItemsScanner(field, options.maxItemChars, (item) => kept.push(keep(item)));
        const reader = response.body.pipeThrough(new TextDecoderStream()).getReader();
        let chars = 0;
        try {
          for (;;) {
            const chunk = await reader.read();
            if (chunk.done) break;
            chars += chunk.value.length;
            if (chars > options.maxChars) throw new Error("listing too large");
            scanner.feed(chunk.value);
          }
        } catch (error) {
          await reader.cancel().catch(() => undefined);
          throw error;
        } finally {
          reader.releaseLock();
        }
        scanner.end();
        return { ok: true as const, body: kept };
      },
      catch: () => new UpstreamError({ operation, status: null }),
    }).pipe(
      timedUpstream,
      Effect.flatMap((result) =>
        result.ok ? Effect.succeed(result.body) : Effect.fail(new UpstreamError({ operation, status: result.status })),
      ),
    );

  const upgrade: UpstreamHttp["upgrade"] = (operation, path) =>
    Effect.tryPromise({
      try: async () => {
        // No abort signal: it would cut the live socket, not just the handshake.
        // A handshake slower than the timeout fails, and a socket that arrives
        // after that is closed at once.
        const handshake = send(
          new Request(new URL(path, base), {
            method: "GET",
            headers: { authorization: authorization(), upgrade: "websocket" },
            redirect: "manual",
          }),
        );
        let expire: () => void = () => undefined;
        const deadline = new Promise<"timeout">((resolve) => {
          expire = () => resolve("timeout");
        });
        const timer = setTimeout(() => expire(), timeoutMs);
        const first = await Promise.race([handshake, deadline]);
        clearTimeout(timer);
        if (first === "timeout") {
          void handshake.then(
            (late) => {
              late.webSocket?.close(1000, "");
            },
            () => undefined,
          );
          return { ok: false as const, status: null };
        }
        const response = first;
        const socket = response.webSocket;
        if (response.status !== 101 || socket === null) {
          await response.body?.cancel();
          return { ok: false as const, status: response.status };
        }
        return { ok: true as const, socket };
      },
      catch: () => new UpstreamError({ operation, status: null }),
    }).pipe(
      Effect.flatMap((result) =>
        result.ok ? Effect.succeed(result.socket) : Effect.fail(new UpstreamError({ operation, status: result.status })),
      ),
    );

  return { json, items, upgrade };
}

/** The upstream id a minted ownership proof carries, percent-encoded for a path segment. */
export const proofSegment = <C, R>(owns: TenantOwnsResource<C, R>): string => encodeURIComponent(upstreamIdOf(owns));
