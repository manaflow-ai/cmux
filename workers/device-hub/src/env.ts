export interface Env {
  USER_DO: DurableObjectNamespace;
  SESSION_DO: DurableObjectNamespace;
  /** Stack Auth projects accepted by /v1/auth/stack (comma list). */
  STACK_PROJECT_IDS?: string;
  /** Fallback single project when STACK_PROJECT_IDS is empty. */
  STACK_PROJECT_ID?: string;
  /** Override for tests and self-hosted Stack; default https://api.stack-auth.com. */
  STACK_API_URL?: string;
  /**
   * cmux web backend per Stack project, asked for the caller's plan before the
   * cmux relay is issued: comma list of `<stackProjectId>=<https origin>`.
   * A project without one never gets the cmux relay. src/billing.ts.
   */
  BILLING_ORIGINS?: string;
  /** Deadline (ms) for the billing lookup; default 5000. */
  BILLING_TIMEOUT_MS?: string;
  /** Public origin for signalURL; empty derives it from the request. */
  PUBLIC_BASE_URL?: string;
  /** Private P-256 JWK (JSON) for account session JWTs. */
  SESSION_KEY?: string;
  /** Private P-256 JWK (JSON) for session tickets. */
  TICKET_KEY?: string;
  TURN_KEY_ID?: string;
  /** Provisional window (ms) for socket-close end reasons; default 3000. */
  CLOSE_GRACE_MS?: string;
  TURN_KEY_API_TOKEN?: string;
  /**
   * Where the cmux relay ICE comes from: `local` (the hub's own mint),
   * `platform-first` (cmux-platform's minter, the local mint on failure) or
   * `platform` (cmux-platform only). Unknown or missing: `local`. src/turn.ts.
   */
  TURN_SOURCE?: string;
  /** cmux-platform origin that mints the relay ICE (`POST /v1/relay/ice-servers`). */
  PLATFORM_TURN_ORIGIN?: string;
  /** Bearer token for that route; missing: the hub mints locally. */
  DEVICE_HUB_TURN_TOKEN?: string;
  /**
   * Our own TURN relay (RFD 0088): comma list of turn:/turns: URLs. With TURN_SELF_SECRET
   * set, the hub mints REST credentials for it and skips Cloudflare and the platform.
   * Unset (the default): no change. src/turn.ts selfTurn.
   */
  TURN_SELF_URLS?: string;
  /**
   * Default shared secret of those relays (eturnal `secret`, coturn `static-auth-secret`):
   * the first relay's. A relay with its own secret has it in `TURN_SELF_SECRET_<HOST>` (host
   * uppercased, non-alphanumerics `_`; src/turn.ts selfTurnSecretName), read by name, so no
   * secret ever leaves the relay that generated it.
   */
  TURN_SELF_SECRET?: string;
  /**
   * Who gets that relay: comma list of hub user ids, or `*` for everyone. Empty or unset:
   * nobody, so setting the relay on a live hub reaches only the accounts named here.
   */
  TURN_SELF_ACCOUNTS?: string;
  /**
   * cmux-platform per Stack project, asked who a joined machine's credential belongs to
   * (`POST /v1/auth/machine`): comma list of `<stackProjectId>=<https origin>`. Empty: the
   * route answers 503. src/machine.ts.
   */
  MACHINE_ORIGINS?: string;
  /** Deadline (ms) for that lookup; default 5000. */
  MACHINE_TIMEOUT_MS?: string;
  /**
   * Which deployment this is: `production` (the top level of wrangler.toml), `dev` (env.dev, and a tag's
   * stack), `test` (vitest.config.ts). Only dev, test and local serve dev build spaces (src/buildSpace.ts).
   */
  ENVIRONMENT?: string;
}

export function csv(value: string | undefined): string[] {
  return (value ?? "")
    .split(",")
    .map((s) => s.trim())
    .filter(Boolean);
}

/** Internal headers set by the Worker for the User DO; stripped from client requests. */
export const USER_HEADER = "x-hub-user-id";
export const ORIGIN_HEADER = "x-hub-origin";
/** The caller's Stack access token, opened from the hub session for the billing lookup. */
export const STACK_TOKEN_HEADER = "x-hub-stack-token";
/** HKDF info for sealing the Stack token inside the hub session (`stk`). */
export const STACK_TOKEN_SEAL_INFO = "device-hub stack token v1";
/** The hub session's scope (`full`, or `host` for a device-key renewal; PROTOCOL.md, Device renewal). */
export const SCOPE_HEADER = "x-hub-scope";
/** A host-scoped session's device: every request of that session must be this device's. */
export const SESSION_DEVICE_HEADER = "x-hub-session-device";
/** A host-scoped session's cmux relay entitlement, recorded at the last anchor (`1` or `0`). */
export const HOST_RELAY_HEADER = "x-hub-host-relay";
/** The request's build space (src/buildSpace.ts), "" for the default space: the User DO hands it to its Session DOs. */
export const SPACE_HEADER = "x-hub-build-space";
