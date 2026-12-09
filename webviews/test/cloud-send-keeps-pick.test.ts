// A Cloud start carries the model and reasoning level its picker shows. Cloud owns that pick;
// This Mac's current agent must not leak into the start when the two sides differ.
import { afterEach, expect, test } from "bun:test";

import {
  cloudPickShown,
  cloudStartPick,
  forgetCloudAgentPicksForTests,
  holdCloudAgentPick,
  publishCloudAgentShown,
} from "../src/agent-session/acpmux/cloudAgentPick";
import { cloudSendAgent } from "../src/agent-session/acpmux/cloudModePick";
import { cloudPickExtras } from "../src/agent-session/acpmux/cloudRun";

afterEach(() => forgetCloudAgentPicksForTests());

function cloudSend(local: { harness: string; model?: string; effort?: string; family: string }) {
  const pick = cloudStartPick(local);
  return {
    ...cloudSendAgent(pick.harness, pick.harness, pick.model, true),
    ...cloudPickExtras(local, pick),
  };
}

test("a Cloud send carries the model and reasoning level the Cloud picker shows", () => {
  const local = {
    harness: "claude",
    family: "claude",
    model: "claude-opus-5-5",
    effort: "low",
  };
  holdCloudAgentPick({ harness: "codex", model: "gpt-6.1-sol", effort: "high" });

  const shown = cloudPickShown(local);
  publishCloudAgentShown(shown);

  expect(shown).toEqual({ harness: "codex", model: "gpt-6.1-sol", effort: "high" });
  expect(cloudSend(local)).toEqual({
    harness: "codex",
    model: "gpt-6.1-sol",
    effort: "high",
    cloudOnly: true,
  });
});
