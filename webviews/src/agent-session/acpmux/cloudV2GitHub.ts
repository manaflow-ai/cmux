/// Cloud v2 behind the composer's GitHub repository picker (githubRepos.ts): Add project's GitHub row, its
/// repository list and Connect, with the picker's store and menu unchanged.
///
/// Cloud v2's connection to GitHub is this Mac's own gh login: the bridge carries every gh account to a chat's
/// machine (cloud-ts/apps/cmux-bridge/src/github.ts), which then clones and pushes as the person. So the picker's
/// three host calls are answered from what the bridge reads here (`cloud_github picker`: the gh accounts and the
/// repositories they reach), in the calls' own shapes:
///   github.status      ready with the active account's name when gh has one; else not connected, with how to
///   github.repos.list  the repositories read (a search reads further and finds `owner/name` by name)
///   github.connect     nothing to open: `opened: false` when gh has an account, else how to add one
/// Off (no `cloud-v2` harness), and whenever the bridge has never answered, each call goes to the host as before.
import { translate } from "./i18n";

type Call = (method: string, params: Record<string, unknown>) => Promise<unknown>;

/// The bridge's answer (`_meta["cmux.cloud"].githubPicker`, github.ts `GithubPicker`).
export type CloudV2Picker = {
  accounts: { host: string; user: string; active: boolean }[];
  /// The setting that carries this Mac's GitHub login to Cloud is on.
  carried: boolean;
  repos: { full_name: string; private: boolean; default_branch: string | null }[];
  truncated: boolean;
  error?: string;
};

export type CloudV2GitHubPort = {
  /// Cloud v2 is on (`cloudV2On` of the catalog drawn now).
  on(): boolean;
  /// Asks the bridge `cloud_github <value>` with no chat on screen; its whole answer.
  ask(value: string): Promise<unknown>;
};

/// How long one answer serves the menu: its status read, then its list read, are one ask.
export const CLOUD_V2_PICKER_FRESH_MS = 60_000;
/// How long after an ask that failed the next is held back.
export const CLOUD_V2_PICKER_RETRY_MS = 20_000;

/// The picker of an answer, undefined for an answer that carries none (an older bridge).
export function cloudV2PickerOf(answer: unknown): CloudV2Picker | undefined {
  const cloud = (answer as { _meta?: Record<string, unknown> } | undefined)?._meta?.["cmux.cloud"];
  const raw = (cloud as { githubPicker?: unknown } | undefined)?.githubPicker as Partial<CloudV2Picker> | undefined;
  if (!raw || typeof raw !== "object" || !Array.isArray(raw.accounts) || !Array.isArray(raw.repos)) return undefined;
  return {
    accounts: raw.accounts.filter((a) => a && typeof a.user === "string"),
    carried: raw.carried !== false,
    repos: raw.repos,
    truncated: raw.truncated === true,
    ...(typeof raw.error === "string" && raw.error ? { error: raw.error } : {}),
  };
}

/// `github.status` for what the bridge read.
export function cloudV2GitHubStatus(picker: CloudV2Picker): Record<string, unknown> {
  const account = picker.accounts.find((a) => a.active) ?? picker.accounts[0];
  const own = { repos_scope: null, own_login: true };
  if (!account) return { state: "not_connected", ...own, message: translate("cloudV2.github.noLogin") };
  if (!picker.carried) return { state: "not_connected", ...own, message: translate("cloudV2.github.notCarried") };
  return { state: "ready", ...own, repos_scope: "all", ...(account.user ? { account: account.user } : {}) };
}

const refusal = (code: string, message: string) => Object.assign(new Error(message), { code });

/// The picker's host (`createGitHubPicker`'s `call`) with Cloud v2 in front. `host` is the app's own.
export function cloudV2GitHubCall(port: CloudV2GitHubPort, host: Call, now: () => number = Date.now): Call {
  let last: { at: number; picker: CloudV2Picker } | undefined;
  const out = new Map<string, Promise<CloudV2Picker | undefined>>();
  let failed: number | undefined;
  // What was read last, with `query`'s words over it; undefined when nothing ever was.
  const stale = (query: string | null): CloudV2Picker | undefined => {
    if (!last) return undefined;
    const words = (query ?? "").toLowerCase().split(/\s+/).filter(Boolean);
    const repos = last.picker.repos.filter((repo) =>
      words.every((word) => repo.full_name.toLowerCase().includes(word)),
    );
    return { ...last.picker, repos };
  };
  // What the bridge has for `query` (null: the open list). `fresh`: asked now, whatever was read before. An ask
  // that fails (no bridge answer, a refused gesture) leaves what was read last; undefined when nothing ever was.
  const read = (query: string | null, fresh = false): Promise<CloudV2Picker | undefined> => {
    if (query === null && !fresh && last && now() - last.at < CLOUD_V2_PICKER_FRESH_MS)
      return Promise.resolve(last.picker);
    const key = query ?? "";
    const running = out.get(key);
    if (running) return running;
    // An ask that just failed is not made again for a while: each one starts and ends a session of the bridge.
    if (!fresh && failed !== undefined && now() - failed < CLOUD_V2_PICKER_RETRY_MS)
      return Promise.resolve(stale(query));
    const asked = port
      .ask(query === null ? "picker" : `picker:${query}`)
      .then(cloudV2PickerOf, () => undefined)
      .then((picker) => {
        out.delete(key);
        if (picker && query === null) last = { at: now(), picker };
        failed = picker ? undefined : now();
        return picker ?? stale(query);
      });
    out.set(key, asked);
    return asked;
  };
  return async (method, params) => {
    if (!port.on()) return host(method, params);
    if (method === "github.status") {
      const picker = await read(null);
      return picker ? cloudV2GitHubStatus(picker) : host(method, params);
    }
    if (method === "github.repos.list") {
      const query = typeof params.query === "string" && params.query.trim() ? params.query.trim() : null;
      const picker = await read(query);
      if (!picker) return host(method, params);
      if (!picker.accounts.length || !picker.carried) throw refusal("github.not_connected", "");
      if (picker.error && !picker.repos.length)
        throw refusal(/rate limit/i.test(picker.error) ? "github.rate_limited" : "github.unavailable", picker.error);
      return { repos: picker.repos, truncated: picker.truncated };
    }
    if (method === "github.connect") {
      const picker = await read(null, true);
      if (!picker) return host(method, params);
      if (!picker.accounts.length) throw refusal("github.connect_failed", translate("cloudV2.github.noLogin"));
      if (!picker.carried) throw refusal("github.connect_failed", translate("cloudV2.github.notCarried"));
      // Connected already, and nothing of cmux's opens on GitHub: one more account is one more gh login on this
      // Mac, and a repository the accounts do not reach is GitHub's to share with them.
      return { opened: false };
    }
    return host(method, params);
  };
}
