import { cloudOpMeta, type CloudMutationName, type CloudOps, type CloudReadName, type MutationResult } from "./generated.ts"
import {
  CaptivePortalError,
  CloudV3FeatureDisabledError,
  createCloudV3ConnectionController,
  createCloudV3HomeTransport,
  createCloudV3WebviewAdapter,
  isCloudV3ResilientTransportEnabled,
  readJsonResponseOrThrowCaptivePortal,
  type CaptivePortalInfo,
  type CloudV3ConnectionController,
  type CloudV3ConnectionControllerOptions,
  type CloudV3HomeTransport,
  type CloudV3HomeTransportOptions,
  type CloudV3WebviewAdapter,
  type CloudV3WebviewAdapterOptions
} from "./v3/index.ts"

/** Error shape of the cmux Cloud API (wire conventions, backend.md "APIs"). */
export interface CloudOpError {
  readonly code: string
  readonly message: string
  readonly details?: unknown
  readonly retryable: boolean
}

/** Outcome of one mutation, always with its write barrier (request-settled). */
export type CloudMutationOutcome<T> =
  | ({ readonly ok: true } & MutationResult<T> & CloudSettle)
  | ({ readonly ok: false; readonly error: CloudOpError; readonly transaction: string; readonly replayed: boolean } & CloudSettle)

export interface CloudSettle {
  readonly idempotency_key: string
  readonly stream: string
  readonly sequence: number
}

export class CloudHttpError extends Error {
  constructor(
    readonly status: number,
    readonly body: unknown
  ) {
    super(`cmux Cloud API ${status}`)
  }
}

export interface CloudClientOptions {
  /** API origin, for example https://cloud-api.cmux.dev */
  readonly baseUrl: string
  /** Bearer token for each call: a Stack session token or an install token. */
  readonly token: () => string | Promise<string>
  /**
   * The shared team a Stack session acts in (`x-cmux-team`, or the `team.<id>` subprotocol on a
   * socket); absent means the personal team. The server checks the membership on every request
   * and answers auth.forbidden for a team the user is not in. Install tokens keep their own team.
   */
  readonly team?: () => string | undefined | Promise<string | undefined>
  readonly fetch?: typeof fetch
  /**
   * Default-OFF feature gate for the Cloud v3 "One Computer" resilient transport layer
   * (tail-first replay, idempotent prompt outbox, monotonic read-cursor sync, and automatic
   * `WSS -> HTTP/2 SSE + POST` corporate-proxy fallback). Also controllable via
   * `CLOUD_V3_RESILIENT_TRANSPORT=1`. Defaults to `false`.
   */
  readonly resilientTransportEnabled?: boolean
  /** Optional environment map for evaluating `CLOUD_V3_RESILIENT_TRANSPORT` in tests or workers. */
  readonly env?: Readonly<Record<string, string | undefined>>
  /**
   * Optional captive-portal notification hook invoked on captive-portal interception across both
   * Cloud API requests (`mutate`/`read`/`openWire`) and any v3 Home transports created via this client.
   */
  readonly onCaptivePortal?: (info: CaptivePortalInfo) => void
  /** Optional callback fired when a v3 Home transport created via this client recovers from a captive portal. */
  readonly onCaptivePortalCleared?: () => void
}

export type CloudClientHomeV3Options = Omit<
  CloudV3HomeTransportOptions,
  "baseUrl" | "token" | "fetch" | "resilientTransportEnabled" | "env"
> & {
  readonly baseUrl?: string
  readonly token?: () => string | Promise<string>
  readonly fetch?: typeof fetch
  readonly resilientTransportEnabled?: boolean
  readonly env?: Readonly<Record<string, string | undefined>>
}

export type CloudClientHomeV3ControllerOptions = Omit<
  CloudV3ConnectionControllerOptions,
  "baseUrl" | "token" | "fetch" | "resilientTransportEnabled" | "env"
> & {
  readonly baseUrl?: string
  readonly token?: () => string | Promise<string>
  readonly fetch?: typeof fetch
  readonly resilientTransportEnabled?: boolean
  readonly env?: Readonly<Record<string, string | undefined>>
}

export type CloudClientHomeV3WebviewAdapterOptions = Omit<
  CloudV3WebviewAdapterOptions,
  "baseUrl" | "token" | "fetch" | "resilientTransportEnabled" | "env"
> & {
  readonly baseUrl?: string
  readonly token?: () => string | Promise<string>
  readonly fetch?: typeof fetch
  readonly resilientTransportEnabled?: boolean
  readonly env?: Readonly<Record<string, string | undefined>>
}

/**
 * Typed transport for cloud ops. Keyed mutations carry an idempotency key
 * (reuse the same key to retry; the owner replays the original result); catalog
 * mutations with idempotency `none` omit the request key.
 */
export const createCloudClient = (options: CloudClientOptions) => {
  const doFetch = options.fetch ?? fetch
  const base = options.baseUrl.replace(/\/$/, "")
  const resilientTransportEnabled = isCloudV3ResilientTransportEnabled({
    resilientTransportEnabled: options.resilientTransportEnabled,
    env: options.env
  })
  const post = async (path: string, body: unknown) => {
    const team = await options.team?.()
    const url = `${base}${path}`
    const res = await doFetch(url, {
      method: "POST",
      headers: { "content-type": "application/json", authorization: `Bearer ${await options.token()}`, ...(team ? { "x-cmux-team": team } : {}) },
      body: JSON.stringify(body),
      redirect: "manual"
    })
    let json: unknown
    try {
      json = await readJsonResponseOrThrowCaptivePortal(res, { requestUrl: url, endpoint: "cloud_api" })
    } catch (error) {
      if (error instanceof CaptivePortalError) {
        options.onCaptivePortal?.(error.info)
      }
      throw error
    }
    if (!res.ok) throw new CloudHttpError(res.status, json)
    return json
  }
  return {
    async mutate<K extends CloudMutationName>(
      op: K,
      params: CloudOps[K]["params"],
      opts: { idempotencyKey?: string; expectedRevision?: string; origin?: "user" | "cli" | "mcp" | "script" | "remote" } = {}
    ): Promise<CloudMutationOutcome<CloudOps[K]["result"]>> {
      const meta = cloudOpMeta[op]
      const body: Record<string, unknown> = { op, params, origin: opts.origin ?? "user" }
      if (meta.idempotency !== "none") body.idempotency_key = opts.idempotencyKey ?? crypto.randomUUID()
      if (meta.idempotency === "required" && opts.expectedRevision) body.expected_revision = opts.expectedRevision
      const r = (await post("/v1/ops", body)) as Record<string, unknown>
      return r.ok
        ? ({ ok: true, value: r.value, revision: r.revision, transaction: r.transaction, replayed: r.replayed, idempotency_key: r.idempotency_key, stream: r.stream, sequence: r.sequence } as CloudMutationOutcome<CloudOps[K]["result"]>)
        : ({ ok: false, error: r.error, transaction: r.transaction, replayed: r.replayed, idempotency_key: r.idempotency_key, stream: r.stream, sequence: r.sequence } as CloudMutationOutcome<CloudOps[K]["result"]>)
    },
    async read<K extends CloudReadName>(op: K, params: CloudOps[K]["params"]): Promise<{ value: CloudOps[K]["result"]; stream: string; revision: string }> {
      const r = (await post("/v1/read", { op, params })) as { value: CloudOps[K]["result"]; stream: string; revision: string }
      return r
    },
    /**
     * WebSocket to an owner stream (`cmux.wire/1` frames). Browsers cannot set headers, and
     * Workers invocation logs record every header but Authorization (cx-dgsp), so the socket
     * carries only a single-use ticket from POST /v1/wire/ticket, never the token. The ticket is
     * minted for `scope` and opens no other socket. Any answer without a ticket throws; the legacy
     * `bearer.` subprotocol is retired.
     */
    async openWire(scope: "user" | "team"): Promise<WebSocket> {
      const team = await options.team?.()
      const token = await options.token()
      const url = `${base}/v1/wire/ticket`
      const res = await doFetch(url, {
        method: "POST",
        headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
        body: JSON.stringify({ scope }),
        redirect: "manual"
      })
      let body: unknown
      try {
        body = await readJsonResponseOrThrowCaptivePortal(res, { requestUrl: url, endpoint: "cloud_api" })
      } catch (error) {
        if (error instanceof CaptivePortalError) {
          options.onCaptivePortal?.(error.info)
        }
        throw error
      }
      const ticket = res.ok ? (body as { ticket?: unknown } | undefined)?.ticket : undefined
      if (typeof ticket !== "string") throw new CloudHttpError(res.status, body)
      return new WebSocket(`${base.replace(/^http/, "ws")}/v1/wire/${scope}`, ["cmux.wire.v1", `ticket.${ticket}`, ...(team ? [`team.${team}`] : [])])
    },
    resilientTransportEnabled,
    /**
     * Creates a Cloud v3 Home resilient transport bound to this client's base URL, token, and fetch.
     * Fails closed with `CloudV3FeatureDisabledError` unless opted in via
     * `resilientTransportEnabled: true` or `CLOUD_V3_RESILIENT_TRANSPORT=1`.
     */
    createHomeV3Transport(homeOptions: CloudClientHomeV3Options): CloudV3HomeTransport {
      const enabled = isCloudV3ResilientTransportEnabled({
        resilientTransportEnabled: homeOptions.resilientTransportEnabled ?? options.resilientTransportEnabled,
        env: homeOptions.env ?? options.env
      })
      if (!enabled) {
        throw new CloudV3FeatureDisabledError()
      }
      return createCloudV3HomeTransport({
        ...homeOptions,
        baseUrl: homeOptions.baseUrl ?? base,
        token: homeOptions.token ?? options.token,
        fetch: homeOptions.fetch ?? doFetch,
        resilientTransportEnabled: true,
        onCaptivePortal:
          options.onCaptivePortal || homeOptions.onCaptivePortal
            ? (info) => {
                options.onCaptivePortal?.(info)
                homeOptions.onCaptivePortal?.(info)
              }
            : undefined,
        onCaptivePortalCleared:
          options.onCaptivePortalCleared || homeOptions.onCaptivePortalCleared
            ? () => {
                options.onCaptivePortalCleared?.()
                homeOptions.onCaptivePortalCleared?.()
              }
            : undefined
      })
    },
    /**
     * Creates a UI-ready Cloud v3 Connection & Recovery Controller bound to this client's auth
     * context and feature gate (`CLOUD_V3_RESILIENT_TRANSPORT` / `resilientTransportEnabled`).
     */
    createHomeV3ConnectionController(homeOptions: CloudClientHomeV3ControllerOptions): CloudV3ConnectionController {
      const enabled = isCloudV3ResilientTransportEnabled({
        resilientTransportEnabled: homeOptions.resilientTransportEnabled ?? options.resilientTransportEnabled,
        env: homeOptions.env ?? options.env
      })
      if (!enabled) {
        throw new CloudV3FeatureDisabledError()
      }
      return createCloudV3ConnectionController({
        ...homeOptions,
        baseUrl: homeOptions.baseUrl ?? base,
        token: homeOptions.token ?? options.token,
        fetch: homeOptions.fetch ?? doFetch,
        resilientTransportEnabled: true,
        onCaptivePortal:
          options.onCaptivePortal || homeOptions.onCaptivePortal
            ? (info) => {
                options.onCaptivePortal?.(info)
                homeOptions.onCaptivePortal?.(info)
              }
            : undefined,
        onCaptivePortalCleared:
          options.onCaptivePortalCleared || homeOptions.onCaptivePortalCleared
            ? () => {
                options.onCaptivePortalCleared?.()
                homeOptions.onCaptivePortalCleared?.()
              }
            : undefined
      })
    },
    /**
     * Creates a `cmux-next` webview / mobile Cloud v3 transport adapter with prioritized status
     * banners and `useSyncExternalStore`-ready snapshots.
     */
    createHomeV3WebviewAdapter(homeOptions: CloudClientHomeV3WebviewAdapterOptions): CloudV3WebviewAdapter {
      const enabled = isCloudV3ResilientTransportEnabled({
        resilientTransportEnabled: homeOptions.resilientTransportEnabled ?? options.resilientTransportEnabled,
        env: homeOptions.env ?? options.env
      })
      if (!enabled) {
        throw new CloudV3FeatureDisabledError()
      }
      return createCloudV3WebviewAdapter({
        ...homeOptions,
        baseUrl: homeOptions.baseUrl ?? base,
        token: homeOptions.token ?? options.token,
        fetch: homeOptions.fetch ?? doFetch,
        resilientTransportEnabled: true,
        onCaptivePortal:
          options.onCaptivePortal || homeOptions.onCaptivePortal
            ? (info) => {
                options.onCaptivePortal?.(info)
                homeOptions.onCaptivePortal?.(info)
              }
            : undefined,
        onCaptivePortalCleared:
          options.onCaptivePortalCleared || homeOptions.onCaptivePortalCleared
            ? () => {
                options.onCaptivePortalCleared?.()
                homeOptions.onCaptivePortalCleared?.()
              }
            : undefined
      })
    },
    meta: cloudOpMeta
  }
}

export type CloudClient = ReturnType<typeof createCloudClient>
