import { describe, expect, test } from "bun:test";
import { NO_WARM_PATH, OWN_LOGIN_CHECK, ownLoginCheck, preclaimSkipReason, spareLoginReceipt, stubCodexAuth, WARM_HOME_COMMAND, warmHomeCommand, warmMissText, warmSpareOnly } from "./cloud-journey";
import { FIXTURE_LOGIN, runJourney } from "./cloud-journey-fake";

// The journey plays the app's part on a warm spare (--preclaim-login): before create it copies the login on the
// spare's cloud.spare.ready, and after the claim a login receipt for the machine leaves only the post-bind check.
describe("the production journey copies the login on spare.ready, as the app's SpareReady path", () => {
  test("ordinary and warmed journeys request the app's machine size, so the warm pool can satisfy either", () => {
    for (const preclaim of [undefined, { receipt: true }]) {
      const { steps, log } = runJourney({ preclaim, login: FIXTURE_LOGIN });
      expect(steps.find((step) => step.step === "create machine")?.status).toBe("pass");
      const sizes = log.filter((line) => line.startsWith("create size ")).map((line) => JSON.parse(line.slice("create size ".length)));
      expect(sizes).toEqual([{ cpu: 2, memory_mb: 4096, disk_mb: 20480 }]);
    }
  });

  test("with a receipt, the full copy after bind is skipped and only the post-bind check runs", () => {
    const { steps, probe, log } = runJourney({ preclaim: { receipt: true }, login: FIXTURE_LOGIN });
    const create = log.indexOf("create");
    expect(create).toBeGreaterThan(-1);
    // The copy happened on the spare, before create; none after it.
    expect(log.slice(0, create)).toContain("fs/write credential");
    expect(log.slice(create)).not.toContain("fs/write credential");
    // The app reads the receipt from its ledger and runs no launcher check before the chat: the journey's check
    // still runs, after the first text, so it is outside create_to_first_text_ms.
    expect(log.slice(create)).toContain("own-login check");
    const pre = steps.find((s) => s.step === "preclaim login (spare.ready)");
    expect(pre?.status).toBe("pass");
    const login = steps.find((s) => s.step === "pass Claude login");
    expect(login?.status).toBe("pass");
    expect(login?.detail).toContain("receipt installed");
    const names = steps.map((s) => s.step);
    const launcher = names.indexOf("login seen by the launcher");
    expect(steps[launcher]?.status).toBe("pass");
    expect(launcher).toBeGreaterThan(names.indexOf("reply"));
    expect(names.indexOf("reply")).toBeGreaterThan(-1);
    expect(probe.login_path).toBe("receipt");
    expect(probe.outcome).toBe("ok");
    // Before create, so outside the first-text window.
    expect(pre?.fields?.create_marks_ms).toBeUndefined();
  });

  // A miss no longer pays a post-bind login copy: the login goes with the agent's start (cmux#50935).
  test("without a receipt, the login goes with the agent's start, never a copy after bind", () => {
    const { steps, probe, log } = runJourney({ preclaim: { receipt: false }, login: FIXTURE_LOGIN });
    const create = log.indexOf("create");
    expect(log.slice(create)).not.toContain("fs/write credential");
    const login = steps.find((s) => s.step === "pass Claude login");
    expect(login?.status).toBe("pass");
    expect(login?.detail).toContain("given to the agent at its start");
    expect(probe.login_path).toBe("launch");
  });

  test("the warm goes to client-config's platform_origin, never the API host (an empty 404 there)", () => {
    // Every production journey from 11-18 to 11-20 skipped this step with "the cmux platform refused the reservation
    // (404 )": the warm named cloud-api.cmux.dev, which forwards no /v1/machines/reservations. The fake cmux-tui refuses
    // the same way unless the request names the platform, so a pass here means the warm reached it.
    const { steps } = runJourney({ preclaim: { receipt: true }, login: FIXTURE_LOGIN });
    const pre = steps.find((s) => s.step === "preclaim login (spare.ready)");
    expect(pre?.detail ?? "").not.toContain("refused");
    expect(pre?.status).toBe("pass");
  });

  test("without --v1-spare-warm the retired warm is never asked: the step skips naming no warm path, not a 404", () => {
    // cmux-platform#3568 retired POST /v1/cloud/spare/warm with Cloud v1; every run after it skipped with "the cmux
    // platform refused the reservation (404 )" and measured a cold create anyway.
    const { steps, log, probe } = runJourney({ preclaim: { receipt: true, noV1Warm: true }, login: FIXTURE_LOGIN });
    const pre = steps.find((s) => s.step === "preclaim login (spare.ready)");
    expect(pre?.status).toBe("skip");
    expect(pre?.detail).toBe(NO_WARM_PATH);
    expect(pre?.detail ?? "").not.toContain("refused");
    expect(log).not.toContain("fs/write credential");
    expect(steps.find((s) => s.step === "create machine")?.status).toBe("pass");
    expect(probe.login_path).toBe("launch");
  });

  test("without --preclaim-login the login goes with the agent's start, as the app sends it (cmux#40159), never a copy", () => {
    const { steps, probe, log } = runJourney({ login: FIXTURE_LOGIN });
    expect(steps.find((s) => s.step === "preclaim login (spare.ready)")).toBeUndefined();
    expect(log).not.toContain("fs/write credential");
    expect(probe.login_path).toBe("launch");
  });
});

// The codex stub leg skipped warm-home: the spare copy was Claude's only, so no spare was prepared for its reserved
// home chat, and the warm-home it would have sent named no shape, which warms the default harness.
describe("a Codex stub leg prepares its spare and warms a Codex home chat", () => {
  const base = { agent: "codex", modelStub: true, login: stubCodexAuth(), gatewayAny: false, skipped: false };

  test("the stub leg copies its stub sign-in; a real Codex leg and a harness without a login copy none", () => {
    expect(preclaimSkipReason({ ...base, provider: "codex" })).toBeNull();
    expect(preclaimSkipReason({ ...base, provider: "claude", agent: "claude", login: FIXTURE_LOGIN })).toBeNull();
    expect(preclaimSkipReason({ ...base, provider: "claude", agent: "claude", modelStub: false, login: FIXTURE_LOGIN })).toBeNull();
    expect(preclaimSkipReason({ ...base, provider: "codex", modelStub: false })).toContain("real Codex leg");
    expect(preclaimSkipReason({ ...base, provider: undefined, agent: "opencode" })).toContain("agent opencode");
    expect(preclaimSkipReason({ ...base, provider: "codex", gatewayAny: true })).toContain("--gateway");
    expect(preclaimSkipReason({ ...base, provider: "codex", login: "" })).toBe("no login to copy");
    expect(preclaimSkipReason({ ...base, provider: "codex", skipped: true })).toBe("--skip");
  });

  test("the own-login check names the copied provider", () => {
    expect(ownLoginCheck("codex")).toContain("cmux_agent_has_own_login codex && echo own-login");
    expect(OWN_LOGIN_CHECK).toBe(ownLoginCheck("claude"));
  });

  test("warm-home names the Codex shape as spare_shapes.rs does; Claude's stays the bare command", () => {
    expect(warmHomeCommand("claude")).toBe(WARM_HOME_COMMAND);
    expect(warmHomeCommand("claude", "claude-sonnet-5-5")).toBe(WARM_HOME_COMMAND);
    expect(warmHomeCommand("codex")).toContain("warm-home --wait --shape 'codex' 2>/dev/null");
    expect(warmHomeCommand("codex", "gpt-5.5")).toContain("warm-home --wait --shape 'codex:gpt-5.5' 2>/dev/null");
    expect(warmHomeCommand("codex", "it's")).toContain("--shape 'codex:it'\\''s' 2>/dev/null");
  });

  test("a Codex spare's receipt is its own install on the claimed machine, not the Claude-only ledger", async () => {
    const prepared = { spare: "vm_spare", generation: undefined, leaseId: null, request: {}, provider: "codex" as const };
    const api = { origin: "https://fixture.invalid", bearer: "", team: undefined } as any;
    // No cmux-tui runs: a ledger read would always answer not installed for Codex (spare_warm.rs COPIED_PROVIDER).
    expect(await spareLoginReceipt("/nonexistent/cmux-tui", api, "/nonexistent", "", prepared, "vm_spare")).toBe(true);
    expect(await spareLoginReceipt("/nonexistent/cmux-tui", api, "/nonexistent", "", prepared, "vm_other")).toBe(false);
  });
});

describe("a warm that names no spare says why", () => {
  test("the platform's reason, why, pool count, skips and fill outcome ride the row", () => {
    expect(warmMissText({ machine: null, reason: "spare.none", spares: 2, spare_skips: { capped: 2, warming: 0 }, fill: { outcome: "not_due", at: 1 } }))
      .toBe("reason spare.none; spares 2; skips capped 2; fill not_due");
    expect(warmMissText({ machine: null, reason: "not_eligible", why: "no_scaler" })).toBe("reason not_eligible; why no_scaler");
  });
  test("free text, ids and empty answers add nothing", () => {
    expect(warmMissText({ machine: null, reason: "vm_6c5a4e7008cad4b718fa", why: "Owner Said No" })).toBe("");
    expect(warmMissText({})).toBe("");
    expect(warmMissText(null)).toBe("");
  });
  test("the login-less warm (a non-Claude leg) carries it too", async () => {
    const api = { origin: "https://x", bearer: "b", team: "t" } as any;
    const got = await warmSpareOnly({ api, cmux: "", stateDir: "", installToken: "", request: {}, warm: async () => ({ machine: null, reason: "spare.none", spares: 0 }) });
    expect(got.spare).toBeNull();
    expect(got.warmMiss).toBe("reason spare.none; spares 0");
  });
});
