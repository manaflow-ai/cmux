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
function rig(
  tells: () => unknown[] | Error,
  on = true,
  answers?: (value: string) => unknown,
  hostAnswers?: Record<string, unknown>,
) {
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
      if (hostAnswers && method in hostAnswers) return hostAnswers[method];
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
  expect([r.reads(), r.asks, r.hosted]).toEqual([1, [], ["github.status"]]);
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

test("no gh account, or the login not carried: not connected, saying what to do; Connect says the same", async () => {
  const none = rig(() => [answer({})]);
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
  expect(none.hosted).toEqual(["github.status"]);

  const off = rig(() => [answer({ accounts: [me], carried: false })]);
  expect(await off.call("github.status", {})).toMatchObject({
    state: "not_connected",
    message: translate("cloudV2.github.notCarried"),
  });
  await expect(off.call("github.connect", {})).rejects.toMatchObject({
    message: translate("cloudV2.github.notCarried"),
  });
});

test("cmux GitHub App connected while Mac gh proxy is off: delegates status, repos, and connect to host without spawning bridge", async () => {
  const hosted: string[] = [];
  let reads = 0;
  const call = cloudV2GitHubCall(
    {
      on: () => true,
      told: async (heard) => {
        reads += 1;
        heard(answer({ accounts: [me], carried: false })._meta);
      },
      ask: async () => {
        throw new Error("should not ask bridge when App is active");
      },
    },
    async (method) => {
      hosted.push(method);
      if (method === "github.status")
        return { state: "ready", repos_scope: "selected", github_auth_mode: "app", use_my_github_login: false };
      if (method === "github.repos.list") return { repos: [repo("manaflow-ai/cmux", true)], truncated: false };
      if (method === "github.connect") return { opened: true };
      return {};
    },
  );

  expect(await call("github.status", {})).toMatchObject({
    state: "ready",
    repos_scope: "selected",
    github_auth_mode: "app",
    use_my_github_login: false,
  });
  expect(await call("github.repos.list", { query: null })).toEqual({
    repos: [repo("manaflow-ai/cmux", true)],
    truncated: false,
  });
  expect(await call("github.connect", {})).toEqual({ opened: true });
  expect(reads).toBe(0);
  expect(hosted).toEqual(["github.status", "github.repos.list", "github.connect"]);
});

test("first-time unset mode passes host github_auth_mode through for setup card and invalidates cache on setAuthMode", async () => {
  let carried = false;
  let reads = 0;
  const call = cloudV2GitHubCall(
    {
      on: () => true,
      told: async (heard) => {
        reads += 1;
        heard(answer({ accounts: [me], carried, repos: carried ? [repo("octocat/private", true)] : [] })._meta);
      },
      ask: async () => answer({ accounts: [me], carried }),
    },
    async (method, params) => {
      if (method === "cloud.github.setAuthMode") {
        if (params.use_my_github_login === true) carried = true;
        return { ok: true, github_auth_mode: params.mode };
      }
      if (method === "github.status") {
        return {
          state: "not_connected",
          repos_scope: null,
          github_auth_mode: carried ? "local" : "unset",
          use_my_github_login: carried,
        };
      }
      if (method === "github.connect") return { opened: true };
      return { repos: [], truncated: false };
    },
  );

  // First open with default use_my_github_login=false surfaces host's `github_auth_mode: "unset"` with 0 bridge spawns.
  expect(await call("github.status", {})).toMatchObject({
    state: "not_connected",
    github_auth_mode: "unset",
    use_my_github_login: false,
  });
  // Choosing App connect opens the host GitHub App flow without spawning the bridge.
  expect(await call("github.connect", {})).toEqual({ opened: true });
  expect(reads).toBe(0);

  // Choosing Local Mac gh login clears cached state and immediately lists repos from local gh in one bridge read!
  await call("cloud.github.setAuthMode", { mode: "local", use_my_github_login: true });
  expect(await call("github.status", {})).toEqual({
    state: "ready",
    repos_scope: "all",
    own_login: true,
    account: "octocat",
    github_auth_mode: "local",
    use_my_github_login: true,
  });
  expect(await call("github.repos.list", { query: null })).toEqual({
    repos: [repo("octocat/private", true)],
    truncated: false,
  });
  expect(reads).toBe(1);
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
  expect(r.hosted).toEqual(["github.status"]);
});

test("App-first: ready cmux GitHub App or opt-out local login never spawns a hidden bridge session", async () => {
  // App connected: bridge is never asked; repos and connect stay on the host.
  const app = rig(() => [answer({ accounts: [me], repos: [repo("octocat/local")] })], true, undefined, {
    "github.status": { state: "ready", repos_scope: "selected", github_auth_mode: "app", use_my_github_login: false },
    "github.repos.list": { repos: [repo("acme/app")], truncated: false },
    "github.connect": { opened: true },
  });
  expect(await app.call("github.status", {})).toMatchObject({ state: "ready", repos_scope: "selected" });
  expect(await app.call("github.repos.list", { query: null })).toEqual({ repos: [repo("acme/app")], truncated: false });
  expect(await app.call("github.connect", {})).toEqual({ opened: true });
  expect(app.reads()).toBe(0);

  // Default opt-out (use_my_github_login: false): bridge is never asked; connect opens App install.
  const optOut = rig(() => new Error("would hang 12s"), true, undefined, {
    "github.status": {
      state: "not_connected",
      repos_scope: null,
      github_auth_mode: "unset",
      use_my_github_login: false,
    },
    "github.connect": { opened: true },
  });
  expect(await optOut.call("github.status", {})).toMatchObject({
    state: "not_connected",
    github_auth_mode: "unset",
    use_my_github_login: false,
  });
  expect(await optOut.call("github.connect", {})).toEqual({ opened: true });
  expect(optOut.reads()).toBe(0);
});

test("opting into local login via cloud.github.setAuthMode clears cooldown and reads bridge repos immediately", async () => {
  let hostStatus: Record<string, unknown> = {
    state: "not_connected",
    repos_scope: null,
    github_auth_mode: "unset",
    use_my_github_login: false,
  };
  let bridgeReads = 0;
  let clock = 1_000_000;
  const call = cloudV2GitHubCall(
    {
      on: () => true,
      told: async (heard) => {
        bridgeReads += 1;
        heard(answer({ accounts: [me], repos: [repo("octocat/mac-repo", true)] })._meta);
      },
      ask: async () => {
        throw new Error("no press");
      },
    },
    async (method, params) => {
      if (method === "cloud.github.setAuthMode" && params.mode === "local") {
        hostStatus = {
          state: "not_connected",
          repos_scope: null,
          github_auth_mode: "local",
          use_my_github_login: true,
        };
        return { ok: true };
      }
      if (method === "github.status") return hostStatus;
      return { repos: [], truncated: false };
    },
    () => clock,
  );
  // First open: opt-out skips bridge completely.
  expect(await call("github.status", {})).toMatchObject({ state: "not_connected", use_my_github_login: false });
  expect(bridgeReads).toBe(0);

  // User clicks "Use my Mac's GitHub login": immediately switches to bridge and loads repos.
  await call("cloud.github.setAuthMode", { mode: "local", use_my_github_login: true });
  expect(await call("github.status", {})).toMatchObject({
    state: "ready",
    own_login: true,
    account: "octocat",
    github_auth_mode: "local",
    use_my_github_login: true,
  });
  expect(await call("github.repos.list", { query: null })).toEqual({
    repos: [repo("octocat/mac-repo", true)],
    truncated: false,
  });
  expect(bridgeReads).toBe(1);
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
