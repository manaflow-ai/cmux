// One rule for which agents a Cloud start runs (targetAvailability.ts): the composer's chip, its picker and
// the Cloud send read it, and Settings' Local | Cloud table can too.
import { expect, test } from "bun:test";
import type { CloudServed } from "./cloudServed";
import { cloudAgentFor, cloudLaunchAgent, cloudUnavailable } from "./targetAvailability";

const SERVED: CloudServed = { runnableFamilies: ["claude", "codex"], families: { claude: true, codex: false } };

test("this Mac's launch profiles run their base agent on Cloud, served or not", () => {
  for (const [id, base] of [
    ["claude-sr2", "claude"],
    ["claude-sr", "claude"],
    ["codex-acp", "codex"],
  ] as const) {
    expect(cloudLaunchAgent(id)).toBe(base);
    for (const served of [SERVED, undefined]) {
      expect(cloudUnavailable(id, served)).toBe("localProfile");
      expect(cloudAgentFor(id, served)).toBe(base);
    }
  }
});

test("the machine's own agents run on Cloud; one whose connection is not set up is still Cloud's (Set up Cloud runs it)", () => {
  for (const id of ["claude", "codex", "opencode", "pi"]) {
    expect(cloudUnavailable(id, undefined)).toBeUndefined();
    expect(cloudUnavailable(id, SERVED)).toBeUndefined();
    expect(cloudAgentFor(id, SERVED)).toBe(id);
  }
});

test("an agent Cloud does not run falls back to the machine's default agent", () => {
  expect(cloudUnavailable("gemini", SERVED)).toBe("notServed");
  expect(cloudUnavailable("gemini", undefined)).toBe("notOnMachine");
  expect(cloudUnavailable("unii", SERVED)).toBe("notServed");
  expect(cloudUnavailable("amp", undefined)).toBe("notOnMachine");
  for (const id of ["gemini", "unii", "amp", "github-copilot"]) expect(cloudAgentFor(id, SERVED)).toBe("claude");
});

test("a harness the host names for Cloud runs as named, whatever its id", () => {
  const served = { ...SERVED, servedHarnesses: ["gemini", "claude-endpoint"] };
  expect(cloudUnavailable("gemini", served)).toBeUndefined();
  expect(cloudAgentFor("claude-endpoint", served)).toBe("claude-endpoint");
  expect(cloudAgentFor("claude-sr2", served)).toBe("claude");
});
