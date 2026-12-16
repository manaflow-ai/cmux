import { describe, expect, it } from "vitest";
import generatedRegistry from "../api.json";
import { DEVICE_HUB_API, DEVICE_HUB_ROUTES } from "../src/api";
import { Device, rawCall, signIn } from "./helpers";

describe("device hub API registry", () => {
  it("serves the generated registry to signed devices", async () => {
    const account = await signIn();
    const device = await Device.create(account);
    await device.register();

    const response = await device.call("GET", "/v1/api");
    expect(response.status, JSON.stringify(response.json)).toBe(200);
    expect(response.json).toEqual(DEVICE_HUB_API);
    expect(response.json.protocol).toBe("cmux.api/1");
    expect(response.json.methods).toHaveLength(DEVICE_HUB_ROUTES.length);
  });

  it("requires both the account session and a device signature", async () => {
    expect((await rawCall("GET", "/v1/api")).status).toBe(401);
    const account = await signIn();
    const device = await Device.create(account);
    await device.register();
    const unsigned = await rawCall("GET", "/v1/api", { headers: { authorization: `Bearer ${account.session}` } });
    expect(unsigned.status).toBe(401);
  });

  it("keeps the committed api.json generated output in sync", () => {
    expect(generatedRegistry).toEqual(DEVICE_HUB_API);
  });

  it("has one registry row for every router route", () => {
    const routes = DEVICE_HUB_API.methods.map((route) => [route.method, route.path, route.name, route.auth]);
    expect(routes).toEqual(DEVICE_HUB_ROUTES.map((route) => [...route]));
    expect(new Set(routes.map((route) => `${route[0]} ${route[1]}`)).size).toBe(routes.length);
    expect(routes).toContainEqual(["GET", "/v1/sessions/:id/ws", "sessions.websocket", "device+ticket"]);
  });
});
