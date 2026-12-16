import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import { API_DOCUMENT, API_ROUTES } from "../src/api";
import { Device, rawCall, signIn } from "./helpers";

const generated = JSON.parse(readFileSync(new URL("../api.json", import.meta.url), "utf8")) as typeof API_DOCUMENT;
const key = (route: { method: string; path: string }) => `${route.method} ${route.path}`;

describe("device-hub API registry", () => {
  it("keeps the generated document equal to the router route table", () => {
    expect(generated).toEqual(API_DOCUMENT);
    const keys = API_ROUTES.map(key);
    expect(new Set(keys).size).toBe(keys.length);
    expect(generated.routes.map(key)).toEqual(keys);
  });

  it("lists every public method and path", () => {
    expect(new Set(API_ROUTES.map(key))).toEqual(
      new Set([
        "GET /v1/health",
        "POST /v1/auth/stack",
        "POST /v1/auth/device",
        "POST /v1/auth/machine",
        "POST /v1/devices",
        "POST /v1/auth/device/anchor",
        "GET /v1/api",
        "GET /v1/me",
        "GET /v1/user/ws",
        "GET /v1/sessions/:id/ws",
        "GET /v1/devices",
        "PATCH /v1/devices/:id",
        "DELETE /v1/devices/:id",
        "PUT /v1/devices/:id/mac-screen",
        "PUT /v1/devices/:id/screen-share",
        "POST /v1/devices/:id/sign-out",
        "POST /v1/devices/:id/share-approval",
        "POST /v1/devices/:id/control-approval",
        "GET /v1/permissions",
        "PUT /v1/permissions/:hostId/:viewerId",
        "GET /v1/sessions",
        "POST /v1/sessions",
        "POST /v1/sessions/:id/decision",
        "POST /v1/sessions/:id/end",
        "POST /v1/sessions/:id/reattach",
        "POST /v1/sessions/:id/ice",
        "POST /v1/sessions/:id/move",
        "GET /v1/relays",
        "PUT /v1/relays/:id",
        "DELETE /v1/relays/:id",
        "GET /v1/settings",
        "PUT /v1/settings",
        "GET /v1/audit",
      ]),
    );
  });

  it("serves the registry only through the same signed device auth as devices", async () => {
    const account = await signIn();
    const device = await Device.create(account);
    expect((await rawCall("GET", "/v1/api")).status).toBe(401);
    await device.register();
    const answer = await device.call("GET", "/v1/api");
    expect(answer.status).toBe(200);
    expect(answer.json).toEqual(generated);
  });
});
