import { beforeEach, expect, mock, test } from "bun:test";

let answer: () => Promise<boolean> = async () => false;
const realPro = await import("../services/billing/pro");
mock.module("../services/billing/pro", () => ({ ...realPro, hasActiveTeamSubscriptionForTeam: () => answer() }));
const { personalCloudHasPlan } = await import("../services/billing/personalCloudPlan");

beforeEach(() => { answer = async () => false; });

test("a personal Cloud account has a plan only while a subscription runs", async () => {
  expect(await personalCloudHasPlan("team-cloud")).toBe(false);
  answer = async () => true;
  expect(await personalCloudHasPlan("team-cloud")).toBe(true);
});

test("an answer that failed or never came reads as a plan, so none disappears", async () => {
  answer = async () => { throw new Error("database is gone"); };
  expect(await personalCloudHasPlan("team-cloud")).toBe(true);
  answer = () => new Promise(() => undefined);
  expect(await personalCloudHasPlan("team-cloud")).toBe(true);
});
