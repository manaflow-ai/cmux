import { cloudOpByName } from "@cmux/protocol"

/**
 * The strangler forwarder (manaflow-ai/cmux-platform docs/port-cloud-worker.md 3.1, row 1d): a
 * surface named in `PLATFORM_SURFACES` (comma separated, per environment) is served by the platform
 * Worker over the `PLATFORM` service binding; every other request runs the existing handler.
 *
 * Off by default. With `PLATFORM_SURFACES` unset or empty, `platformForward` returns at once without
 * reading the request, so the router behaves exactly as before. A listed surface with no `PLATFORM`
 * binding also stays local (and logs platform.forward.unbound), so a var set ahead of its binding never
 * breaks a route.
 *
 * Called after the entry ticket spend (spendTicketAtEntry), so a forwarded request carries an
 * already spent ticket and each ticket is spent exactly once, by cmux-api. The `wire` surface,
 * which the plan chooses by path before the spend, is not wired here yet.
 */

/** Surfaces this forwarder can hand to the platform. */
export type PlatformSurface = "cloud"

/** The surface of each op owner whose ops (on /v1/ops and /v1/read) can move. Owners not listed always stay. */
export const OWNER_SURFACE: Readonly<Partial<Record<string, PlatformSurface>>> = { "cloud:CloudDO": "cloud" }

const ACPMUX_PATH = /^\/v1\/cloud\/machines\/(vm_[a-z0-9]{20})\/acpmux\/(keyed-start|person-holds)$/
const TRAJECTORY_PATH = /^\/v1\/cloud\/machines\/(vm_[a-z0-9]{20})\/trajectories\/(append|native|list|read|native-read)$/
const CLIENT_SESSION_PATH = /^\/v1\/cloud\/machines\/(vm_[a-z0-9]{20})\/client-session$/
const GUEST_PATH = /^\/v1\/cloud\/machines\/(vm_[a-z0-9]{20})\/(exec|fs\/(?:dir|read|stat|write|mkdir|remove))$/
/** The carrier ticket (cmux-platform CarrierRoute.ts): the machine's Register ticket and a device's Connect ticket for its relay slot. */
const CARRIER_PATH = /^\/v1\/cloud\/machines\/(vm_[a-z0-9]{20})\/carrier$/
/** The team's (or, under /personal, the person's own) inference gateway (cmux-platform InferenceGatewayRoute.ts): its mode and machine, and the gateway's own socket. */
const INFERENCE_GATEWAY_PATH = /^\/v1\/cloud\/inference-gateway(?:\/personal)?(?:\/connect)?$/
/** A machine's SSH endpoint for file push and SCP (cmux-platform SshEndpointRoute.ts, POST). */
const SSH_ENDPOINT_PATH = /^\/v1\/cloud\/machines\/(vm_[a-z0-9]{20})\/ssh-endpoint$/
/** A machine's client access grant (cmux-platform ClientSessionRoute.ts, POST; the older name of client-session). */
const ACCESS_PATH = /^\/v1\/cloud\/machines\/(vm_[a-z0-9]{20})\/access$/
/** A machine's remote desktop (cmux-platform DesktopRoute.ts, GET and POST). */
const DESKTOP_PATH = /^\/v1\/cloud\/machines\/(vm_[a-z0-9]{20})\/desktop$/
/** A machine's live state socket (cmux-platform MachineStateRoute.ts, GET WebSocket upgrade). */
const STATE_PATH = /^\/v1\/cloud\/machines\/(vm_[a-z0-9]{20})\/state$/
/** A machine's shares with teammates: list, create, and revoke one (cmux-platform CarrierShareRoute.ts). */
const SHARES_PATH = /^\/v1\/cloud\/machines\/(vm_[a-z0-9]{20})\/shares(?:\/[^/]+)?$/
/** Cloud apps (cmux-platform CloudApps.ts, RFD 0003): the app records, versions, promote, rollback, grants and process-env that a machine's `cmux app publish` asks for through its agent (cmux-host apps.call), plain segments only. */
const APPS_PATH = /^\/v1\/cloud\/apps(?:\/[A-Za-z0-9_-]+)*$/
/** A send's trace (cmux-platform StartTraceRoute.ts START_TRACES_PATH): the team's list, one trace, its Chrome trace JSON and the client and VM spans posted to it. */
const START_TRACES_PATH = /^\/v1\/cloud\/start-traces(?:\/[A-Za-z0-9_-]{8,80}(?:\/spans|\/chrome)?)?$/
/** The end-to-end encrypted vault (cmux-platform SealedVaultRoute.ts): a person's devices, sealed items and deliveries, and a machine's own deliveries. */
const VAULT_PATH = /^\/v1\/cloud\/vault(\/.*)?$/
/** The signed Cloud capability's mint (cmux-platform#1126 CloudCapabilityRoute.ts), asked at sign-in, a team switch and on Cloud intent. */
const CAPABILITY_PATH = /^\/v1\/cloud\/capability$/
/** Cloud's control plane (cmux-platform src/server/cloudv2, mounted at /v1/cloud/v2): threads, machines, folders and the model route over HTTP, a client's live socket and a machine's own socket (`?token=` sockets, no ticket subprotocol). */
const CLOUD_V2_PATH = /^\/v1\/cloud\/v2(\/.*)?$/
/** The machine routes only cmux-platform serves (cmux-api has no handler for them). */
const PLATFORM_ONLY_PATHS: ReadonlyArray<RegExp> = [CAPABILITY_PATH, /^\/v1\/cloud\/bind$/, /^\/v1\/cloud\/keyset$/, ACPMUX_PATH, CLIENT_SESSION_PATH, GUEST_PATH, TRAJECTORY_PATH, CARRIER_PATH, INFERENCE_GATEWAY_PATH, SSH_ENDPOINT_PATH, ACCESS_PATH, DESKTOP_PATH, STATE_PATH, SHARES_PATH, APPS_PATH, START_TRACES_PATH, VAULT_PATH, CLOUD_V2_PATH]

/** NEXT Cloud's machine routes outside the op path (bind, keyset, keyed acpmux start, client session and access, guest exec and files, trajectories, the carrier ticket, the team's inference gateway, the SSH endpoint, desktop, the state socket and shares), the platform's Native network target read (cmux-platform NativeNetwork.ts), the platform's remote off switch for the Mac's login copy (cmux-platform LoginCopySwitch.ts) and its client config (the app's origins and the backend's create capabilities, cmux-platform Http.ts), which have no op and no route here. Unbound, the client config answers 404 here as before and the app keeps its built-in table. */
const CLOUD_PATHS: ReadonlyArray<RegExp> = [...PLATFORM_ONLY_PATHS, /^\/v1\/host\/network\/target$/, /^\/v1\/cloud\/harness-login-copy$/, /^\/v1\/client-config$/]

/** Whether a path is a NEXT Cloud machine route only cmux-platform serves. */
export const isCloudPath = (path: string): boolean => PLATFORM_ONLY_PATHS.some((p) => p.test(path))

/** The surfaces a `PLATFORM_SURFACES` value turns on; unknown names are ignored. */
export const platformSurfaces = (value: string | undefined): ReadonlySet<PlatformSurface> => {
  const on = new Set<PlatformSurface>()
  for (const name of (value ?? "").split(",")) if (name.trim() === "cloud") on.add("cloud")
  return on
}

/** The op endpoints, with the class of op each accepts (an op of the other class stays local and gets its validation.invalid). */
const OP_ENDPOINTS: Readonly<Record<string, "mutation" | "read">> = { "/v1/ops": "mutation", "/v1/read": "read" }

/** The surface a request belongs to, or undefined (stay local). Reads the body of a clone only for an op endpoint. */
const surfaceOf = async (request: Request, path: string, on: ReadonlySet<PlatformSurface>): Promise<PlatformSurface | undefined> => {
  if (on.has("cloud") && CLOUD_PATHS.some((p) => p.test(path))) return "cloud"
  const endpoint = OP_ENDPOINTS[path]
  if (!endpoint || request.method !== "POST" || !request.body) return undefined
  let op: unknown
  try {
    op = (JSON.parse(await request.clone().text()) as { op?: unknown } | null)?.op
  } catch {
    return undefined
  }
  if (typeof op !== "string") return undefined
  const def = cloudOpByName.get(op)
  if (!def || def.class !== endpoint) return undefined
  const surface = OWNER_SURFACE[def.owner]
  return surface && on.has(surface) ? surface : undefined
}

/** What the forwarder needs of the Worker's env; both are absent until the cutover deploy adds them. */
export interface PlatformForwardEnv {
  readonly PLATFORM?: Fetcher
  readonly PLATFORM_SURFACES?: string
}

/**
 * The platform's response when the request's surface is on and bound, else undefined (run the
 * existing handler). A platform that cannot be reached answers a retryable owner.unreachable: the
 * request is not replayed locally, since the platform may have acted on it.
 */
export const platformForward = async (request: Request, env: PlatformForwardEnv, path: string): Promise<Response | undefined> => {
  if (!env.PLATFORM_SURFACES) return undefined
  const on = platformSurfaces(env.PLATFORM_SURFACES)
  if (on.size === 0) return undefined
  const surface = await surfaceOf(request, path, on)
  if (!surface) return undefined
  if (!env.PLATFORM) {
    console.error(JSON.stringify({ msg: "platform.forward.unbound", surface, message: "PLATFORM_SURFACES names a surface but the PLATFORM binding is absent; serving locally" }))
    return undefined
  }
  try {
    return await env.PLATFORM.fetch(request)
  } catch (e) {
    console.error(JSON.stringify({ msg: "platform.forward.failed", surface, error: String(e).slice(0, 200) }))
    return Response.json({ error: { code: "owner.unreachable", message: "the platform could not be reached; retry", retryable: true } }, { status: 503 })
  }
}
