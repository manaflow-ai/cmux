import { expect, test } from "bun:test";
import {
  CLOUD_V2_PICKER_FRESH_MS,
  CLOUD_V2_PICKER_RETRY_MS,
  cloudV2GitHubCall,
  cloudV2GitHubStatus,
  cloudV2PickerOf,
  type CloudV2Picker,
} from "./cloudV2GitHub";
import { createGitHubPicker, githubStatusFromReply, type GitHubPickerState } from "./githubRepos";
import { translate } from "./i18n";
import { githubRowStatus } from "./sourcePickerModel";

const repo = (full_name: string, isPrivate = false) => ({ full_name, private: isPrivate, default_branch: "main" });
const answer = (picker: Partial<CloudV2Picker>) => ({
  _meta: {
    "cmux.cloud": {
      githubPicker: { accounts: [], carried: true, repos: [], truncated: false, query: null, ...picker },
    },
  },
});
const me = { host: "github.com", user: "octocat", active: true };

/// The picker's host with a bridge that answers each ask from `answers` (a function of the asked value).
function rig(answers: (value: string) => unknown, on = true) {
  const asks: string[] = [];
  const hosted: string[] = [];
  let clock = 1_000_000;
  const call = cloudV2GitHubCall(
    {
      on: () => on,
      ask: async (value) => {
        asks.push(value);
        const reply = answers(value);
        if (reply instanceof Error) throw reply;
        return reply;
      },
    },
    async (method) => {
      hosted.push(method);
      return method === "github.status"
        ? { state: "not_connected", repos_scope: null }
        : { repos: [], truncated: false };
    },
    () => clock,
  );
  return { call, asks, hosted, tick: (ms: number) => void (clock += ms) };
}

test("off: every call is the app's own, and the bridge is never asked", async () => {
  const r = rig(() => answer({ accounts: [me] }), false);
  expect(await r.call("github.status", {})).toEqual({ state: "not_connected", repos_scope: null });
  await r.call("github.repos.list", { query: null });
  await r.call("github.connect", {});
  expect(r.asks).toEqual([]);
  expect(r.hosted).toEqual(["github.status", "github.repos.list", "github.connect"]);
});

test("this Mac's gh login is the connection: ready with the account's name, and one ask serves status and list", async () => {
  const r = rig(() => answer({ accounts: [me], repos: [repo("octocat/a", true), repo("octocat/b")], truncated: true }));
  const status = await r.call("github.status", {});
  expect(status).toEqual({ state: "ready", repos_scope: "all", own_login: true, account: "octocat" });
  expect(await r.call("github.repos.list", { query: null })).toEqual({
    repos: [repo("octocat/a", true), repo("octocat/b")],
    truncated: true,
  });
  expect(r.asks).toEqual(["picker"]);
  expect(r.hosted).toEqual([]);
  // The menu's row says who, in the picker's own words.
  const state = {
    status: githubStatusFromReply(status),
    repos: [{ fullName: "octocat/a", private: true, defaultBranch: "main" }],
    query: null,
    truncated: false,
    loading: false,
    waiting: false,
  };
  expect(githubStatusFromReply(status)?.ownLogin).toBe(true);
  expect(githubRowStatus(state as GitHubPickerState, translate)).toBe(
    `${translate("composer.envConnected")} · octocat`,
  );
  // Past its freshness the next open asks again.
  r.tick(CLOUD_V2_PICKER_FRESH_MS + 1);
  await r.call("github.status", {});
  expect(r.asks).toEqual(["picker", "picker"]);
});

test("a search is the bridge's, by its words", async () => {
  const r = rig((value) =>
    answer({ accounts: [me], repos: value === "picker" ? [repo("octocat/a")] : [repo("octocat/deep")] }),
  );
  await r.call("github.status", {});
  expect(await r.call("github.repos.list", { query: " deep " })).toEqual({
    repos: [repo("octocat/deep")],
    truncated: false,
  });
  expect(r.asks).toEqual(["picker", "picker:deep"]);
});

test("no gh account, or the login not carried: not connected, saying what to do; Connect says the same", async () => {
  const none = rig(() => answer({}));
  expect(await none.call("github.status", {})).toEqual({
    state: "not_connected",
    repos_scope: null,
    own_login: true,
    message: translate("cloudV2.github.noLogin"),
  });
  await expect(none.call("github.repos.list", { query: null })).rejects.toMatchObject({ code: "github.not_connected" });
  await expect(none.call("github.connect", {})).rejects.toMatchObject({
    code: "github.connect_failed",
    message: translate("cloudV2.github.noLogin"),
  });
  expect(none.hosted).toEqual([]);

  const off = rig(() => answer({ accounts: [me], carried: false }));
  expect(await off.call("github.status", {})).toMatchObject({
    state: "not_connected",
    message: translate("cloudV2.github.notCarried"),
  });
  await expect(off.call("github.connect", {})).rejects.toMatchObject({
    message: translate("cloudV2.github.notCarried"),
  });
});

test("Connect with an account reads again and opens nothing", async () => {
  const r = rig(() => answer({ accounts: [me], repos: [repo("octocat/a")] }));
  await r.call("github.status", {});
  expect(await r.call("github.connect", { add_account: true })).toEqual({ opened: false });
  expect(r.asks).toEqual(["picker", "picker"]);
});

test("a bridge that never answers leaves the app's own picker; one that stops answering keeps what was read", async () => {
  const never = rig(() => new Error("refused"));
  expect(await never.call("github.status", {})).toEqual({ state: "not_connected", repos_scope: null });
  // Not asked again at once: each ask is a session of the bridge.
  await never.call("github.repos.list", { query: null });
  expect(never.asks).toEqual(["picker"]);
  expect(never.hosted).toEqual(["github.status", "github.repos.list"]);
  never.tick(CLOUD_V2_PICKER_RETRY_MS + 1);
  await never.call("github.status", {});
  expect(never.asks).toEqual(["picker", "picker"]);
  // An answer with no picker (an older bridge) is no answer.
  const old = rig(() => ({ configOptions: [] }));
  await old.call("github.status", {});
  expect(old.hosted).toEqual(["github.status"]);

  let down = false;
  const r = rig(() =>
    down ? new Error("gone") : answer({ accounts: [me], repos: [repo("octocat/a"), repo("octocat/web")] }),
  );
  await r.call("github.status", {});
  down = true;
  expect(await r.call("github.repos.list", { query: "web" })).toEqual({
    repos: [repo("octocat/web")],
    truncated: false,
  });
  expect(r.hosted).toEqual([]);
});

test("GitHub's refusal with nothing read is the list's error, a rate limit by its code", async () => {
  const limited = rig(() => answer({ accounts: [me], error: "API rate limit exceeded" }));
  await expect(limited.call("github.repos.list", { query: null })).rejects.toMatchObject({
    code: "github.rate_limited",
  });
  const failed = rig(() => answer({ accounts: [me], error: "gh: could not reach github.com" }));
  await expect(failed.call("github.repos.list", { query: null })).rejects.toMatchObject({ code: "github.unavailable" });
});

test("the answer is read from _meta only, and a malformed one is none", () => {
  expect(cloudV2PickerOf(undefined)).toBeUndefined();
  expect(cloudV2PickerOf({ _meta: { "cmux.cloud": { githubPicker: { accounts: "x" } } } })).toBeUndefined();
  expect(
    cloudV2GitHubStatus({ accounts: [{ ...me, active: false }], carried: true, repos: [], truncated: false }),
  ).toMatchObject({
    state: "ready",
    account: "octocat",
  });
});

test("through the picker's own store: the menu lists the bridge's repositories as connected", async () => {
  const r = rig(() => answer({ accounts: [me], repos: [repo("octocat/a", true)] }));
  const picker = createGitHubPicker(r.call);
  picker.open();
  for (let i = 0; i < 20 && !picker.snapshot().repos; i++) await new Promise((resolve) => setTimeout(resolve, 0));
  const state = picker.snapshot();
  expect(state.status).toMatchObject({ state: "ready", ownLogin: true, account: "octocat" });
  expect(state.repos?.map((entry) => entry.fullName)).toEqual(["octocat/a"]);
  expect(r.asks).toEqual(["picker"]);
});
