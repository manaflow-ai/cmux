/**
 * The device hub's machine-readable API registry.
 *
 * Keep this route table next to the router. `scripts/generate-api.mjs` writes
 * api.json from this value, and the API endpoint serves the same object after
 * the normal session and device-signature checks.
 */
export const DEVICE_HUB_ROUTES = [
  ["GET", "/v1/health", "health", "none"],
  ["POST", "/v1/auth/stack", "auth.stack", "none"],
  ["POST", "/v1/auth/device", "auth.device", "none"],
  ["POST", "/v1/auth/machine", "auth.machine", "none"],
  ["GET", "/v1/api", "api.list", "session+device"],
  ["GET", "/v1/me", "me.get", "session+device"],
  ["POST", "/v1/devices", "devices.register", "session+device"],
  ["GET", "/v1/devices", "devices.list", "session+device"],
  ["PATCH", "/v1/devices/:id", "devices.rename", "session+device"],
  ["DELETE", "/v1/devices/:id", "devices.remove", "session+device"],
  ["PUT", "/v1/devices/:id/mac-screen", "devices.mac-screen", "session+device"],
  ["PUT", "/v1/devices/:id/screen-share", "devices.screen-share", "session+device"],
  ["POST", "/v1/devices/:id/sign-out", "devices.sign-out", "session+device"],
  ["POST", "/v1/devices/:id/share-approval", "devices.share-approval", "session+device"],
  ["POST", "/v1/devices/:id/control-approval", "devices.control-approval", "session+device"],
  ["POST", "/v1/auth/device/anchor", "auth.device.anchor", "session+device"],
  ["GET", "/v1/permissions", "permissions.list", "session+device"],
  ["PUT", "/v1/permissions/:hostId/:viewerId", "permissions.set", "session+device"],
  ["GET", "/v1/sessions", "sessions.list", "session+device"],
  ["POST", "/v1/sessions", "sessions.request", "session+device"],
  ["POST", "/v1/sessions/:id/move", "sessions.move", "session+device"],
  ["POST", "/v1/sessions/:id/decision", "sessions.decision", "session+device"],
  ["POST", "/v1/sessions/:id/reattach", "sessions.reattach", "session+device"],
  ["POST", "/v1/sessions/:id/end", "sessions.end", "session+device"],
  ["POST", "/v1/sessions/:id/ice", "sessions.ice", "session+device"],
  ["GET", "/v1/sessions/:id/ws", "sessions.websocket", "device+ticket"],
  ["GET", "/v1/relays", "relays.list", "session+device"],
  ["PUT", "/v1/relays/:id", "relays.put", "session+device"],
  ["DELETE", "/v1/relays/:id", "relays.delete", "session+device"],
  ["GET", "/v1/settings", "settings.get", "session+device"],
  ["PUT", "/v1/settings", "settings.put", "session+device"],
  ["GET", "/v1/audit", "audit.list", "session+device"],
  ["GET", "/v1/user/ws", "user.websocket", "session+device"],
] as const;

type RegistryRoute = {
  name: string;
  method: string;
  path: string;
  auth: string;
  input: Record<string, unknown>;
  output: Record<string, unknown>;
};

const openOutput = { type: "object", "x-cmux-open": true, additionalProperties: true };
const routeInput = { type: "object", additionalProperties: true };

export const DEVICE_HUB_API = {
  protocol: "cmux.api/1",
  service: "device-hub",
  transport: "https",
  methods: DEVICE_HUB_ROUTES.map(([method, path, name, auth]): RegistryRoute => ({
    name,
    method,
    path,
    auth,
    input: routeInput,
    output: openOutput,
  })),
  events: [
    { name: "devices.changed", schema: { type: "object", additionalProperties: false } },
    { name: "permissions.changed", schema: { type: "object", additionalProperties: false } },
    { name: "settings.changed", schema: { type: "object", additionalProperties: false } },
    { name: "session.ticket", schema: { type: "object", "x-cmux-open": true, additionalProperties: true } },
    { name: "session.revoked", schema: { type: "object", "x-cmux-open": true, additionalProperties: true } },
  ],
} as const;
