import { describe, expect, test } from "bun:test";
import {
  CLOUD_GITHUB_HINT_ID,
  cloudGitHubHintRecord,
  isGitHubAlreadySetUp,
  openCloudGitHubSettings,
  shouldShowCloudGitHubHint,
} from "./cloudGitHubHintModel";
import type { GitHubStatus } from "./githubRepos";

const notConnectedUnset: GitHubStatus = {
  state: "not_connected",
  reposScope: null,
  githubAuthMode: "unset",
  useMyGitHubLogin: false,
};

describe("cloudGitHubHintRecord", () => {
  test("returns open when cloud-github-hint is absent, done when recorded or unsupported", () => {
    expect(cloudGitHubHintRecord(undefined)).toBe("done");
    expect(cloudGitHubHintRecord({})).toBe("open");
    expect(cloudGitHubHintRecord({ "cloud-chat": "used" })).toBe("open");
    expect(cloudGitHubHintRecord({ [CLOUD_GITHUB_HINT_ID]: "closed" })).toBe("done");
    expect(cloudGitHubHintRecord({ [CLOUD_GITHUB_HINT_ID]: "used" })).toBe("done");
  });
});

describe("isGitHubAlreadySetUp", () => {
  test("detects connected App, opted-in local login, and explicit auth modes", () => {
    expect(isGitHubAlreadySetUp(undefined)).toBe(false);
    expect(isGitHubAlreadySetUp(notConnectedUnset)).toBe(false);
    expect(isGitHubAlreadySetUp({ state: "not_connected", reposScope: null })).toBe(false);
    expect(isGitHubAlreadySetUp({ state: "ready", reposScope: "selected" })).toBe(true);
    expect(isGitHubAlreadySetUp({ state: "ready", reposScope: "all", ownLogin: true })).toBe(true);
    expect(isGitHubAlreadySetUp({ ...notConnectedUnset, useMyGitHubLogin: true })).toBe(true);
    expect(isGitHubAlreadySetUp({ ...notConnectedUnset, githubAuthMode: "app" })).toBe(true);
    expect(isGitHubAlreadySetUp({ ...notConnectedUnset, githubAuthMode: "local" })).toBe(true);
    expect(isGitHubAlreadySetUp({ ...notConnectedUnset, githubAuthMode: "none" })).toBe(true);
  });
});

describe("shouldShowCloudGitHubHint", () => {
  test("shows only when not seen, key page, Cloud selected, and GitHub not set up", () => {
    expect(
      shouldShowCloudGitHubHint({
        record: "open",
        pageKey: true,
        cloudSelected: true,
        githubStatus: notConnectedUnset,
      }),
    ).toBe(true);

    expect(
      shouldShowCloudGitHubHint({
        record: "open",
        pageKey: true,
        cloudSelected: true,
        githubStatus: { state: "not_connected", reposScope: null },
      }),
    ).toBe(true);
  });

  test("suppressed when already recorded, background/spare tab, not Cloud, or GitHub set up / unavailable", () => {
    expect(
      shouldShowCloudGitHubHint({
        record: "done",
        pageKey: true,
        cloudSelected: true,
        githubStatus: notConnectedUnset,
      }),
    ).toBe(false);

    expect(
      shouldShowCloudGitHubHint({
        record: "open",
        pageKey: false,
        cloudSelected: true,
        githubStatus: notConnectedUnset,
      }),
    ).toBe(false);

    expect(
      shouldShowCloudGitHubHint({
        record: "open",
        pageKey: true,
        cloudSelected: false,
        githubStatus: notConnectedUnset,
      }),
    ).toBe(false);

    expect(
      shouldShowCloudGitHubHint({
        record: "open",
        pageKey: true,
        cloudSelected: true,
        githubStatus: { state: "ready", reposScope: "selected" },
      }),
    ).toBe(false);

    expect(
      shouldShowCloudGitHubHint({
        record: "open",
        pageKey: true,
        cloudSelected: true,
        githubStatus: { ...notConnectedUnset, useMyGitHubLogin: true },
      }),
    ).toBe(false);

    expect(
      shouldShowCloudGitHubHint({
        record: "open",
        pageKey: true,
        cloudSelected: true,
        githubStatus: { state: "unavailable", reposScope: null, reason: "signed_out" },
      }),
    ).toBe(false);
  });
});

describe("openCloudGitHubSettings", () => {
  test("calls action.run openSettings cloud and falls back to cmux://settings/cloud", async () => {
    const calls: Array<{ method: string; params: Record<string, unknown> }> = [];
    const links: string[] = [];
    await openCloudGitHubSettings(
      async (method, params) => {
        calls.push({ method, params });
        return { ok: true };
      },
      (href) => links.push(href),
    );
    expect(calls).toEqual([{ method: "action.run", params: { id: "openSettings", section: "cloud" } }]);
    expect(links).toEqual([]);

    await openCloudGitHubSettings(
      async () => {
        throw new Error("no native host");
      },
      (href) => links.push(href),
    );
    expect(links).toEqual(["cmux://settings/cloud"]);
  });
});
