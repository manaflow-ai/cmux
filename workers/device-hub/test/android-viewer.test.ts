import { describe, expect, it } from "vitest";
import { approvedSession, Device, signIn } from "./helpers";

async function pair() {
  const account = await signIn();
  const host = await Device.create(account, "Studio", "macos");
  const viewer = await Device.create(account, "Phone", "android");
  await host.register();
  await host.share();
  await viewer.register();
  await host.connect();
  await viewer.connect();
  return { host, viewer };
}

describe("Android screen viewer", () => {
  it("registers, lists and opens a signed viewer socket for a permitted Mac", async () => {
    const { host, viewer } = await pair();
    const devices = (await host.call("GET", "/v1/devices")).json.devices;
    expect(devices).toContainEqual(expect.objectContaining({
      id: viewer.id, platform: "android", online: true, macScreenShared: false,
    }));
    const { vt, ht } = await approvedSession(host, viewer, "full");
    expect(vt).toMatchObject({ role: "viewer", scope: "full", peer: { id: host.id } });
    expect(ht).toMatchObject({ role: "host", scope: "full", peer: { id: viewer.id } });
    expect((await viewer.signal(vt)).status).toBe(101);
  });

  it("honors the host's stored denial", async () => {
    const { host, viewer } = await pair();
    const denied = await host.call("PUT", `/v1/permissions/${host.id}/${viewer.id}`, { scope: "none" });
    expect(denied.status).toBe(200);
    const result = await viewer.call("POST", "/v1/sessions", { hostId: host.id, scope: "view" });
    expect([result.status, result.json.error.code]).toEqual([403, "permission_none"]);
  });

  it("cannot share or anchor its own device key for unattended hosting", async () => {
    const { host, viewer } = await pair();
    const share = await viewer.call("PUT", `/v1/devices/${viewer.id}/mac-screen`, { shared: true });
    const anchor = await viewer.call("POST", "/v1/auth/device/anchor", {});
    for (const result of [share, anchor]) {
      expect([result.status, result.json.error.code]).toEqual([403, "not_host"]);
    }
    const reversed = await host.call("POST", "/v1/sessions", { hostId: viewer.id, scope: "view" });
    expect([reversed.status, reversed.json.error.code]).toEqual([403, "not_shared"]);
  });

  it("keeps hosting state separate when an existing device re-registers", async () => {
    const { host, viewer } = await pair();
    for (const [device, platform] of [[host, "android"], [viewer, "macos"]] as const) {
      const result = await device.call("POST", "/v1/devices", {
        id: device.id, name: device.name, platform, signingKey: device.signingKey, agreementKey: device.agreementKey,
      });
      expect([result.status, result.json.error.code]).toEqual([400, "bad_request"]);
    }
    expect((await viewer.register()).json.device.macScreenShared).toBe(false);
    expect((await host.register()).json.device.macScreenShared).toBe(true);
  });
});
