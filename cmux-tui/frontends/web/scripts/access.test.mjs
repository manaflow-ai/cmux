import { describe, expect, it } from "vitest";
import { Devices, deviceOf, refusal, throughGate } from "./access.mjs";

const SECRET = "s".repeat(43);
const access = { origins: ["https://mac.example.ts.net:8450"] };
const good = { host: "mac.example.ts.net:8450", origin: access.origins[0], upgrade: true, funnel: false };

describe("the gate", () => {
  it("passes only the secret path, and takes it off", () => {
    expect(throughGate(`/${SECRET}/session`, SECRET)).toBe("/session");
    expect(throughGate(`/${SECRET}/`, SECRET)).toBe("/");
    for (const path of ["/session", "/", "", `/${SECRET}x/session`, `//${SECRET}/session`, `/a/${SECRET}/session`])
      expect(throughGate(path, SECRET)).toBeNull();
  });
  it("stays shut when no real secret is set", () => {
    expect(throughGate("//session", "")).toBeNull();
    expect(throughGate("/short/session", "short")).toBeNull();
  });
});

describe("a request", () => {
  it("goes on to the sign-in from this page's own address", () => {
    expect(refusal(good, access)).toBeNull();
    expect(refusal({ ...good, upgrade: false, origin: null }, access)).toBeNull();
  });
  it("is refused for another host or page, and from the open internet", () => {
    expect(refusal({ ...good, host: "evil.example:8450" }, access)).toBe("host");
    expect(refusal({ ...good, host: null }, access)).toBe("host");
    expect(refusal({ ...good, origin: "https://evil.example" }, access)).toBe("origin");
    expect(refusal({ ...good, origin: null }, access)).toBe("origin");
    expect(refusal({ ...good, funnel: true }, access)).toBe("public");
  });
});

describe("a device", () => {
  it("is any that Tailscale knows, with a login or a tag", () => {
    expect(deviceOf({ Node: { StableID: "phone", Name: "my-phone.example.ts.net." } })).toEqual({
      id: "phone",
      name: "my-phone",
    });
    expect(deviceOf({ Node: { StableID: "ci", Name: "", Tags: ["tag:ci"] } })).toEqual({ id: "ci", name: "ci" });
    for (const none of [null, {}, { Node: {} }, { Node: { StableID: "" } }, { Node: { StableID: 1 } }])
      expect(deviceOf(none)).toBeNull();
  });
  it("is unknown when Tailscale gives no answer or the address is not one", async () => {
    const devices = new Devices({ tailscale: "/usr/bin/false" });
    expect(await devices.find("100.64.0.1")).toBeNull();
    expect(await devices.find("--help")).toBeNull();
    expect(await devices.find(null)).toBeNull();
  });
});
