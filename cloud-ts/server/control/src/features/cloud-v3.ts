import { createHash } from "node:crypto";
import type { ForkMode, Principal } from "@cloud-ts/protocol";
import type { WorkspaceRuntimeCapability } from "@cloud-ts/protocol/ext/capabilities";
import type { Feature, FeatureCtx, RouteHandler } from "./types.ts";

// Env-gated (default-off) Cloud v3 route adapter.
//
// When disabled (the default), every `/v1/cloud-v3/*` and `/v1/workspaces/:id/prewarm` route returns 404
// and `GET /v1/capabilities` keeps `runtimes.workspace.enabled = false`, preserving 100% existing
// Cloud v2 behavior.
//
// When enabled via `CLOUD_TS_CLOUD_V3_ENABLED=1|true` or `CLOUD_TS_CLOUD_V3_URL=https://...` (or via
// `cloudV3Feature({ enabled: true, ... })`), registers:
//   POST /v1/cloud-v3/home
//   POST /v1/cloud-v3/home/exec
//   GET  /v1/cloud-v3/versions
//   POST /v1/cloud-v3/oauth/refresh-singleflight
//   POST /v1/workspaces/:id/prewarm

export const CLOUD_V3_PROTOCOL_VERSION = "v3";
export const CLOUD_V3_DEFAULT_VERSION = "cloud-v3-adapter-1";

export type CloudV3HomeResponse = {
  workspaceId: string;
  status: "ready";
  created: boolean;
  teamId: string | null;
  ownerId: string | null;
  cwd: string;
};

export type CloudV3HomeExecRequest = {
  workspaceId?: string;
  threadId?: string;
  command: string;
  cwd?: string;
};

export type CloudV3HomeExecResponse = {
  ok: boolean;
  workspaceId: string;
  exitCode: number;
  stdout: string;
  stderr: string;
};

export type CloudV3VersionsResponse = {
  version: string;
  protocolVersion: string;
  homeReady: boolean;
  capabilities: string[];
};

export type CloudV3OAuthRefreshRequest = {
  provider: string;
  accountKey?: string;
  threadId?: string;
  expiresAt?: number;
};

export type CloudV3OAuthRefreshResponse = {
  ok: boolean;
  provider: string;
  accountKey: string;
  refreshedAt: number;
  expiresAt?: number;
  coalesced: boolean;
  env?: Record<string, string>;
};

export type CloudV3Handlers = {
  exec?: (
    req: CloudV3HomeExecRequest,
    principal: Principal | null,
  ) => Promise<CloudV3HomeExecResponse> | CloudV3HomeExecResponse;
  refreshOAuth?: (
    req: CloudV3OAuthRefreshRequest,
    principal: Principal | null,
  ) => Promise<Omit<CloudV3OAuthRefreshResponse, "coalesced">> | Omit<CloudV3OAuthRefreshResponse, "coalesced">;
  prewarmWorkspace?: (
    workspaceId: string,
    principal: Principal | null,
  ) => Promise<{ ok: true; workspaceId: string; state: string }> | { ok: true; workspaceId: string; state: string };
};

export type CloudV3Opts = {
  enabled?: boolean;
  upstreamUrl?: string;
  upstreamToken?: string;
  fetch?: typeof fetch;
  forkModes?: ForkMode[];
  version?: string;
  handlers?: CloudV3Handlers;
};

function parseUpstreamUrl(raw: string | undefined): string | null {
  if (!raw) return null;
  const trimmed = raw.trim().replace(/\/+$/, "");
  if (!trimmed) return null;
  try {
    const u = new URL(trimmed);
    if (u.protocol !== "https:" && u.protocol !== "http:") return null;
    return trimmed;
  } catch {
    return null;
  }
}

export function isCloudV3Enabled(env: Record<string, string | undefined>, opts: CloudV3Opts = {}): boolean {
  if (typeof opts.enabled === "boolean") return opts.enabled;
  if (parseUpstreamUrl(opts.upstreamUrl ?? env.CLOUD_TS_CLOUD_V3_URL)) return true;
  const flag = env.CLOUD_TS_CLOUD_V3_ENABLED?.trim().toLowerCase();
  return flag === "1" || flag === "true";
}

export type CloudV3RuntimeProvider = Feature & {
  workspaceCapability(ctx: FeatureCtx): WorkspaceRuntimeCapability;
};

const DISABLED_CAPABILITY: WorkspaceRuntimeCapability = { enabled: false, forkModes: [] };

export function cloudV3RuntimeCapability(ctx: FeatureCtx): WorkspaceRuntimeCapability {
  const f = ctx.control.features.find((feat) => feat.name === "cloud-v3") as Partial<CloudV3RuntimeProvider> | undefined;
  if (f && typeof f.workspaceCapability === "function") return f.workspaceCapability(ctx);
  return DISABLED_CAPABILITY;
}

function cleanWorkspaceId(raw: string | undefined): string | null {
  if (typeof raw !== "string") return null;
  const trimmed = raw.trim();
  if (!trimmed || /[\s/\\]/.test(trimmed) || trimmed.includes("..")) return null;
  return trimmed;
}

function deterministicHomeId(teamId: string | null, ownerId: string | null, key?: string): string {
  const digest = createHash("sha256")
    .update(`${teamId ?? "default"}:${ownerId ?? "anon"}:${key ?? "home"}`)
    .digest("hex")
    .slice(0, 16);
  return `ws_home_${digest}`;
}

async function readJsonBody(req: Request): Promise<Record<string, unknown>> {
  const text = await req.text();
  if (!text.trim()) return {};
  const parsed: unknown = JSON.parse(text);
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
    throw new Error("request body must be a JSON object");
  }
  return parsed as Record<string, unknown>;
}

export function cloudV3Feature(opts: CloudV3Opts = {}): CloudV3RuntimeProvider {
  const homes = new Map<string, CloudV3HomeResponse>();
  const oauthInFlight = new Map<string, Promise<Omit<CloudV3OAuthRefreshResponse, "coalesced">>>();
  const forkModes: ForkMode[] = opts.forkModes ?? ["isolated"];

  const enabledIn = (ctx: FeatureCtx): boolean => isCloudV3Enabled(ctx.env, opts);
  const upstreamIn = (ctx: FeatureCtx): string | null => parseUpstreamUrl(opts.upstreamUrl ?? ctx.env.CLOUD_TS_CLOUD_V3_URL);

  async function forwardUpstream(
    upstream: string,
    req: Request,
    pathname: string,
    principal: Principal | null,
    ctx: FeatureCtx,
  ): Promise<Response> {
    const fetcher = opts.fetch ?? globalThis.fetch;
    const headers = new Headers();
    const contentType = req.headers.get("content-type");
    if (contentType) headers.set("content-type", contentType);
    headers.set("accept", "application/json");
    const token = opts.upstreamToken ?? ctx.env.CLOUD_TS_CLOUD_V3_TOKEN;
    if (token) headers.set("authorization", `Bearer ${token}`);
    if (principal?.teamId) headers.set("x-cmux-team", principal.teamId);
    if (principal?.userId) headers.set("x-cmux-principal-sub", principal.userId);
    const body = req.method === "GET" || req.method === "HEAD" ? undefined : await req.arrayBuffer();
    const res = await fetcher(`${upstream}${pathname}`, { method: req.method, headers, body });
    const text = await res.text();
    return new Response(text, {
      status: res.status,
      headers: { "content-type": res.headers.get("content-type") ?? "application/json" },
    });
  }

  function gated(ctx: FeatureCtx, pathnameOf: (req: Request & { params: Record<string, string> }) => string, local: RouteHandler): RouteHandler {
    return async (req, rc) => {
      if (!enabledIn(ctx)) {
        return Response.json({ error: "cloud v3 is not enabled", code: "cloud_v3_disabled" }, { status: 404 });
      }
      const upstream = upstreamIn(ctx);
      if (upstream) {
        return forwardUpstream(upstream, req, pathnameOf(req), rc.principal, ctx);
      }
      return local(req, rc);
    };
  }

  return {
    name: "cloud-v3",
    workspaceCapability(ctx: FeatureCtx): WorkspaceRuntimeCapability {
      if (!enabledIn(ctx)) return DISABLED_CAPABILITY;
      return { enabled: true, forkModes: [...forkModes] };
    },
    routes(ctx) {
      return {
        "POST /v1/cloud-v3/home": gated(
          ctx,
          () => "/v1/cloud-v3/home",
          async (req, rc) => {
            let body: Record<string, unknown>;
            try {
              body = await readJsonBody(req);
            } catch (e) {
              return Response.json({ error: (e as Error).message, code: "invalid_request" }, { status: 400 });
            }
            const teamId = rc.principal?.teamId ?? null;
            const ownerId = rc.principal?.userId ?? null;
            const homeKey = typeof body.homeKey === "string" ? body.homeKey.trim() : undefined;
            const requestedId = cleanWorkspaceId(typeof body.workspaceId === "string" ? body.workspaceId : undefined);
            const scopeKey = `${teamId ?? "default"}::${ownerId ?? "anon"}::${requestedId ?? homeKey ?? "home"}`;
            const existing = homes.get(scopeKey);
            if (existing) {
              return Response.json({ ...existing, created: false });
            }
            const workspaceId = requestedId ?? deterministicHomeId(teamId, ownerId, homeKey);
            const cwd = typeof body.cwd === "string" && body.cwd.trim() ? body.cwd.trim() : `/home/cmux/${workspaceId}`;
            const home: CloudV3HomeResponse = {
              workspaceId,
              status: "ready",
              created: true,
              teamId,
              ownerId,
              cwd,
            };
            homes.set(scopeKey, home);
            return Response.json(home);
          },
        ),

        "POST /v1/cloud-v3/home/exec": gated(
          ctx,
          () => "/v1/cloud-v3/home/exec",
          async (req, rc) => {
            let body: Record<string, unknown>;
            try {
              body = await readJsonBody(req);
            } catch (e) {
              return Response.json({ error: (e as Error).message, code: "invalid_request" }, { status: 400 });
            }
            const command = typeof body.command === "string" ? body.command : "";
            if (!command.trim()) {
              return Response.json({ error: "command is required", code: "invalid_request" }, { status: 400 });
            }
            const workspaceId =
              cleanWorkspaceId(typeof body.workspaceId === "string" ? body.workspaceId : undefined) ??
              deterministicHomeId(rc.principal?.teamId ?? null, rc.principal?.userId ?? null);
            const execReq: CloudV3HomeExecRequest = {
              workspaceId,
              ...(typeof body.threadId === "string" ? { threadId: body.threadId } : {}),
              command,
              ...(typeof body.cwd === "string" ? { cwd: body.cwd } : {}),
            };
            if (!opts.handlers?.exec) {
              return Response.json(
                { error: "cloud v3 home exec upstream is not configured", code: "cloud_v3_exec_unconfigured" },
                { status: 501 },
              );
            }
            const res = await opts.handlers.exec(execReq, rc.principal);
            return Response.json(res);
          },
        ),

        "GET /v1/cloud-v3/versions": gated(
          ctx,
          () => "/v1/cloud-v3/versions",
          () => {
            const payload: CloudV3VersionsResponse = {
              version: opts.version ?? CLOUD_V3_DEFAULT_VERSION,
              protocolVersion: CLOUD_V3_PROTOCOL_VERSION,
              homeReady: true,
              capabilities: ["home", "home_exec", "oauth_refresh_singleflight", "workspace_prewarm"],
            };
            return Response.json(payload);
          },
        ),

        "POST /v1/cloud-v3/oauth/refresh-singleflight": gated(
          ctx,
          () => "/v1/cloud-v3/oauth/refresh-singleflight",
          async (req, rc) => {
            let body: Record<string, unknown>;
            try {
              body = await readJsonBody(req);
            } catch (e) {
              return Response.json({ error: (e as Error).message, code: "invalid_request" }, { status: 400 });
            }
            const provider = typeof body.provider === "string" ? body.provider.trim() : "";
            if (!provider) {
              return Response.json({ error: "provider is required", code: "invalid_request" }, { status: 400 });
            }
            const accountKey =
              typeof body.accountKey === "string" && body.accountKey.trim()
                ? body.accountKey.trim()
                : (rc.principal?.userId ?? "default");
            const refreshReq: CloudV3OAuthRefreshRequest = {
              provider,
              accountKey,
              ...(typeof body.threadId === "string" ? { threadId: body.threadId } : {}),
              ...(typeof body.expiresAt === "number" ? { expiresAt: body.expiresAt } : {}),
            };
            const scopeKey = `${rc.principal?.teamId ?? "default"}::${rc.principal?.userId ?? "anon"}::${provider}::${accountKey}`;
            const existing = oauthInFlight.get(scopeKey);
            if (existing) {
              const joined = await existing;
              return Response.json({ ...joined, coalesced: true } satisfies CloudV3OAuthRefreshResponse);
            }
            const run = Promise.resolve()
              .then(async (): Promise<Omit<CloudV3OAuthRefreshResponse, "coalesced">> => {
                if (opts.handlers?.refreshOAuth) {
                  return await opts.handlers.refreshOAuth(refreshReq, rc.principal);
                }
                const now = Date.now();
                return {
                  ok: true,
                  provider,
                  accountKey,
                  refreshedAt: now,
                  expiresAt: now + 3_600_000,
                };
              });
            let tracked!: Promise<Omit<CloudV3OAuthRefreshResponse, "coalesced">>;
            tracked = run.finally(() => {
              if (oauthInFlight.get(scopeKey) === tracked) oauthInFlight.delete(scopeKey);
            });
            oauthInFlight.set(scopeKey, tracked);
            const result = await tracked;
            return Response.json({ ...result, coalesced: false } satisfies CloudV3OAuthRefreshResponse);
          },
        ),

        "POST /v1/workspaces/:id/prewarm": gated(
          ctx,
          (req) => `/v1/workspaces/${encodeURIComponent(req.params.id ?? "")}/prewarm`,
          async (req, rc) => {
            const workspaceId = cleanWorkspaceId(req.params.id);
            if (!workspaceId) {
              return Response.json({ error: "invalid workspace id", code: "invalid_request" }, { status: 400 });
            }
            if (opts.handlers?.prewarmWorkspace) {
              return Response.json(await opts.handlers.prewarmWorkspace(workspaceId, rc.principal));
            }
            return Response.json({ ok: true, workspaceId, state: "ready" });
          },
        ),
      };
    },
  };
}

export const cloudV3 = cloudV3Feature();
