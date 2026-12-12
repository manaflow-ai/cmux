import { runInDurableObject } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { Device, approvedSession, billingPlans, hubEnv, setup, signIn } from "./helpers";

const userStub = (userId: string) => hubEnv.USER_DO.get(hubEnv.USER_DO.idFromName(userId));

/** Milliseconds for a device to get its 101 (the app gives its socket 15 000). */
async function openMs(d: Device): Promise<number> {
  const t = performance.now();
  await d.connect();
  return performance.now() - t;
}

describe("User DO: opening a device socket", () => {
  it("does not grow with the account's device count (2000 stale offline devices)", async () => {
    const account = await signIn();
    const probe = await Device.create(account, "Probe", "macos");
    await probe.register();
    const before = await openMs(probe);
    await runInDurableObject(userStub(account.userId), async (_i, s) => {
      const now = Date.now();
      for (let i = 0; i < 2000; i++) {
        s.storage.sql.exec(
          "INSERT INTO devices(id, name, platform, signing_key, agreement_key, created_at, last_seen_at) VALUES (?, ?, 'macos', 'k', 'k', ?, ?)",
          crypto.randomUUID(),
          `Mac-${i}`,
          now,
          now,
        );
      }
    });
    const again = await Device.create(account, "Probe2", "macos");
    await again.register();
    const after = await openMs(again);
    console.log(`socket open: ${before.toFixed(1)} ms with 1 device, ${after.toFixed(1)} ms with 2002`);
    expect(after).toBeLessThan(1000);
  });

  it("a host with stale approved sessions and a hung billing answer still connects at once, and gets its tickets after", async () => {
    const { account, host } = await setup();
    const sessions: string[] = [];
    for (let i = 0; i < 3; i++) {
      const viewer = await Device.create(account, `Viewer${i}`, "macos");
      await viewer.register();
      await viewer.connect();
      sessions.push((await approvedSession(host, viewer)).sid);
    }
    // The host's socket drops; billing now hangs until its 5 s bound, for each session's resend.
    host.user!.ws.close(1000, "drop");
    await host.user!.waitClosed();
    billingPlans.set(account.sub, "hang");
    try {
      const ms = await openMs(host);
      console.log(`host reconnect with 3 approved sessions and hung billing: ${ms.toFixed(1)} ms`);
      expect(ms).toBeLessThan(1000);
      // The tickets still arrive: the viewer's wait is on the host that has been told of the session.
      for (const sid of sessions) {
        const t = await host.user!.next((f) => f.type === "session.ticket" && f.sessionId === sid, 12_000);
        expect(t.role).toBe("host");
      }
    } finally {
      billingPlans.delete(account.sub);
    }
  }, 30_000);
});
