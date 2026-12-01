import { describe, expect, test } from "bun:test";
import { guestDiagnosticsFacts, guestFailedStep, updateFailedStep } from "./cloud-journey-guest-diagnostics";

const raw = (last: string | undefined) => ({
  updater: { code: 0, stdout: JSON.stringify({ off: null, state: { last, last_at: 1 } }) },
});

describe("updateFailedStep", () => {
  test("names the step from the updater's line, never the line", () => {
    expect(updateFailedStep("before the first ready: failed: 400000000 bytes free; the update needs 230607624 and room to spare")).toBe("disk-space");
    expect(updateFailedStep("failed: downloading https://files.cmux.com/x: timed out")).toBe("download");
    expect(updateFailedStep("before the first ready: failed: the restart gate: held")).toBe("restart-gate");
    expect(updateFailedStep("failed: flipping to profile 2: EIO")).toBe("flip");
    expect(updateFailedStep("failed: something new /home/cmux/secret")).toBe("other");
  });
  test("no step for an outcome that did not fail", () => {
    expect(updateFailedStep("current (abc)")).toBeNull();
    expect(updateFailedStep(undefined)).toBeNull();
  });
  test("the facts carry the step and drop the text", () => {
    const facts = guestDiagnosticsFacts(raw("failed: downloading https://files.cmux.com/cmux-tui/d0/machine/cmux-tui: 403"));
    expect(facts.updater.last_failed_step).toBe("download");
    expect(JSON.stringify(facts)).not.toContain("files.cmux.com");
  });
});

describe("the guest's own step code", () => {
  const facts = (state: object) => guestDiagnosticsFacts({ updater: { code: 0, stdout: JSON.stringify({ off: null, state }) } });
  test("a failed look's reason and the first-ready reason are kept as codes", () => {
    const f = facts({ look: { outcome: "failed", reason: "restart-gate", at: 1 },
      first_ready: { image_behind: true, outcome: "on_image", reason: "lock", started_at: 1, finished_at: 2, check_ms: 1 } });
    expect(f.updater.look.reason).toBe("restart-gate");
    expect(f.updater.first_ready.reason).toBe("lock");
    expect(guestFailedStep(f)).toBe("(restart-gate)");
  });
  test("an unknown code is not kept; a guest from before the code has none", () => {
    const f = facts({ look: { outcome: "failed", reason: "/home/cmux/x", at: 1 }, first_ready: { outcome: "on_image" } });
    expect(f.updater.look.reason).toBe("unavailable");
    expect(f.updater.first_ready.reason).toBeNull();
    expect(guestFailedStep(f)).toBe("");
  });
});
