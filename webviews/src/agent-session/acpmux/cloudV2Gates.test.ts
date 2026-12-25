// l10n-allow-file: test fixture prompts and host words, not shipped UI.
import { expect, test } from "bun:test";
import type { CloudStart } from "./cloudRun";
import { cloudPlansNamed, cloudSizeLocked } from "./cloudPlans";
import { cloudStartSaid } from "./cloudRun";
import { cloudStartBegun, cloudStartEnded, cloudStartWayOn } from "./cloudStartProgress";
import {
  CLOUD_V2_HARNESS,
  cloudV2Admission,
  cloudV2Meta,
  cloudV2RefusalAnswer,
  cloudV2Start,
  type CloudV2Port,
  type CloudV2Refusal,
} from "./cloudV2";

// Cloud v2's account gates draw the cards the current Cloud draws: the bridge says a refusal on the chat
// (`_meta["cmux.cloud"].refusal`, the control plane's code and details), the start answers with it, and the card's
// own reducer reads it as it reads `cloud.startChat`'s.

const meta = (cloud: Record<string, unknown>) => cloudV2Meta({ "cmux.cloud": { backend: "v2", ...cloud } });

function start(refusal: CloudV2Refusal | undefined, over: Partial<CloudV2Port> = {}) {
  const asked: string[] = [];
  const port: CloudV2Port = {
    on: () => true,
    family: () => undefined,
    open: async () => ({ sessionId: "cv2_1" }),
    admitted: async (sessionId) => {
      asked.push(sessionId);
      return refusal;
    },
    ...over,
  };
  const run = cloudV2Start(port);
  return { run, asked };
}

test("the bridge's word on a chat is read: a refusal with its code and details, or let in", () => {
  expect(
    meta({ refusal: { code: "cloud_plan_required", message: "no plan", details: { plans: ["next_plus"] } } }),
  ).toEqual({
    refusal: { code: "cloud_plan_required", message: "no plan", details: { plans: ["next_plus"] } },
  });
  // Nothing malformed is a refusal.
  expect(meta({ refusal: null })).toEqual({});
  expect(meta({ refusal: { message: "no code" } })).toEqual({});
  expect(meta({ refusal: { code: "x", details: ["not", "an", "object"] } })).toEqual({ refusal: { code: "x" } });
  expect(meta({ admitted: true })).toEqual({ admitted: true });
  expect(meta({ admitted: "yes" })).toEqual({});

  expect(cloudV2Admission(undefined)).toBeUndefined();
  expect(cloudV2Admission(meta({}))).toBeUndefined();
  expect(cloudV2Admission(meta({ admitted: true }))).toBe(true);
  // An older bridge says nothing of the gates: a thread or a start stage is as good.
  expect(cloudV2Admission(meta({ threadId: "th_1" }))).toBe(true);
  expect(cloudV2Admission(meta({ stage: "folder" }))).toBe(true);
  expect(cloudV2Admission(meta({ refusal: { code: "not_signed_in" } }))).toEqual({ code: "not_signed_in" });
});

test("a start Cloud lets in answers ok, once the opened chat's gates are asked", async () => {
  const let_in = start(undefined);
  expect(await let_in.run({ task: "fix it", home: true })).toEqual({ ok: true });
  expect(let_in.asked).toEqual(["cv2_1"]);
  // A port that cannot ask, or whose ask fails, changes nothing: the chat says what happened, as before.
  const none = start(undefined, { admitted: undefined });
  expect(await none.run({ task: "fix it", home: true })).toEqual({ ok: true });
  const broken = start(undefined, {
    admitted: async () => {
      throw new Error("gone");
    },
  });
  expect(await broken.run({ task: "fix it", home: true })).toEqual({ ok: true });
});

test("signed out: the start answers not_signed_in and the card offers Sign in, the prompt kept", async () => {
  const refused = start({ code: "not_signed_in", message: "Sign in to cmux to use Cloud v2" });
  const answer = (await refused.run({ task: "fix it", home: true }))!;
  expect(answer).toEqual({ ok: false, code: "not_signed_in", message: "Sign in to cmux to use Cloud v2" });
  const card = cloudStartEnded(cloudStartBegun("k", "fix it", undefined), "k", answer)!;
  // CloudStartView draws Sign in for this code; the card has no other way on of its own.
  expect(card).toMatchObject({ state: "failed", code: "not_signed_in", task: "fix it" });
  expect(cloudStartWayOn(card)).toEqual([]);
});

test("no plan: the pricing card, with the plans Cloud named, and nothing more said", async () => {
  const refused = start({
    code: "cloud_plan_required",
    message: "This account has no plan with Cloud machines.",
    details: { team: "team_1", plans: ["next_plus", "next_pro", "next_max"], upgrade_plan: "next_plus" },
  });
  const answer = (await refused.run({ task: "fix it", home: true }))!;
  expect(answer.ok).toBe(false);
  if (answer.ok) return;
  expect(answer.code).toBe("cloud_plan_required");
  expect(cloudPlansNamed(answer.details)).toEqual(["next_plus", "next_pro", "next_max"]);
  // The card states it: the page adds no "could not run" notice over it.
  expect(cloudStartSaid(answer)).toBe(true);
  const card = cloudStartEnded(cloudStartBegun("k", "fix it", undefined), "k", answer)!;
  expect(card).toMatchObject({
    state: "failed",
    code: "cloud_plan_required",
    plans: ["next_plus", "next_pro", "next_max"],
  });
  // The person's own account, not a shared team: no "this team has no plan" line.
  expect(card.planTeam).toBeUndefined();
  expect(cloudStartWayOn(card)).toEqual([]);
});

test("a team's plan does not cover a Cloud chat: the card says whose plan it needs, and a later failure drops that", async () => {
  const refused = start({
    code: "cloud_plan_required",
    message: "Cloud chats run on your own plan, and a team's plan does not cover them.",
    details: { upgrade_plan: null, own_plan: true },
  });
  const answer = (await refused.run({ task: "fix it", home: true }))!;
  const card = cloudStartEnded(cloudStartBegun("k", "fix it", undefined), "k", answer)!;
  expect(card).toMatchObject({ state: "failed", code: "cloud_plan_required", ownPlan: true });
  expect(card.planTeam).toBeUndefined();
  // Only the refusal that says so: another code, or the word on no plan at all, is not about the own plan.
  const failed = cloudStartEnded(card, "k", { ok: false, code: "cloud_start_failed", message: "gone" })!;
  expect(failed.ownPlan).toBeUndefined();
  const plain = { ok: false as const, code: "cloud_plan_required", message: "no plan", details: { own_plan: "yes" } };
  expect(cloudStartEnded(cloudStartBegun("k", "fix it", undefined), "k", plain)!.ownPlan).toBeUndefined();
});

test("a size the plan lacks: the card names the size and the plan with it, and Retry stays", async () => {
  const refused = start({
    code: "cloud_size_locked",
    message: "This plan does not include a 16 vCPU machine.",
    details: { needed: "xl", allowed: "md", upgrade_plan: "next_pro", plan: "next_plus" },
  });
  const answer = (await refused.run({ task: "fix it", home: true, size: "xl" } as CloudStart))!;
  expect(answer.ok).toBe(false);
  if (answer.ok) return;
  expect(cloudSizeLocked(answer.details)).toEqual({
    needed: "xl",
    allowed: "md",
    upgradePlan: "next_pro",
    picked: true,
  });
  const card = cloudStartEnded(cloudStartBegun("k", "fix it", undefined), "k", answer)!;
  expect(card).toMatchObject({
    state: "failed",
    code: "cloud_size_locked",
    retryable: true,
    sizeLocked: { needed: "xl", allowed: "md", upgradePlan: "next_pro" },
    // The person picked the size and has no folder: nothing here is "this folder".
    message: "Your plan does not include machines with 16 vCPU and 32 GB memory.",
  });
});

test("a limit of the plan is retryable at the bridge, and the start card says it as a limit card", async () => {
  const words = "This plan runs 1 Cloud machine at once and 1 is running. Pause or delete one first.";
  const refused = start({ code: "cloud_machine_limit", message: words, details: { active: 1, max_active: 1 } });
  const answer = (await refused.run({ task: "fix it", home: true }))!;
  expect(answer).toEqual({
    ok: false,
    code: "cloud_machine_limit",
    message: words,
    details: { active: 1, max_active: 1 },
    retryable: true,
  });
  const card = cloudStartEnded(cloudStartBegun("k", "fix it", undefined), "k", answer)!;
  // The card says the limit in its own words, in the person's language (cloudLimitWords, #75292), and the limit
  // card draws the ways past it (CloudLimitActions), not the generic Retry.
  expect(card).toMatchObject({
    state: "failed",
    code: "cloud_machine_limit",
    message: "All of your plan's Cloud machines are running. Pause one, or upgrade for more.",
    limit: { kind: "machines", unit: "machines" },
  });
  expect(card.retryable).toBeUndefined();
  // Hours used up are not lifted by a retry: they are a limit too (#75292), so the limit card draws the ways past
  // them (CloudLimitActions) and the generic ways are not drawn.
  const hours = cloudV2RefusalAnswer({
    code: "cloud_hours_exhausted",
    message: "This plan's 40 machine hours for this month are used.",
  });
  expect(hours).toEqual({
    ok: false,
    code: "cloud_hours_exhausted",
    message: "This plan's 40 machine hours for this month are used.",
  });
  const spent = cloudStartEnded(cloudStartBegun("k", "fix it", undefined), "k", hours)!;
  expect(spent).toMatchObject({ state: "failed", limit: { kind: "machine_minutes", unit: "minutes" } });
  expect(cloudStartWayOn(spent)).toEqual([]);
});

test("a build with no bridge: the gates are never asked, and the start fails", async () => {
  const off = start({ code: "cloud_plan_required" }, { on: () => false });
  expect(await off.run({ task: "fix it", home: true })).toEqual({ ok: false, code: "cloud_start_failed" });
  expect(off.asked).toEqual([]);
  expect(CLOUD_V2_HARNESS).toBe("cloud-v2");
});

test("a machine list the bridge answered never hides a signed-out app, and a list it could not read never signs out a signed-in one", async () => {
  const { cloudV2ListSignedIn } = await import("./cloudV2");
  expect(cloudV2ListSignedIn({ signedIn: true })).toBe(true);
  // An older app's reply names no state: the bridge answered, so the list shows.
  expect(cloudV2ListSignedIn({})).toBe(true);
  expect(cloudV2ListSignedIn(undefined)).toBe(true);
  // The app says signed out: signed out, whatever the bridge listed.
  expect(cloudV2ListSignedIn({ signedIn: false })).toBe(false);
  // The bridge's list failed (its empty list says why): the app's signed in stands (cmux#75337).
  expect(cloudV2ListSignedIn({ signedIn: true }, "unauthorized")).toBe(true);
  expect(cloudV2ListSignedIn({ signedIn: false }, "unauthorized")).toBe(false);
  // An older app names no state: a list the bridge could not read does not say signed in.
  expect(cloudV2ListSignedIn({}, "unauthorized")).toBeUndefined();
  expect(cloudV2ListSignedIn(undefined, "unauthorized")).toBeUndefined();
});
