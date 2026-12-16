// Kiro, 2026-12-14: after `kiro-cli login` in the person's own terminal the picker kept Signed out /
// Log In. acpmux's probe listed Kiro's models and read it signed in, but the pane read the signed-out
// rows only on connect and after its own Log In. The rows are read again whenever the set of
// harnesses listing models changes (listedHarnessesKey), so a sign-in anywhere shows within a probe.
import { expect, test } from "bun:test";
import { listedHarnessesKey } from "../src/agent-session/acpmux/signIn";

const harness = (id: string, models: string[], acpmuxHarness: string | null = id) => ({
  id,
  acpmuxHarness,
  models: models.map((model) => ({ id: model })),
});

test("a harness that starts listing models changes the key the signed-out rows are read on", () => {
  const before = listedHarnessesKey({ harnesses: [harness("claude", ["opus"]), harness("kiro", [])] });
  const after = listedHarnessesKey({ harnesses: [harness("claude", ["opus"]), harness("kiro", ["auto", "glm-5"])] });
  expect(after).not.toBe(before);
});

test("the same harnesses listing models in another order keep the key", () => {
  const one = listedHarnessesKey({ harnesses: [harness("kiro", ["auto"]), harness("claude", ["opus"])] });
  const two = listedHarnessesKey({ harnesses: [harness("claude", ["sonnet", "opus"]), harness("kiro", ["glm-5"])] });
  expect(two).toBe(one);
});

test("an entry is keyed by the acpmux harness it runs on", () => {
  expect(listedHarnessesKey({ harnesses: [harness("Kiro CLI", ["auto"], "kiro")] })).toBe("kiro");
});
