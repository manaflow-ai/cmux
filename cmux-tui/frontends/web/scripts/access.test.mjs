import { describe, expect, it } from "vitest";
import { Devices, allowedDevice, refusal, throughGate } from "./access.mjs";

const SECRET = "s".repeat(43);
const access = { logins: ["me@example.com"], devices: ["phone"], origins: ["https://mac.example.ts.net:8450"] };
const good = { host: "mac.example.ts.net:8450", login: "Me@example.com", origin: access.origins[0], upgrade: true };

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
  it("is let through for this person, from this page", () => {
    expect(refusal(good, access)).toBeNull();
    expect(refusal({ ...good, upgrade: false, origin: null }, access)).toBeNull();
  });
  it("is refused for another host, login or page", () => {
    expect(refusal({ ...good, host: "evil.example:8450" }, access)).toBe("host");
    expect(refusal({ ...good, host: null }, access)).toBe("host");
    expect(refusal({ ...good, login: null }, access)).toBe("login");
    expect(refusal({ ...good, login: "other@example.com" }, access)).toBe("login");
    expect(refusal({ ...good, origin: "https://evil.example" }, access)).toBe("origin");
    expect(refusal({ ...good, origin: null }, access)).toBe("origin");
  });
});

describe("a device", () => {
  const whois = (node, login = "me@example.com") => ({ Node: node, UserProfile: { LoginName: login } });
  it("must be one of those named, on this person's login", () => {
    const phone = { StableID: "phone", Name: "my-phone.example.ts.net." };
    expect(allowedDevice(whois(phone), access)).toEqual({ id: "phone", name: "my-phone", tagged: false });
    expect(allowedDevice(whois({ StableID: "laptop" }), access)).toBeNull();
    expect(allowedDevice(whois(phone, "other@example.com"), access)).toBeNull();
    expect(allowedDevice(whois({ ...phone, Tags: ["tag:ci"] }), access)).toBeNull();
    expect(allowedDevice(null, access)).toBeNull();
    expect(allowedDevice({}, { logins: [], devices: [] })).toBeNull();
  });
  it("with a tag must be named as a tagged one", () => {
    const own = { ...access, tagged: ["work"] };
    const work = { StableID: "work", Name: "work.example.ts.net.", Tags: ["tag:mine"] };
    expect(allowedDevice(whois(work, "tagged-devices"), own)).toEqual({ id: "work", name: "work", tagged: true });
    expect(allowedDevice(whois({ ...work, StableID: "other" }, "tagged-devices"), own)).toBeNull();
    expect(allowedDevice(whois({ ...work, StableID: "phone" }), own)).toBeNull();
    expect(allowedDevice(whois({ ...work, Tags: [] }), own)).toBeNull();
    expect(refusal({ ...good, login: null }, own)).toBeNull();
    expect(refusal({ ...good, login: "other@example.com" }, own)).toBe("login");
  });
  it("is refused when Tailscale gives no answer or the address is not one", async () => {
    const devices = new Devices({ tailscale: "/usr/bin/false", access });
    expect(await devices.find("100.64.0.1")).toBeNull();
    expect(await devices.find("--help")).toBeNull();
    expect(await devices.find(null)).toBeNull();
  });
});
