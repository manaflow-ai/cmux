// Copyright 2026 Manaflow, Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
/**
 * SSH remotes in the cmux app (engine/docs/ssh-remotes.md).
 *
 * Upstream, the desktop shell ran ssh and handed the page a tunnel URL and a bearer token. In cmux
 * the engine on the Mac does that work itself: it copies its bundle to the host, starts the
 * remote engine, keeps the remote token, and serves the remote at
 * `/api/cmux/ssh/remotes/<key>/` on its own origin. This module gives the existing SSH UI and
 * connection code the same bridge methods, backed by those engine routes over the page bridge,
 * so the page still holds no token: the remote environment's base URL is a path on the local
 * engine, and the host attaches the local credential as for every engine request.
 */
import {
  AuthAccessTokenType,
  AuthSessionState,
  AuthStandardClientScopes,
  type AuthAccessTokenResult,
  type DesktopBridge,
  type DesktopDiscoveredSshHost,
  type DesktopSshEnvironmentBootstrap,
  type DesktopSshEnvironmentTarget,
  ExecutionEnvironmentDescriptor,
} from "@cmux-engine/contracts";
import * as Schema from "effect/Schema";

import {
  BRIDGE_HTTP_ORIGIN,
  BRIDGE_WS_ORIGIN,
  isCmuxEngineBridgeAvailable,
} from "./bridgeTransport";

export type SshBridge = Pick<
  DesktopBridge,
  | "discoverSshHosts"
  | "resolveSshHost"
  | "ensureSshEnvironment"
  | "releaseSshTunnelClaim"
  | "disconnectSshEnvironment"
  | "fetchSshEnvironmentDescriptor"
  | "bootstrapSshBearerSession"
  | "fetchSshSessionState"
>;

/**
 * The engine holds the remote's bearer token, so the page's copy is this placeholder. The bridge
 * strips the page's Authorization header and the proxy sends the real token.
 */
const ENGINE_HELD_CREDENTIAL = "cmux-engine-held";

const API = "/api/cmux/ssh";

interface EnsureResponse {
  readonly key: string;
  readonly target: DesktopSshEnvironmentTarget;
  readonly proxyPath: string;
  readonly remotePort: number | null;
  readonly remoteServerKind: "external" | "managed" | null;
}

async function engineRequest<T>(path: string, init?: { method?: string; body?: unknown }) {
  const response = await fetch(`${BRIDGE_HTTP_ORIGIN}${path}`, {
    method: init?.method ?? (init?.body === undefined ? "GET" : "POST"),
    headers: init?.body === undefined ? {} : { "content-type": "application/json" },
    ...(init?.body === undefined ? {} : { body: JSON.stringify(init.body) }),
  });
  const text = await response.text();
  const body: unknown = text.length > 0 ? JSON.parse(text) : null;
  if (!response.ok) {
    const message =
      typeof body === "object" && body !== null && "error" in body
        ? String((body as { error: { message?: unknown } }).error.message ?? "")
        : "";
    throw new Error(message || `The cmux engine answered ${response.status}.`);
  }
  return body as T;
}

const decodeDescriptor = Schema.decodeUnknownPromise(ExecutionEnvironmentDescriptor);
const decodeSessionState = Schema.decodeUnknownPromise(AuthSessionState);

async function remoteJson(httpBaseUrl: string, path: string) {
  const response = await fetch(new URL(path, httpBaseUrl));
  if (!response.ok) {
    throw new Error(`[ssh_http:${response.status}] The remote engine answered ${response.status}.`);
  }
  return (await response.json()) as unknown;
}

export const cmuxSshBridge: SshBridge = {
  discoverSshHosts: () => engineRequest<ReadonlyArray<DesktopDiscoveredSshHost>>(`${API}/hosts`),
  resolveSshHost: (alias) =>
    engineRequest<DesktopSshEnvironmentTarget>(`${API}/resolve`, { body: { alias } }),
  ensureSshEnvironment: async (target, options): Promise<DesktopSshEnvironmentBootstrap> => {
    // Pairing runs inside the engine; the page only learns where the remote is served.
    const ensured = await engineRequest<EnsureResponse>(`${API}/ensure`, {
      body: { target, pair: false },
    });
    return {
      target: ensured.target,
      httpBaseUrl: `${BRIDGE_HTTP_ORIGIN}${ensured.proxyPath}`,
      wsBaseUrl: `${BRIDGE_WS_ORIGIN}${ensured.proxyPath}`,
      pairingToken: options?.issuePairingToken === true ? ENGINE_HELD_CREDENTIAL : null,
      ...(ensured.remotePort === null ? {} : { remotePort: ensured.remotePort }),
      ...(ensured.remoteServerKind === null ? {} : { remoteServerKind: ensured.remoteServerKind }),
    };
  },
  // The engine keeps each tunnel until the machine is removed; there is no claim to release.
  releaseSshTunnelClaim: async () => undefined,
  disconnectSshEnvironment: async (target) => {
    await engineRequest<null>(`${API}/disconnect`, { body: { target } });
  },
  fetchSshEnvironmentDescriptor: async (httpBaseUrl) =>
    decodeDescriptor(await remoteJson(httpBaseUrl, ".well-known/cmux/environment")),
  bootstrapSshBearerSession: async (): Promise<AuthAccessTokenResult> => ({
    access_token: ENGINE_HELD_CREDENTIAL,
    issued_token_type: AuthAccessTokenType,
    token_type: "Bearer",
    expires_in: 365 * 24 * 60 * 60,
    scope: AuthStandardClientScopes.join(" "),
  }),
  fetchSshSessionState: async (httpBaseUrl) =>
    decodeSessionState(await remoteJson(httpBaseUrl, "api/auth/session")),
};

/** The desktop shell's SSH bridge, or in the cmux app the engine-backed one; else none. */
export function sshBridge(): SshBridge | undefined {
  if (typeof window === "undefined") return undefined;
  return window.desktopBridge ?? (isCmuxEngineBridgeAvailable() ? cmuxSshBridge : undefined);
}
