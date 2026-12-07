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
import { githubRowStatus, githubSource } from "./sourcePickerModel";

const repo = (full_name: string, isPrivate = false) => ({ full_name, private: isPrivate, default_branch: "main" });
const answer = (picker: Partial<CloudV2Picker>) => ({
  _meta: {
    "cmux.cloud": {
      githubPicker: { accounts: [], carried: true, repos: [], truncated: false, query: null, ...picker },
    },
  },
});
const me = { host: "github.com", user: "octocat", active: true };

/// The picker's host with a bridge that tells a chat in no folder `tells()` (each `_meta` in turn; an Error: the
/// chat never starts) and answers each ask from `asks` (refused when there is none: no press to spend).
function rig(tells: () => unknown[] | Error, on = true, answers?: (value: string) => unknown) {
  const asks: string[] = [];
  const hosted: string[] = [];
  let reads = 0;
  let clock = 1_000_000;
  const call = cloudV2GitHubCall(
    {
      on: () => on,
      told: async (heard) => {
        reads += 1;
        const said = tells();
        if (said instanceof Error) throw said;
        for (const one of said) if (heard((one as { _meta?: unknown })._meta)) return;
      },
      ask: async (value) => {
        asks.push(value);
        if (!answers) throw new Error("permission.person_required");
        return answers(value);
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
  return { call, asks, hosted, reads: () => reads, tick: (ms: number) => void (clock += ms) };
}

test("off: every call is the app's own, and the bridge is never asked", async () => {
  const r = rig(() => [answer({ accounts: [me] })], false);
  expect(await r.call("github.status", {})).toEqual({ state: "not_connected", repos_scope: null });
  await r.call("github.repos.list", { query: null });
  await r.call("github.connect", {});
  expect([r.reads(), r.asks]).toEqual([0, []]);
  expect(r.hosted).toEqual(["github.status", "github.repos.list", "github.connect"]);
});

test("this Mac's gh login is the connection: ready with the account's name, one read serves status and list, no press spent", async () => {
  const r = rig(() => [
    answer({ accounts: [me], repos: [repo("octocat/a", true), repo("octocat/b")], truncated: true }),
  ]);
  const status = await r.call("github.status", {});
  expect(status).toEqual({ state: "ready", repos_scope: "all", own_login: true, account: "octocat" });
  expect(await r.call("github.repos.list", { query: null })).toEqual({
    repos: [repo("octocat/a", true), repo("octocat/b")],
    truncated: true,
  });
  expect([r.reads(), r.asks, r.hosted]).toEqual([1, [], []]);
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
  expect(githubRowStatus(state as GitHubPickerState, githubSource(state as GitHubPickerState).status, translate)).toBe(
    `${translate("composer.envConnected")} · octocat`,
  );
  // Past its freshness the next open reads again.
  r.tick(CLOUD_V2_PICKER_FRESH_MS + 1);
  await r.call("github.status", {});
  expect(r.reads()).toBe(2);
});

test("what the bridge kept is drawn at once, and the newer answer that follows serves the next read", async () => {
  const kept = answer({ accounts: [me], repos: [repo("octocat/old")], pending: true } as Partial<CloudV2Picker>);
  const r = rig(() => [kept, answer({ accounts: [me], repos: [repo("octocat/old"), repo("octocat/new")] })]);
  expect(await r.call("github.repos.list", { query: null })).toEqual({
    repos: [repo("octocat/old")],
    truncated: false,
  });
  await Promise.resolve();
  expect(await r.call("github.repos.list", { query: null })).toEqual({
    repos: [repo("octocat/old"), repo("octocat/new")],
    truncated: false,
  });
  expect(r.reads()).toBe(1);
  // Nothing kept yet: the menu waits for the read rather than saying there is no repository.
  const first = rig(() => [
    answer({ accounts: [me], pending: true } as Partial<CloudV2Picker>),
    answer({ accounts: [me], repos: [repo("octocat/a")] }),
  ]);
  expect(await first.call("github.repos.list", { query: null })).toEqual({
    repos: [repo("octocat/a")],
    truncated: false,
  });
});

test("a search is the words over the list; past it the bridge reads on only with a press to spend", async () => {
  const list = () => [answer({ accounts: [me], repos: [repo("octocat/a"), repo("octocat/web")], truncated: true })];
  const r = rig(list, true, () => answer({ accounts: [me], repos: [repo("octocat/deep")] }));
  expect(await r.call("github.repos.list", { query: " WEB " })).toEqual({
    repos: [repo("octocat/web")],
    truncated: true,
  });
  expect(r.asks).toEqual([]);
  expect(await r.call("github.repos.list", { query: "deep" })).toEqual({
    repos: [repo("octocat/deep")],
    truncated: false,
  });
  expect(r.asks).toEqual(["picker:deep"]);
  // No press: the search is what the list answers, and no error.
  const pressless = rig(list);
  expect(await pressless.call("github.repos.list", { query: "deep" })).toEqual({ repos: [], truncated: true });
  expect(pressless.asks).toEqual(["picker:deep"]);
  // The whole list was read: nothing to ask.
  const whole = rig(() => [answer({ accounts: [me], repos: [repo("octocat/a")] })]);
  expect(await whole.call("github.repos.list", { query: "deep" })).toEqual({ repos: [], truncated: false });
  expect(whole.asks).toEqual([]);
});

// cmux#76200: sharing this Mac's gh login is off by default, so the cmux GitHub App is the picker's connection then:
// an installed App's repositories list in Add project's GitHub page, and Connect opens its install.
test("no gh account, or the login not carried: the cmux GitHub App's status, repositories and Connect", async () => {
  for (const said of [answer({}), answer({ accounts: [me], carried: false })]) {
    const r = rig(() => [said]);
    expect(await r.call("github.status", {})).toEqual({ state: "not_connected", repos_scope: null });
    expect(await r.call("github.repos.list", { query: null })).toEqual({ repos: [], truncated: false });
    expect(await r.call("github.repos.list", { query: "acme" })).toEqual({ repos: [], truncated: false });
    await r.call("github.connect", {});
    expect(r.hosted).toEqual(["github.status", "github.repos.list", "github.repos.list", "github.connect"]);
    // The bridge's own read is never a press: a search for more is not asked of it.
    expect(r.asks).toEqual([]);
  }
});

test("the login not carried: an installed App's repositories reach the folder menu's GitHub page", async () => {
  const hosted: string[] = [];
  const call = cloudV2GitHubCall(
    {
      on: () => true,
      told: async (heard) => void heard(answer({ accounts: [me], carried: false })._meta),
      ask: async () => {
        throw new Error("permission.person_required");
      },
    },
    async (method) => {
      hosted.push(method);
      return method === "github.status"
        ? { state: "ready", repos_scope: "selected" }
        : { repos: [repo("acme/app", true), repo("acme/site")], truncated: false };
    },
  );
  const picker = createGitHubPicker(call);
  picker.open();
  for (let i = 0; i < 20 && !picker.snapshot().repos; i++) await new Promise((resolve) => setTimeout(resolve, 0));
  const state = picker.snapshot();
  expect(state.status).toMatchObject({ state: "ready", reposScope: "selected" });
  expect(state.status?.ownLogin).toBeFalsy();
  expect(state.repos?.map((item) => item.fullName)).toEqual(["acme/app", "acme/site"]);
  expect(hosted).toEqual(["github.status", "github.repos.list"]);
});

test("Connect with an account reads again and opens nothing", async () => {
  const r = rig(() => [answer({ accounts: [me], repos: [repo("octocat/a")] })]);
  await r.call("github.status", {});
  expect(await r.call("github.connect", { add_account: true })).toEqual({ opened: false });
  expect([r.reads(), r.asks]).toEqual([2, []]);
});

test("a bridge that tells nothing leaves the app's own picker; one that stops telling keeps what was read", async () => {
  const never = rig(() => new Error("refused"));
  expect(await never.call("github.status", {})).toEqual({ state: "not_connected", repos_scope: null });
  // Not read again at once: each read is a chat of the bridge.
  await never.call("github.repos.list", { query: null });
  expect(never.reads()).toBe(1);
  expect(never.hosted).toEqual(["github.status", "github.repos.list"]);
  never.tick(CLOUD_V2_PICKER_RETRY_MS + 1);
  await never.call("github.status", {});
  expect(never.reads()).toBe(2);
  // A chat that is told no picker (an older bridge) is no answer.
  const old = rig(() => [{ _meta: { "cmux.cloud": { backend: "v2" } } }]);
  await old.call("github.status", {});
  expect(old.hosted).toEqual(["github.status"]);

  let down = false;
  const r = rig(() =>
    down ? new Error("gone") : [answer({ accounts: [me], repos: [repo("octocat/a"), repo("octocat/web")] })],
  );
  await r.call("github.status", {});
  down = true;
  r.tick(CLOUD_V2_PICKER_FRESH_MS + 1);
  expect(await r.call("github.repos.list", { query: "web" })).toEqual({
    repos: [repo("octocat/web")],
    truncated: false,
  });
  expect(r.hosted).toEqual([]);
});

test("GitHub's refusal with nothing read is the list's error, a rate limit by its code", async () => {
  const limited = rig(() => [answer({ accounts: [me], error: "API rate limit exceeded" })]);
  await expect(limited.call("github.repos.list", { query: null })).rejects.toMatchObject({
    code: "github.rate_limited",
  });
  const failed = rig(() => [answer({ accounts: [me], error: "gh: could not reach github.com" })]);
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
  const r = rig(() => [answer({ accounts: [me], repos: [repo("octocat/a", true)] })]);
  const picker = createGitHubPicker(r.call);
  picker.open();
  for (let i = 0; i < 20 && !picker.snapshot().repos; i++) await new Promise((resolve) => setTimeout(resolve, 0));
  const state = picker.snapshot();
  expect(state.status).toMatchObject({ state: "ready", ownLogin: true, account: "octocat" });
  expect(state.repos?.map((entry) => entry.fullName)).toEqual(["octocat/a"]);
  expect([r.reads(), r.asks]).toEqual([1, []]);
});
