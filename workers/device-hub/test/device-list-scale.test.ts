import { runInDurableObject } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { Device, hubEnv, signIn } from "./helpers";

describe("device list at probe-account scale", () => {
  it("lists thousands of records without one socket lookup per row", async () => {
    const account = await signIn();
    const reader = await Device.create(account, "reader");
    await reader.register();

    const stub = hubEnv.USER_DO.get(hubEnv.USER_DO.idFromName(account.userId));
    await runInDurableObject(stub, (_instance, state) => {
      const now = Date.now();
      for (let i = 0; i < 7_600; i++) {
        const id = `00000000-0000-4000-8000-${i.toString(16).padStart(12, "0")}`;
        state.storage.sql.exec(
          "INSERT INTO devices(id, name, platform, signing_key, agreement_key, created_at, last_seen_at) VALUES (?, ?, 'macos', 'k', 'k', ?, ?)",
          id,
          `probe-${i}`,
          now + i,
          now + i,
        );
      }
    });

    const result = await reader.call("GET", "/v1/devices");
    expect(result.status, JSON.stringify(result.json)).toBe(200);
    expect(result.json.devices).toHaveLength(7_601);
    expect(result.json.devices.at(-1)).toMatchObject({ name: "probe-7599", online: false });
  });
});
