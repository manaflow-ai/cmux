// The fold names what stopped a turn (hub/stop_cause.rs `stopCause`): "You stopped after" only for
// the person's own Stop or Esc (Leo, 2026-12-08: "it shouldnt really say "you stopped""). In his
// NIGHTLY a 9m 58s turn acpmux interrupted for another agent's message read "You stopped after 9m 58s".
import { expect, test } from "bun:test";
import type { AcpmuxRow } from "../model";
import { translate, type Translate } from "../i18n";
import { turnTimeKey, workedLabel } from "./turns";

const t: Translate = (key, values) => translate(key, values, "en");

const turn = (fields: Partial<AcpmuxRow>): AcpmuxRow => ({
  id: "summary",
  version: 1,
  at: 1_000,
  kind: "turnSummary",
  status: "cancelled",
  durationMs: 598_000,
  ...fields,
});

const cases: [string | undefined, string][] = [
  ["person", "You stopped after 9m 58s"],
  ["requested", "Stopped after 9m 58s"],
  ["agent", "Stopped after 9m 58s"],
  ["stalled", "Stopped after 9m 58s"],
  [undefined, "Stopped after 9m 58s"],
  ["message", "Interrupted by a message after 9m 58s"],
  ["restart", "Interrupted by restart after 9m 58s"],
  ["quit", "Interrupted by quit after 9m 58s"],
  ["moved", "Interrupted by move after 9m 58s"],
];

for (const [cause, label] of cases)
  test(`a turn stopped by ${cause ?? "an unnamed cause"} reads "${label}"`, () => {
    expect(workedLabel(t, turn({ ...(cause ? { stopCause: cause } : {}) }))).toBe(label);
  });

test("only the person's own stop says You stopped", () => {
  for (const [cause] of cases) {
    const said = workedLabel(t, turn({ ...(cause ? { stopCause: cause } : {}) }));
    expect(said.startsWith("You stopped")).toBe(cause === "person");
  }
});

test("a turn a restart cut off (settled failed, outcome_unknown) says the restart, not Failed", () => {
  const cut = turn({
    status: "failed",
    stopCause: "restart",
    error: "the daemon restarted before this turn settled",
  });
  expect(turnTimeKey(cut)).toBe("turn.interruptedByRestart");
  expect(workedLabel(t, cut)).toBe("Interrupted by restart after 9m 58s");
});

test("a failure that names no cause still says Failed after", () => {
  expect(workedLabel(t, turn({ status: "failed" }))).toBe("Failed after 9m 58s");
});
