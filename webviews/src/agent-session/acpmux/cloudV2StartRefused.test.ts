import { expect, test } from "bun:test";
import { cloudStartOpened } from "./cloudStartOpened";
import { cloudStartBegun, cloudStartWayOn, type CloudStartProgress } from "./cloudStartProgress";
import { cloudV2StartRefused } from "./cloudV2StartRefused";

const SETUP = {
  code: "cloud_setup_required",
  message:
    "Claude is not set up for Cloud: no team model route reaches this machine (team-unreachable) and Claude is not signed in on it. Connect Claude in Settings > Cloud, then start again.",
  details: { family: "claude", reason: "team-unreachable" },
};

/// A v2 start the host answered ok for: the chat is open and the card still shows the machine coming up.
function opened(): CloudStartProgress {
  return cloudStartOpened(cloudStartBegun("k1", "Reply READY", undefined, "claude"), "k1")!;
}

test("a refusal after the start was let in ends the card as Set up Cloud, prompt kept", () => {
  const ended = cloudV2StartRefused(opened(), { threadId: "th_1", stage: "machine", refusal: SETUP })!;
  expect(ended.state).toBe("failed");
  expect(ended.code).toBe("cloud_setup_required");
  // The card's own state for the code (cloudSetup.ts), not a cause read out of the words.
  expect(ended.cloudSetup).toEqual({ family: "claude" });
  expect(ended.task).toBe("Reply READY");
  // No longer a chat waiting for its first page: the chat's first rows do not take the card away.
  expect(ended.opened).toBeUndefined();
});

test("a plan limit reached while the machine was placed draws its own state too", () => {
  const ended = cloudV2StartRefused(opened(), {
    refusal: { code: "cloud_size_locked", message: "too big", details: { needed: "xl", allowed: "lg" } },
  })!;
  expect(ended).toMatchObject({ state: "failed", code: "cloud_size_locked", retryable: true });
});

test("nothing changes without a refusal, without a card, or for a card that already ended", () => {
  const start = opened();
  expect(cloudV2StartRefused(start, { threadId: "th_1", stage: "machine" })).toBe(start);
  expect(cloudV2StartRefused(undefined, { refusal: SETUP })).toBeUndefined();
  const ended = cloudV2StartRefused(start, { refusal: SETUP })!;
  expect(cloudV2StartRefused(ended, { refusal: { code: "cloud_plan_required" } })).toBe(ended);
});

test("a model login nobody sent again, as the bridge says it, is Set up Cloud for the agent", () => {
  // cloud-ts/apps/cmux-bridge/src/refusals.ts: `cloud_model_login_needed` reaches the page as the card's own code.
  const ended = cloudV2StartRefused(opened(), {
    threadId: "th_1",
    refusal: {
      code: "cloud_setup_required",
      message: "Claude's login for Cloud is missing.",
      details: { family: "claude", reason: "missing" },
    },
  })!;
  expect(ended).toMatchObject({ state: "failed", code: "cloud_setup_required", cloudSetup: { family: "claude" } });
});

test("a start that could not finish is a plain failure with Retry, in Cloud's words", () => {
  const words = "Cloud could not start this chat: the machine stopped answering.";
  const ended = cloudV2StartRefused(opened(), {
    threadId: "th_1",
    stage: "harness",
    refusal: { code: "cloud_start_failed", message: words, details: { retryable: true } },
  })!;
  expect(ended).toMatchObject({ state: "failed", code: "cloud_start_failed", message: words });
  expect(ended.cloudSetup).toBeUndefined();
  expect(cloudStartWayOn(ended)).toEqual(["retry", "run-here"]);
});
