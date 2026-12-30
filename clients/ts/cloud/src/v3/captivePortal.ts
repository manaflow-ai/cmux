/**
 * Captive-portal & corporate-proxy login-wall detection for Cloud v3 transports.
 *
 * Hotel, airport, and coffee-shop captive portals intercept outbound HTTPS traffic via:
 *  - HTTP `511 Network Authentication Required` (RFC 6585)
 *  - `3xx` redirects (`301`/`302`/`303`/`307`/`308`, or browser `opaqueredirect` with
 *    `redirect: "manual"`) pointing to a foreign login host
 *  - `200`/`401`/`403`/`407`/`409`/`5xx` HTML or non-JSON splash pages on JSON/SSE endpoints
 *
 * Security & UX invariants:
 *  1. Callers MUST pass `redirect: "manual"` so `Authorization: Bearer` headers are never leaked
 *     to a foreign captive-portal redirect target.
 *  2. Captive-portal HTML/redirect responses MUST NEVER be treated as a real cmux `401` logout,
 *     `409` fencing-epoch error, or permanent `4xx` outbox dead-letter.
 *  3. Real cmux `application/json` `401`/`403`/`409` errors and real `text/event-stream` SSE
 *     responses MUST NEVER false-positive as captive portals.
 */

export type CaptivePortalEndpoint = "tail" | "events" | "rpc" | "read_cursor" | "cloud_api" | "ws" | "unknown"

export type CaptivePortalReason =
  | "http_511"
  | "opaque_redirect"
  | "redirect_foreign_origin"
  | "redirect_same_origin"
  | "html_response"
  | "html_auth_interception"
  | "non_json_response"
  | "non_json_auth_interception"
  | "proxy_auth_required"

export interface CaptivePortalInfo {
  readonly reason: CaptivePortalReason
  readonly status: number
  readonly endpoint: CaptivePortalEndpoint
  readonly requestUrl: string
  readonly contentType?: string
  /** Sanitized `http:`/`https:` sign-in URL advertised by the captive portal, if available. */
  readonly portalUrl?: string
  readonly detectedAtMs: number
}

export interface CaptivePortalInspectContext {
  readonly requestUrl: string
  readonly expectedKind: "json" | "sse"
  readonly endpoint: CaptivePortalEndpoint
  readonly now?: () => number
}

export class CaptivePortalError extends Error {
  readonly code = "captive_portal_detected" as const
  readonly retryable = true as const
  readonly info: CaptivePortalInfo

  constructor(info: CaptivePortalInfo, message?: string) {
    super(
      message ??
        `Captive portal or proxy login wall detected on ${info.endpoint} (${info.reason}, HTTP ${info.status})`
    )
    this.name = "CaptivePortalError"
    this.info = info
  }

  get status(): number {
    return this.info.status
  }

  get reason(): CaptivePortalReason {
    return this.info.reason
  }

  get portalUrl(): string | undefined {
    return this.info.portalUrl
  }
}

export function isCaptivePortalError(error: unknown): error is CaptivePortalError {
  return error instanceof CaptivePortalError
}

const REDIRECT_STATUSES = new Set([301, 302, 303, 307, 308])
const AUTH_INTERCEPT_STATUSES = new Set([401, 403, 407])
const MAX_SSE_PEEK_BYTES = 4096
const MAX_PORTAL_URL_LENGTH = 2048

function isGatewayErrorStatus(status: number): boolean {
  return status >= 500 && status <= 599 && status !== 511
}

function extractMediaType(contentType: string | null | undefined): string {
  if (!contentType) return ""
  const semi = contentType.indexOf(";")
  const raw = semi === -1 ? contentType : contentType.slice(0, semi)
  return raw.trim().toLowerCase()
}

export function isHtmlContentType(contentType: string | null | undefined): boolean {
  const media = extractMediaType(contentType)
  return media === "text/html" || media === "application/xhtml+xml"
}

export function isJsonContentType(contentType: string | null | undefined): boolean {
  const media = extractMediaType(contentType)
  return media === "application/json" || media === "text/json" || media.endsWith("+json")
}

export function isEventStreamContentType(contentType: string | null | undefined): boolean {
  return extractMediaType(contentType) === "text/event-stream"
}

/**
 * Resolves a candidate portal URL against `baseUrl` and permits ONLY `http:` / `https:` schemes
 * without embedded userinfo (`user:pass@host`) and within `2048` characters so callers rendering
 * a "Sign in to Wi-Fi" link are never exposed to `javascript:` / `data:` or spoofing URLs.
 */
const CONTROL_CHAR_PATTERN = /[\u0000-\u001f\u007f]/
const WHITESPACE_PATTERN = /\s/

export function sanitizePortalUrl(rawUrl: string | null | undefined, baseUrl: string): string | undefined {
  if (!rawUrl) return undefined
  if (CONTROL_CHAR_PATTERN.test(rawUrl)) return undefined
  const trimmed = rawUrl.replace(/^ +| +$/g, "")
  if (trimmed.length === 0 || trimmed.length > MAX_PORTAL_URL_LENGTH) return undefined
  if (WHITESPACE_PATTERN.test(trimmed)) return undefined
  try {
    const parsed = new URL(trimmed, baseUrl)
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
      return undefined
    }
    if (parsed.username.length > 0 || parsed.password.length > 0) {
      return undefined
    }
    const serialized = parsed.toString()
    if (serialized.length > MAX_PORTAL_URL_LENGTH) {
      return undefined
    }
    return serialized
  } catch {
    return undefined
  }
}

function parseOrigin(url: string): string | null {
  try {
    const parsed = new URL(url)
    return parsed.origin === "null" ? null : parsed.origin
  } catch {
    return null
  }
}

function isForeignOrigin(candidateUrl: string, requestUrl: string): boolean {
  const expectedOrigin = parseOrigin(requestUrl)
  if (!expectedOrigin) return false
  try {
    const resolved = new URL(candidateUrl, requestUrl)
    return resolved.origin !== expectedOrigin
  } catch {
    return false
  }
}

/**
 * Heuristic check for HTML login/splash markup when a captive portal omits or mislabels
 * `Content-Type` (e.g. `text/plain`). Callers should only invoke this on non-JSON bodies.
 */
export function looksLikeHtml(text: string): boolean {
  const sample = text.replace(/^\uFEFF/, "").trimStart().slice(0, MAX_SSE_PEEK_BYTES)
  if (sample.length === 0) return false
  const lower = sample.toLowerCase()
  if (
    lower.startsWith("<!doctype html") ||
    lower.startsWith("<html") ||
    lower.startsWith("<head") ||
    lower.startsWith("<body") ||
    lower.startsWith("<title") ||
    lower.startsWith("<meta") ||
    lower.startsWith("<script") ||
    lower.startsWith("<form") ||
    lower.startsWith("<div")
  ) {
    return true
  }
  return (
    lower.includes("<!doctype html") ||
    lower.includes("<html") ||
    lower.includes("<head>") ||
    lower.includes("<head ") ||
    lower.includes("<body>") ||
    lower.includes("<body ") ||
    lower.includes("<title>") ||
    /<\s*meta\b[^>]*http-equiv\s*=\s*["']?refresh["']?/i.test(sample)
  )
}

function extractMetaRefreshPortalUrl(htmlText: string, requestUrl: string): string | undefined {
  const sample = htmlText.slice(0, 4096)
  const metaMatch = /<\s*meta\b[^>]*http-equiv\s*=\s*["']?refresh["']?[^>]*>/i.exec(sample)
  if (!metaMatch) return undefined
  const contentMatch = /content\s*=\s*(?:"([^"]*)"|'([^']*)')/i.exec(metaMatch[0])
  const contentValue = contentMatch?.[1] ?? contentMatch?.[2]
  if (!contentValue) return undefined
  const urlMatch = /url\s*=\s*([^;\s'"]+)/i.exec(contentValue)
  if (!urlMatch?.[1]) return undefined
  return sanitizePortalUrl(urlMatch[1], requestUrl)
}

function buildInfo(
  ctx: CaptivePortalInspectContext,
  reason: CaptivePortalReason,
  res: Response,
  portalUrl?: string
): CaptivePortalInfo {
  const contentType = res.headers.get("content-type") ?? undefined
  return {
    reason,
    status: res.status,
    endpoint: ctx.endpoint,
    requestUrl: ctx.requestUrl,
    ...(contentType ? { contentType } : {}),
    ...(portalUrl ? { portalUrl } : {}),
    detectedAtMs: (ctx.now ?? Date.now)()
  }
}

/**
 * Fast, non-consuming header/status/redirect captive-portal inspection.
 * Returns `CaptivePortalInfo` when headers/status unambiguously indicate a captive portal,
 * or `null` when body inspection or normal response processing should proceed.
 */
export function inspectResponseForCaptivePortal(
  res: Response,
  ctx: CaptivePortalInspectContext
): CaptivePortalInfo | null {
  const location = res.headers.get("location")

  // 1. Browser Fetch `redirect: "manual"` opaque redirect (status 0, Location hidden by spec).
  if (res.type === "opaqueredirect") {
    return buildInfo(ctx, "opaque_redirect", res)
  }

  // 2. RFC 6585 HTTP 511 Network Authentication Required — always a captive portal.
  if (res.status === 511) {
    const portalUrl = sanitizePortalUrl(location, ctx.requestUrl)
    return buildInfo(ctx, "http_511", res, portalUrl)
  }

  // 3. Explicit 3xx redirect (`redirect: "manual"` in Bun/Node/mocks). Authenticated cmux JSON/SSE
  //    endpoints never issue HTTP redirects, so both foreign and same-origin 3xx are treated as
  //    captive-portal/proxy interception rather than fatal non-retryable errors.
  if (REDIRECT_STATUSES.has(res.status)) {
    const portalUrl = sanitizePortalUrl(location, ctx.requestUrl)
    if (location && isForeignOrigin(location, ctx.requestUrl)) {
      return buildInfo(ctx, "redirect_foreign_origin", res, portalUrl)
    }
    return buildInfo(ctx, "redirect_same_origin", res, portalUrl)
  }

  // 4. Defense-in-depth if a custom fetch wrapper followed a redirect to a foreign origin anyway.
  if (res.redirected && res.url && isForeignOrigin(res.url, ctx.requestUrl)) {
    const portalUrl = sanitizePortalUrl(res.url, ctx.requestUrl)
    return buildInfo(ctx, "redirect_foreign_origin", res, portalUrl)
  }

  // 5. HTML Content-Type on a JSON or SSE API endpoint (200, 401, 403, 407, 409, etc.).
  //    Ordinary 5xx gateway error pages (500/502/503/504/52x from Cloudflare/ALB/nginx) are
  //    excluded UNLESS they carry a foreign Location redirect (or foreign <meta refresh> in body).
  const contentType = res.headers.get("content-type")
  if (isHtmlContentType(contentType)) {
    if (isGatewayErrorStatus(res.status)) {
      if (location && isForeignOrigin(location, ctx.requestUrl)) {
        return buildInfo(ctx, "redirect_foreign_origin", res, sanitizePortalUrl(location, ctx.requestUrl))
      }
      return null
    }
    const reason: CaptivePortalReason = AUTH_INTERCEPT_STATUSES.has(res.status)
      ? "html_auth_interception"
      : "html_response"
    const portalUrl =
      sanitizePortalUrl(location, ctx.requestUrl) ??
      (res.url && isForeignOrigin(res.url, ctx.requestUrl) ? sanitizePortalUrl(res.url, ctx.requestUrl) : undefined)
    return buildInfo(ctx, reason, res, portalUrl)
  }

  return null
}

/**
 * Secondary captive-portal check for responses whose body failed `JSON.parse()` (or was non-JSON).
 * Never false-positives on explicit `application/json` `401`/`403`/`409`, `204 No Content`,
 * plain-text `404`s, or ordinary `500`/`502`/`503`/`504`/`52x` gateway HTML error pages.
 */
export function detectCaptivePortalFromNonJsonBody(
  res: Response,
  rawText: string,
  ctx: CaptivePortalInspectContext
): CaptivePortalInfo | null {
  const contentType = res.headers.get("content-type")
  const location = res.headers.get("location")
  const trimmed = rawText.trim()

  if (isGatewayErrorStatus(res.status)) {
    if (location && isForeignOrigin(location, ctx.requestUrl)) {
      return buildInfo(ctx, "redirect_foreign_origin", res, sanitizePortalUrl(location, ctx.requestUrl))
    }
    const metaUrl = extractMetaRefreshPortalUrl(rawText, ctx.requestUrl)
    if (metaUrl && isForeignOrigin(metaUrl, ctx.requestUrl)) {
      return buildInfo(ctx, "html_response", res, metaUrl)
    }
    return null
  }

  if (looksLikeHtml(rawText)) {
    const reason: CaptivePortalReason = AUTH_INTERCEPT_STATUSES.has(res.status)
      ? "html_auth_interception"
      : "html_response"
    const portalUrl =
      sanitizePortalUrl(location, ctx.requestUrl) ?? extractMetaRefreshPortalUrl(rawText, ctx.requestUrl)
    return buildInfo(ctx, reason, res, portalUrl)
  }

  if (res.status === 407 && !isJsonContentType(contentType)) {
    return buildInfo(ctx, "proxy_auth_required", res, sanitizePortalUrl(location, ctx.requestUrl))
  }

  if ((res.status === 401 || res.status === 403) && !isJsonContentType(contentType) && trimmed.length > 0) {
    return buildInfo(ctx, "non_json_auth_interception", res, sanitizePortalUrl(location, ctx.requestUrl))
  }

  if (res.ok && res.status !== 204 && ctx.expectedKind === "json" && !isJsonContentType(contentType)) {
    return buildInfo(ctx, "non_json_response", res, sanitizePortalUrl(location, ctx.requestUrl))
  }

  return null
}

function cancelBodyQuietly(res: Response): void {
  try {
    void res.body?.cancel().catch(() => undefined)
  } catch {
    // Ignore already-locked or disturbed bodies.
  }
}

/**
 * Reads a JSON API response body while enforcing captive-portal detection first.
 * Throws `CaptivePortalError` on 511, foreign 3xx/opaque redirect, HTML, or non-JSON splash walls.
 * Returns `undefined` if the response is non-captive-portal and its body is empty or invalid JSON.
 */
export async function readJsonResponseOrThrowCaptivePortal(
  res: Response,
  ctx: Omit<CaptivePortalInspectContext, "expectedKind">
): Promise<unknown> {
  const fullCtx: CaptivePortalInspectContext = { ...ctx, expectedKind: "json" }
  const headerHit = inspectResponseForCaptivePortal(res, fullCtx)
  if (headerHit) {
    cancelBodyQuietly(res)
    throw new CaptivePortalError(headerHit)
  }

  const rawText = await res.text().catch(() => "")
  if (rawText.trim().length > 0) {
    try {
      return JSON.parse(rawText) as unknown
    } catch {
      // Fall through to non-JSON captive-portal detection.
    }
  }

  const bodyHit = detectCaptivePortalFromNonJsonBody(res, rawText, fullCtx)
  if (bodyHit) {
    throw new CaptivePortalError(bodyHit)
  }

  return undefined
}

/**
 * Inspects a non-OK SSE error response (`!res.ok` on `/events`) for captive-portal interception
 * while parsing structured JSON cmux errors (`401`/`403`/`409`/`503`) cleanly.
 */
export async function readSseErrorJsonOrThrowCaptivePortal(
  res: Response,
  ctx: Omit<CaptivePortalInspectContext, "expectedKind">
): Promise<unknown> {
  const fullCtx: CaptivePortalInspectContext = { ...ctx, expectedKind: "sse" }
  const headerHit = inspectResponseForCaptivePortal(res, fullCtx)
  if (headerHit) {
    cancelBodyQuietly(res)
    throw new CaptivePortalError(headerHit)
  }

  const rawText = await res.text().catch(() => "")
  if (rawText.trim().length > 0) {
    try {
      return JSON.parse(rawText) as unknown
    } catch {
      // Fall through to non-JSON captive-portal detection.
    }
  }

  const bodyHit = detectCaptivePortalFromNonJsonBody(res, rawText, fullCtx)
  if (bodyHit) {
    throw new CaptivePortalError(bodyHit)
  }

  return undefined
}

/**
 * Peeks at a bounded prefix (at most `MAX_SSE_PEEK_BYTES` = 4 KiB) of a `200 OK` SSE response
 * that arrived with an unexpected (non-`text/event-stream`, non-`text/html`) `Content-Type` to
 * detect HTML login pages mislabeled as `text/plain`. Respects `signal` so stalled streams can
 * be aborted immediately, slices oversized chunks before decoding, and cancels the reader cleanly.
 */
export async function peekUnexpectedSseBodyForCaptivePortal(
  res: Response,
  ctx: Omit<CaptivePortalInspectContext, "expectedKind"> & { readonly signal?: AbortSignal }
): Promise<CaptivePortalInfo | null> {
  const fullCtx: CaptivePortalInspectContext = { ...ctx, expectedKind: "sse" }
  if (!res.body) {
    return null
  }
  const signal = ctx.signal
  if (signal?.aborted) {
    cancelBodyQuietly(res)
    throw signal.reason instanceof Error ? signal.reason : new Error("SSE body peek aborted")
  }
  const reader = res.body.getReader()
  const decoder = new TextDecoder()
  let snippet = ""
  let bytesRead = 0
  const onAbort = () => {
    void reader.cancel(signal?.reason).catch(() => undefined)
  }
  signal?.addEventListener("abort", onAbort, { once: true })
  try {
    while (bytesRead < MAX_SSE_PEEK_BYTES) {
      if (signal?.aborted) {
        throw signal.reason instanceof Error ? signal.reason : new Error("SSE body peek aborted")
      }
      const { done, value } = await reader.read()
      if (done) break
      if (value && value.byteLength > 0) {
        const remaining = MAX_SSE_PEEK_BYTES - bytesRead
        const slice = value.byteLength > remaining ? value.subarray(0, remaining) : value
        bytesRead += slice.byteLength
        snippet += decoder.decode(slice, { stream: true })
        if (looksLikeHtml(snippet)) {
          break
        }
      }
    }
    snippet += decoder.decode()
    if (signal?.aborted) {
      throw signal.reason instanceof Error ? signal.reason : new Error("SSE body peek aborted")
    }
  } catch (error) {
    if (signal?.aborted) {
      throw signal.reason instanceof Error ? signal.reason : new Error("SSE body peek aborted")
    }
    return null
  } finally {
    signal?.removeEventListener("abort", onAbort)
    await reader.cancel().catch(() => undefined)
  }
  return detectCaptivePortalFromNonJsonBody(res, snippet, fullCtx)
}
