import { expect, test } from "bun:test";
import { cloudStartOpened } from "./cloudStartOpened";
import { startupChecklist } from "./cloudStartViewModel";
import { cloudStartBegun, cloudStartEnded, cloudStartWayOn, type CloudStartProgress } from "./cloudStartProgress";
import {
  cloudV2LocalHarness,
  cloudV2RefusalCarded,
  cloudV2RefusedCard,
  cloudV2RefusedConnected,
  cloudV2RefusedKey,
  cloudV2SetupAwaited,
  cloudV2SetupConnected,
  cloudV2SignInLost,
  cloudV2StartRefused,
  cloudV2TurnRefusal,
} from "./cloudV2StartRefused";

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
  // A size the person picked: the card speaks of the plan, never of a folder (this chat may have none).
  expect(ended?.message).toBe("Your plan does not include machines with 16 vCPU and 32 GB memory.");
  expect(ended?.sizeLocked?.picked).toBe(true);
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

test("a card made after the start's own went is known by its key, once it ended", () => {
  const begun = cloudStartBegun(cloudV2RefusedKey("s1"), "Reply READY", undefined);
  expect(cloudV2RefusedCard(begun)).toBe(false);
  const ended = cloudV2StartRefused(undefined, { refusal: SETUP }, () => begun);
  expect(cloudV2RefusedCard(ended)).toBe(true);
  // A start refused at the gates holds its send: its own card, with the start's key.
  expect(cloudV2RefusedCard(cloudV2StartRefused(opened(), { refusal: SETUP }))).toBe(false);
});

test("Run on This Mac for a refused v2 chat names the agent's harness here, never the bridge", () => {
  const catalog = [
    { id: "cloud-v2", family: "claude" },
    { id: "claude-sr", family: "claude" },
    { id: "claude", family: "claude" },
    { id: "codex", family: "codex" },
  ];
  expect(cloudV2LocalHarness({ harness: "cloud-v2", family: "claude" }, catalog)).toBe("claude");
  expect(cloudV2LocalHarness({ harness: "cloud-v2", family: "codex" }, catalog)).toBe("codex");
  expect(cloudV2LocalHarness({ harness: "cloud-v2", family: "claude" }, catalog.slice(0, 2))).toBe("claude-sr");
  expect(cloudV2LocalHarness({ harness: "claude", family: "claude" }, catalog)).toBeUndefined();
  expect(cloudV2LocalHarness({ harness: "cloud-v2", family: "pi" }, catalog)).toBeUndefined();
});

test("once a model is connected the late card is a plain Retry, and still draws over the refused chat", () => {
  const begun = cloudStartBegun(cloudV2RefusedKey("s1"), "Reply READY", "/work/x");
  const refused = cloudV2StartRefused(undefined, { refusal: SETUP }, () => begun)!;
  const connected = cloudV2RefusedConnected(refused)!;
  expect(connected).toMatchObject({ state: "failed", code: "cloud_start_failed", task: "Reply READY" });
  expect(connected.cloudSetup).toBeUndefined();
  // v15: the card read "The Cloud machine didn't start. Try again." although nothing had failed.
  expect(connected.message).toBe("Claude is connected. Retry to start this chat in Cloud.");
  expect(cloudStartWayOn(connected)).toEqual(["retry", "run-here"]);
  // The bridge still says the first refusal on the chat: the card stays in place of its words.
  const summary = { harness: "cloud-v2", cloudV2: { refusal: SETUP } };
  expect(cloudV2RefusalCarded(connected, summary)).toBe(true);
  expect(cloudV2RefusalCarded(connected, { harness: "cloud-v2", cloudV2: {} })).toBe(false);
  // A card of a start refused at the gates is left alone.
  const gates = cloudV2StartRefused(opened(), { refusal: SETUP });
  expect(cloudV2RefusedConnected(gates)).toBe(gates);
});

test("a Set up Cloud card over a v2 chat becomes Retry once its model is connected elsewhere", () => {
  const begun = cloudStartBegun("start-1", "say hi", "/tmp/proj");
  const card = cloudStartEnded(begun, "start-1", {
    ok: false,
    code: "cloud_setup_required",
    details: { family: "claude" },
  });
  expect(cloudV2SetupAwaited(card, { harness: "cloud-v2" })).toBe("claude");
  expect(cloudV2SetupAwaited(card, { harness: "claude" })).toBeUndefined();
  const retry = cloudV2SetupConnected(card, "chat-1");
  expect(retry?.key).toBe(cloudV2RefusedKey("chat-1"));
  expect(retry?.task).toBe("say hi");
  expect(retry?.code).toBe("cloud_start_failed");
  expect(cloudStartWayOn(retry!)).toEqual(["retry", "run-here"]);
  expect(retry?.cloudSetup).toBeUndefined();
  expect(cloudV2SetupAwaited(retry, { harness: "cloud-v2" })).toBeUndefined();
  expect(cloudV2RefusedCard(retry)).toBe(true);
});

const AGENT_HOME =
  "/Users/me/Library/Application Support/cmux-next/builds/com.cmuxterm.app/agent-home/e35300bc-a2e3-4397-a455-12187c5af8b9";

test("a late card never names cmux's own folder of the chat as its folder", () => {
  const card = cloudV2StartRefused(undefined, { refusal: SETUP }, () =>
    cloudStartBegun(cloudV2RefusedKey("chat-1"), "say hi", AGENT_HOME),
  )!;
  expect(card.folder).toBeUndefined();
  expect(card.cwd).toBeUndefined();
  // No folder and no repository: nothing to clone.
  expect(startupChecklist(card).find((step) => step.id === "clone")?.status).toBe("skipped");
});

test("a repository that did not clone is the step that failed, and the folder the card names", () => {
  const card = cloudV2StartRefused(
    undefined,
    {
      refusal: {
        code: "cloud_start_failed",
        message: "acme/site: repository not found",
        details: { retryable: true, reason: "repo_clone_failed", repo: "acme/site" },
      },
    },
    () => cloudStartBegun(cloudV2RefusedKey("chat-1"), "fix it", AGENT_HOME),
  )!;
  expect(card.folder).toBe("site");
  expect(card.repository).toBe("acme/site");
  const steps = startupChecklist(card);
  expect(steps.find((step) => step.id === "machine")?.status).not.toBe("error");
  expect(steps.find((step) => step.id === "clone")?.status).toBe("error");
});

test("a later turn refused by a plan limit carries the limit, so the line offers the ways past it", () => {
  const chat = {
    harness: "cloud-v2",
    cloudV2: {
      refusal: {
        code: "cloud_inference_limit",
        message: "This month's included model usage is used.",
        details: {
          limit: {
            kind: "inference_zdr",
            scope: "person",
            plan: "next_plus",
            unit: "usd",
            used: 8,
            limit: 8,
            switch_to: "retained",
            retained_multiplier: 5,
            credits: { kind: "inference", balance: 0, can_buy: true },
          },
        },
      },
    },
  };
  const said = cloudV2TurnRefusal("s1", chat as never, 3, false);
  expect(said?.limit).toMatchObject({
    kind: "inference_zdr",
    upgradeTo: "next_pro",
    switchTo: "retained",
    retainedMultiplier: 5,
  });
  expect(said?.limit?.credits?.canBuy).toBe(true);
});

const LOST = {
  code: "cloud_setup_required",
  message: "Cloud lost your Claude sign-in while this was running, so the work stopped. Your message is still here.",
  details: { family: "claude", reason: "missing", held: true },
};

test("a sign-in this computer has none of either is Set up Cloud, not Continue again", () => {
  const none = { ...LOST, message: "no login", details: { family: "claude", reason: "missing" } };
  const chat = { harness: "cloud-v2", cloudV2: { refusal: none } };
  expect(cloudV2SignInLost(none)).toBeUndefined();
  expect(cloudV2TurnRefusal("s1", chat, 2, false)).toEqual({
    key: "s1:2:cloud_setup_required",
    message: "no login",
    setUp: true,
  });
  expect(cloudV2StartRefused(opened(), { refusal: none })?.cloudSetup).toEqual({ family: "claude" });
});

test("a sign-in lost under a turn is a line with Continue, from the first prompt on, and no card", () => {
  const chat = { harness: "cloud-v2", cloudV2: { refusal: LOST } };
  expect(cloudV2TurnRefusal("s1", chat, 1, false)).toEqual({
    key: "s1:1:cloud_setup_required",
    message: LOST.message,
    setUp: false,
    lost: { login: "claude", said: false },
  });
  expect(cloudV2TurnRefusal("s1", chat, 1, true)).toBeUndefined();
  // The start's card makes room for the chat; none is made for its first prompt.
  expect(cloudV2StartRefused(opened(), { refusal: LOST })).toBeUndefined();
  expect(
    cloudV2StartRefused(undefined, { refusal: LOST }, () => cloudStartBegun("k1", "x", undefined)),
  ).toBeUndefined();
});

test("the line for a lost sign-in does not repeat what the chat's text ends with, and names a key as a key", () => {
  const chat = { harness: "cloud-v2", cloudV2: { refusal: LOST } };
  const said = (text: string) =>
    cloudV2TurnRefusal("s1", chat, 1, false, [{ text: "Fix it" }, { text }, { kind: "summary" }])?.lost?.said;
  expect(said(`Running the tests.${LOST.message}`)).toBe(true);
  expect(said("Running the tests.")).toBe(false);
  const key = { ...LOST, details: { family: "codex", reason: "missing", held: true } };
  expect(cloudV2SignInLost(key)).toBe("codex");
  expect(cloudV2SignInLost(SETUP)).toBeUndefined();
});
