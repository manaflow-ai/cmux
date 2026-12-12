import { describe, expect, test } from "bun:test";
import { activeInstallToken, Api, expiresAtMs, installChallengeParams, scopedInstallForMachines } from "./cloud-journey";

// Job 139905166641: the install token (600 s) was minted at 12:33:45 and connect_info read it at 12:45:12 -> HTTP 401.
describe("an install token the journey holds past its 600 s", () => {
  test("expires_at in seconds or ms; none means never", () => {
    expect(expiresAtMs(1_795_697_000)).toBe(1_795_697_000_000);
    expect(expiresAtMs(1_795_697_000_000)).toBe(1_795_697_000_000);
    expect(expiresAtMs(Number(undefined))).toBe(Infinity);
    expect(expiresAtMs(0)).toBe(Infinity);
  });

  test("a token with under a minute left is minted again before the call; a fresh one is not", async () => {
    const api = new Api("http://127.0.0.1:1");
    let mints = 0;
    api.bearer = "old";
    api.remint = async () => ({ token: `new-${++mints}`, expiresAt: Date.now() + 600_000 });
    api.expiresAt = Date.now() + 30_000;
    await api.fresh();
    expect(api.bearer).toBe("new-1");
    await api.fresh();
    expect(api.bearer).toBe("new-1");
    expect(mints).toBe(1);
  });

  test("an Api with no remint keeps its bearer", async () => {
    const api = new Api("http://127.0.0.1:1");
    api.bearer = "kept";
    api.expiresAt = 0;
    await api.fresh();
    expect(api.bearer).toBe("kept");
  });

  test("the shared-team mint becomes the active install token", () => {
    const install = { id: "install", token: "personal", expiresAt: 10, team: "personal-team" };
    expect(activeInstallToken(install, { token: "shared", expiresAt: 20, team: "shared-team" })).toEqual({
      id: "install",
      token: "shared",
      expiresAt: 20,
      team: "shared-team",
    });
  });

  test("the original install remains active when no shared-team mint exists", () => {
    const install = { id: "install", token: "personal", expiresAt: 10 };
    expect(activeInstallToken(install)).toBe(install);
  });

  test("the shared-team mint is promoted only when the machines are made in that team", () => {
    const scoped = { token: "shared", expiresAt: 20, team: "shared-team" };
    expect(scopedInstallForMachines(scoped, "shared-team")).toBe(scoped);
    // No --team: the machine is made in the default team, and connect_info with the shared-team token reads not_found.
    expect(scopedInstallForMachines(scoped, undefined)).toBeUndefined();
    expect(scopedInstallForMachines(scoped, "other-team")).toBeUndefined();
    expect(scopedInstallForMachines(undefined, "shared-team")).toBeUndefined();
  });

  test("a team is included in a challenge only when supplied", () => {
    expect(installChallengeParams("user", "install")).toEqual({ user: "user", install: "install" });
    expect(installChallengeParams("user", "install", "team")).toEqual({ user: "user", install: "install", team: "team" });
  });
});
