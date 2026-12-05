import { expect, test } from "bun:test";
import { cloudStartOpened } from "./cloudStartOpened";
import { cloudStartBegun, cloudStartWayOn, type CloudStartProgress } from "./cloudStartProgress";
import { cloudV2RefusalCarded, cloudV2StartRefused, cloudV2TurnRefusal } from "./cloudV2StartRefused";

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

const LOCKED = {
  code: "cloud_size_locked",
  message: "This plan does not include that machine size.",
  details: { needed: "xl", allowed: "lg" },
};

test("a refusal after the card went draws a card for the chat's first prompt", () => {
  const begun = () => cloudStartBegun("v2", "Reply READY", "/tmp/repo", "claude");
  const ended = cloudV2StartRefused(undefined, { threadId: "th_1", refusal: SETUP }, begun)!;
  expect(ended.state).toBe("failed");
  expect(ended.code).toBe("cloud_setup_required");
  expect(ended.cloudSetup).toEqual({ family: "claude" });
  expect(ended.task).toBe("Reply READY");
  // No first prompt to keep (a later turn): no card.
  expect(cloudV2StartRefused(undefined, { threadId: "th_1", refusal: SETUP })).toBeUndefined();
});

test("a card that already ended is not ended again", () => {
  const ended = cloudV2StartRefused(opened(), { refusal: LOCKED })!;
  expect(cloudV2StartRefused(ended, { refusal: SETUP }, () => opened())).toBe(ended);
});

test("the refused card draws over the v2 chat its start opened, while the bridge says the refusal", () => {
  const ended = cloudV2StartRefused(opened(), { refusal: LOCKED })!;
  const chat = { harness: "cloud-v2", cloudV2: { refusal: LOCKED } };
  expect(cloudV2RefusalCarded(ended, chat)).toBe(true);
  // The chat's next prompt clears the refusal: the chat shows again.
  expect(cloudV2RefusalCarded(ended, { harness: "cloud-v2", cloudV2: { threadId: "th_1" } })).toBe(false);
  // Another chat, a start still out, another refusal: the card is not this chat's.
  expect(cloudV2RefusalCarded(ended, { harness: "claude" })).toBe(false);
  expect(cloudV2RefusalCarded(opened(), chat)).toBe(false);
  expect(cloudV2RefusalCarded(ended, { harness: "cloud-v2", cloudV2: { refusal: SETUP } })).toBe(false);
});

test("a later turn's refusal is a line above the composer, never a card", () => {
  const chat = { harness: "cloud-v2", cloudV2: { threadId: "th_1", refusal: SETUP } };
  expect(cloudV2TurnRefusal("s1", chat, 1, false)).toBeUndefined();
  expect(cloudV2TurnRefusal("s1", chat, 3, true)).toBeUndefined();
  expect(cloudV2TurnRefusal("s1", chat, 3, false)).toEqual({
    key: "s1:3:cloud_setup_required",
    message: SETUP.message,
    setUp: true,
  });
  const limit = {
    harness: "cloud-v2",
    cloudV2: { refusal: { code: "cloud_hours_exhausted", message: "No hours left." } },
  };
  expect(cloudV2TurnRefusal("s1", limit, 2, false)?.setUp).toBe(false);
  expect(cloudV2TurnRefusal("s1", { harness: "claude" }, 2, false)).toBeUndefined();
});
