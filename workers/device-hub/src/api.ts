/**
 * The device hub's machine-readable HTTP contract.
 *
 * Keep this table in lockstep with the public branches in index.ts and UserDO.
 * `scripts/generate-api.ts` writes the checked-in document served by GET /v1/api.
 */

export type ApiMethod = "GET" | "POST" | "PATCH" | "PUT" | "DELETE";
export type ApiAuth = "public" | "session" | "signed-device" | "session+signed-device";

export interface ApiRoute {
  readonly method: ApiMethod;
  readonly path: string;
  readonly auth: ApiAuth;
  readonly capability: "device-hub.v1";
  readonly websocket?: true;
}

const route = (method: ApiMethod, path: string, auth: ApiAuth, websocket = false): ApiRoute => ({
  method,
  path,
  auth,
  capability: "device-hub.v1",
  ...(websocket ? { websocket: true as const } : {}),
});

/** Every public worker and User DO route, one method/path per entry. */
export const API_ROUTES = [
  route("GET", "/v1/health", "public"),
  route("POST", "/v1/auth/stack", "public"),
  route("POST", "/v1/auth/device", "signed-device"),
  route("POST", "/v1/auth/machine", "public"),
  route("POST", "/v1/devices", "session+signed-device"),
  route("POST", "/v1/auth/device/anchor", "session+signed-device"),
  route("GET", "/v1/api", "session+signed-device"),
  route("GET", "/v1/me", "session+signed-device"),
  route("GET", "/v1/user/ws", "session+signed-device", true),
  route("GET", "/v1/sessions/:id/ws", "signed-device", true),
  route("GET", "/v1/devices", "session+signed-device"),
  route("PATCH", "/v1/devices/:id", "session+signed-device"),
  route("DELETE", "/v1/devices/:id", "session+signed-device"),
  route("PUT", "/v1/devices/:id/mac-screen", "session+signed-device"),
  route("PUT", "/v1/devices/:id/screen-share", "session+signed-device"),
  route("POST", "/v1/devices/:id/sign-out", "session+signed-device"),
  route("POST", "/v1/devices/:id/share-approval", "session+signed-device"),
  route("POST", "/v1/devices/:id/control-approval", "session+signed-device"),
  route("GET", "/v1/permissions", "session+signed-device"),
  route("PUT", "/v1/permissions/:hostId/:viewerId", "session+signed-device"),
  route("GET", "/v1/sessions", "session+signed-device"),
  route("POST", "/v1/sessions", "session+signed-device"),
  route("POST", "/v1/sessions/:id/decision", "session+signed-device"),
  route("POST", "/v1/sessions/:id/end", "session+signed-device"),
  route("POST", "/v1/sessions/:id/reattach", "session+signed-device"),
  route("POST", "/v1/sessions/:id/ice", "session+signed-device"),
  route("POST", "/v1/sessions/:id/move", "session+signed-device"),
  route("GET", "/v1/relays", "session+signed-device"),
  route("PUT", "/v1/relays/:id", "session+signed-device"),
  route("DELETE", "/v1/relays/:id", "session+signed-device"),
  route("GET", "/v1/settings", "session+signed-device"),
  route("PUT", "/v1/settings", "session+signed-device"),
  route("GET", "/v1/audit", "session+signed-device"),
] as const satisfies readonly ApiRoute[];

export interface ApiDocument {
  readonly registry: "cmux.api/1";
  readonly surface: {
    readonly id: "device-hub";
    readonly transport: "http";
    readonly version: 1;
  };
  readonly capabilities: readonly ["device-hub.v1"];
  readonly routes: readonly ApiRoute[];
}

export const API_DOCUMENT: ApiDocument = {
  registry: "cmux.api/1",
  surface: { id: "device-hub", transport: "http", version: 1 },
  capabilities: ["device-hub.v1"],
  routes: API_ROUTES,
};
