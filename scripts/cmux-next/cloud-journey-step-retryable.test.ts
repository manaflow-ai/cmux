import { describe, expect, test } from "bun:test";
// A namespace import, so on a base without the export the tests fail on their assertions, not at load.
import * as CJ from "./cloud-journey.ts";
const { Journey } = CJ;

process.env.CLOUD_JOURNEY_STEP_RETRY_DELAY_MS ??= "0";

// Runs 46430509188, 46428483661, 46411369856: one step each went red on an error the platform marked retryable:true
// (acpmux restarting, credentials.pending, a create on provider.unavailable), and the deploy rolled staging back.
const RETRYABLE = 'agent/credentials.update: {"code":-32000,"data":{"reason":"credentials.pending","retryable":true},"message":"pending"}';

describe("a step that fails retryable:true runs once more", () => {
  test("retryable, then pass: green, the retry is in the detail", async () => {
    const J = new Journey({ name: "fixture" } as any, null, {});
    let calls = 0;
    const v = await J.step("credential re-sent", async () => {
      if (++calls === 1) throw new Error(RETRYABLE);
      return { value: 7, detail: "sent" };
    });
    expect(v).toBe(7);
    expect(calls).toBe(2);
    expect(J.steps).toHaveLength(1);
    expect(J.steps[0].status).toBe("pass");
    expect(J.steps[0].detail).toContain(CJ.STEP_RETRY_NOTE);
  });

  test("retryable twice: red, run only twice", async () => {
    const J = new Journey({ name: "fixture" } as any, null, {});
    let calls = 0;
    const e = await J.step("start agent", async () => { calls++; throw new Error("acpmux is restarting; this request was cut before its answer"); }).catch((x) => x);
    expect(e).toBeInstanceOf(Error);
    expect(calls).toBe(2);
    expect(J.steps.map((s) => s.status)).toEqual(["fail"]);
    expect(J.steps[0].detail).toContain(CJ.STEP_RETRY_NOTE);
  });

  test("not retryable: red at once, run once", async () => {
    const J = new Journey({ name: "fixture" } as any, null, {});
    let calls = 0;
    await J.step("reply", async () => { calls++; throw new Error('{"code":"bad","retryable":false}'); }).catch(() => {});
    await J.step("reply 2", async () => { calls++; throw new Error("expected PONG, got PING"); }).catch(() => {});
    expect(calls).toBe(2);
    expect(J.steps.map((s) => s.status)).toEqual(["fail", "fail"]);
  });

  test("a run retries at most STEP_RETRY_CAP steps", async () => {
    const J = new Journey({ name: "fixture" } as any, null, {});
    let calls = 0;
    for (let i = 0; i < CJ.STEP_RETRY_CAP + 2; i++) await J.step(`s${i}`, async () => { calls++; throw new Error(RETRYABLE); }).catch(() => {});
    expect(J.stepRetries).toBe(CJ.STEP_RETRY_CAP);
    expect(calls).toBe(2 * CJ.STEP_RETRY_CAP + 2);
  });

  test("stepErrorRetryable reads the platform's marks", () => {
    expect(CJ.stepErrorRetryable(new Error(RETRYABLE))).toBe(true);
    expect(CJ.stepErrorRetryable(new Error('mutation.indeterminate {"retryable": true}'))).toBe(true);
    expect(CJ.stepErrorRetryable(new Error("acpmux is restarting"))).toBe(true);
    expect(CJ.stepErrorRetryable(new Error('{"retryable":false}'))).toBe(false);
    expect(CJ.stepErrorRetryable(new Error("timeout"))).toBe(false);
  });

  // Gateway E2E run 48977956213: the client-session mint answered HTTP 502 "cloud.provider.unavailable" (the VM
  // provider was down for a moment), the step failed at once and the base read red on an outage it did not cause.
  test("the provider's own outage code is retryable, and is asked once more", async () => {
    const outage = 'client-session: HTTP 502 "cloud.provider.unavailable"';
    expect(CJ.stepErrorRetryable(new Error(outage))).toBe(true);
    expect(CJ.stepErrorRetryable(new Error('client-session: HTTP 502 {"code":"cloud.provider.unavailable","retryable":false}'))).toBe(false);
    const J = new Journey({ name: "fixture" } as any, null, {});
    let calls = 0;
    await J.step("the person's proxy on the gateway machine (stub)", async () => { calls++; throw new Error(outage); }).catch(() => {});
    expect(calls).toBe(2);
    expect(J.steps[0].detail).toContain(CJ.STEP_RETRY_NOTE);
  });
});

// The API client's own owner.unreachable retry is not stacked with a step retry: cloud-journey.test.ts's
// "read() reads once more, and a second owner.unreachable fails the step naming the retry" pins two calls.
