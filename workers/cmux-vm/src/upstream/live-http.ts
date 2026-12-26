/**
 * Raw provider transport for the snapshot and terminal clients: JSON requests
 * and WebSocket upgrades with the provider key attached. Like live.ts, lint
 * lets only src/upstream/, src/proofs/ and src/index.ts import it. Only the
 * live upstream client modules call this, and only with an upstream id taken from a minted
 * TenantOwnsResource proof (or returned by a create the caller was proven to
 * be allowed, or, for a classic import, a provider VM id named by a service key
 * holding a ClassicImportAllowed proof). The key never leaves this closure.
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

/**
 * The provider's words for "no room for a new VM": its start queue overloaded (429 "infrastructure overloaded: VM start
 * capacity queue wait expired"), its hosts full ("no room on its hosts"), or the team's private network out of
 * addresses ("the team's private network is full, no free addresses"; paused VMs keep theirs). 2026-11-28: the last one
 * stopped every create on a full /24 for over a day (Freestyle fb_b6q5kir8dwawnzfg). Matched, never forwarded.
 */
const refusedForRoom = (status: number) => status >= 400 && status < 500 && status !== 408;

export const CAPACITY_FULL =
  /infrastructure\s+overloaded|capacity\s+queue\s+wait\s+expired|no\s+room\s+on\s+its\s+hosts|private\s+network\s+is\s+full|no\s+free\s+addresses/i;

/**
 * A full network's own words. Freestyle answers them with 409 ("vpc vpc-… has no free addresses in 10.x.y.0/24", read
 * by manaflow-ai/prime-interface core/freestyle.ts), and a 409 may also mean the slug is taken, so a 409 is named only
 * with these words; the create's exact-slug read after it (live-create.ts) still finds a VM an earlier try made.
 */
const NETWORK_FULL = /private\s+network\s+is\s+full|no\s+free\s+addresses/i;

/** The provider's `code` of a failed call as one fixed word: letters and underscores only, so no id or text passes. */
const PROVIDER_CODE = /^[A-Z][A-Z_]{1,39}$/;
const FAILURE_BODY_MS = 2_000;

/**
 * Why the provider failed a call, for the log line: the stable SCREAMING_SNAKE_CASE `code` every error of its API
 * carries (upstream/openapi.json PublicErrorBody), `OTHER` for a code that is not such a word, `UNREADABLE` for a body
 * that is not that shape (a proxy's page, an empty or a cut answer). Its `message` is read past, never kept.
 */
export const failureCode = async (response: Response): Promise<string> => {
  if (response.body === null) return "UNREADABLE";
  const reader = response.body.getReader();
  const cut = setTimeout(() => void reader.cancel().catch(() => undefined), FAILURE_BODY_MS);
  const decoder = new TextDecoder();
  let text = "";
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      text += decoder.decode(value, { stream: true });
      if (text.length >= MAX_FAILURE_PREFIX_CHARS) break;
    }
    const body: unknown = JSON.parse(text);
    const code = typeof body === "object" && body !== null && "code" in body ? body.code : undefined;
    if (typeof code !== "string") return "UNREADABLE";
    return PROVIDER_CODE.test(code) ? code : "OTHER";
  } catch {
    return "UNREADABLE";
  } finally {
    clearTimeout(cut);
    await reader.cancel().catch(() => undefined);
  }
};

/** Read only enough of a failed create response to classify known transient provider overloads. */
const capacityOverloaded = async (response: Response): Promise<boolean> => {
  const words = response.status === 409 ? NETWORK_FULL : CAPACITY_FULL;
  if (response.body === null) return false;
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
    return false;
  } finally {
    await reader.cancel().catch(() => undefined);
    reader.releaseLock();
  }
  return words.test(prefix);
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
          // A create the provider refused for room (a 4xx other than 408; a 409 only in a full network's words) is named.
          const kind = operation === "createVm" && refusedForRoom(response.status) && (await capacityOverloaded(response))
            ? "capacity_overloaded" as const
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
