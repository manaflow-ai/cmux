// Request helpers shared by the web API routes (account, vault, subrouter, billing, devices,
// teams, relay, push): the Stack bearer pair, JSON responses, the browser mutation origin
// guard, the requested team id, and after-response work.
import { trace } from "@opentelemetry/api";
import { after } from "next/server";
import { parseNativeStackTokens } from "./auth";

/** Bearer + refresh token pair the mac app stashes in keychain. */
export type StackBearer = { accessToken: string; refreshToken: string };

export function parseBearer(request: Request): StackBearer | null {
  return parseNativeStackTokens(request);
}

/**
 * `Response.json(...)` misbehaves under Next.js 16's turbopack dev build (the handler's
 * promise settles but turbopack reports "No response is returned from route handler").
 * Use `new Response(JSON.stringify(...), { ... })` explicitly instead.
 */
export function jsonResponse(
  data: unknown,
  status = 200,
  headers: Readonly<Record<string, string>> = {},
): Response {
  return new Response(JSON.stringify(data), {
    status,
    headers: { "content-type": "application/json", ...headers },
  });
}

export function enforceBrowserMutationProtection(
  request: Request,
  bearer: StackBearer | null = parseBearer(request),
): Response | null {
  if (
    requiresBrowserMutationProtection(request.method, bearer) &&
    !browserMutationOriginAllowed(request)
  ) {
    return jsonResponse({ error: "forbidden" }, 403);
  }
  return null;
}


/** The team a request names: the `x-cmux-team-id` header, else a `teamId` query parameter. */
export function requestedTeamIdFromRequest(request: Request): string | null {
  const fromHeader = normalizedOptionalString(
    request.headers.get("x-cmux-team-id") ??
      request.headers.get("x-cmux-billing-team-id"),
  );
  if (fromHeader) return fromHeader;

  let url: URL;
  try {
    url = new URL(request.url);
  } catch {
    return null;
  }

  return normalizedOptionalString(
    url.searchParams.get("teamId") ??
      url.searchParams.get("team_id") ??
      url.searchParams.get("billingTeamId") ??
      url.searchParams.get("billing_team_id"),
  );
}

export function requiresBrowserMutationProtection(method: string, bearer: StackBearer | null): boolean {
  if (!["POST", "PUT", "PATCH", "DELETE"].includes(method.toUpperCase())) {
    return false;
  }
  return bearer === null;
}

export function browserMutationOriginAllowed(request: Request): boolean {
  const origin = request.headers.get("origin")?.trim();
  const secFetchSite = request.headers.get("sec-fetch-site")?.trim().toLowerCase();

  if (secFetchSite === "cross-site") return false;
  if (!origin) return false;

  const requestOrigin = requestURLOrigin(request);
  if (requestOrigin && origin === requestOrigin) return true;
  return allowedBrowserOrigins().has(origin);
}

function requestURLOrigin(request: Request): string | null {
  try {
    return new URL(request.url).origin;
  } catch {
    return null;
  }
}

let cachedAllowedOriginsEnv: string | undefined;
let cachedAllowedOrigins: Set<string> | null = null;

// CMUX_VM_ALLOWED_ORIGINS is a comma-separated list of full origins that must match
// the Origin header exactly, for example `https://app.example.com,https://staging.example.com`.
// Do not include paths, schemeless hosts, or trailing slashes.
function allowedBrowserOrigins(): Set<string> {
  const raw = process.env.CMUX_VM_ALLOWED_ORIGINS;
  if (cachedAllowedOrigins && cachedAllowedOriginsEnv === raw) return cachedAllowedOrigins;
  cachedAllowedOriginsEnv = raw;
  const configured = raw?.split(",") ?? [];
  cachedAllowedOrigins = new Set(
    configured
      .map((origin) => origin.trim())
      .filter((origin) => origin.length > 0),
  );
  return cachedAllowedOrigins;
}

function normalizedOptionalString(value: string | null | undefined): string | null {
  const normalized = value?.trim();
  return normalized ? normalized : null;
}

/**
 * Run best-effort work once the response has been sent. Vercel keeps the
 * function alive for `after` callbacks; outside a request scope (tests, a
 * plain Node server) `after` throws, and the work runs detached instead.
 * Failures are logged, never surfaced to the response that already left.
 */
export function runAfterResponse(work: () => Promise<void>): void {
  const guarded = () => work().catch((err) => console.error("[web] deferred work failed", err));
  let mode: "after" | "detached" = "after";
  try {
    after(guarded);
  } catch (err) {
    // Next throws E91 when the platform gave it no `waitUntil`. Detached work
    // then dies the moment the function is frozen, so say so where it can be
    // seen: a log line before the response and an attribute on the request span.
    mode = "detached";
    console.warn(`[web] after() unavailable, running deferred work detached: ${err instanceof Error ? err.message : String(err)}`);
    void guarded();
  }
  trace.getActiveSpan()?.setAttribute("cmux.after_response.mode", mode);
}
