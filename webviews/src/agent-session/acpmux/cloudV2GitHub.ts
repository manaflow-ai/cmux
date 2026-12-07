/// Cloud v2 behind the composer's GitHub repository picker (githubRepos.ts): Add project's GitHub row, its
/// repository list and Connect, with the picker's store and menu unchanged.
///
/// Cloud v2's connection to GitHub is this Mac's own gh login: the bridge carries every gh account to a chat's
/// machine (cloud-ts/apps/cmux-bridge/src/github.ts), which then clones and pushes as the person. So the picker's
/// three host calls are answered from what the bridge reads here (the gh accounts and the repositories they
/// reach), which it tells a chat started in no folder unasked: the page starts one nobody sees, reads that from
/// its events and ends it. No press of the person is spent, as none exists when a menu opens (acpmux's relay
/// lets a page set a chat's option only with one). In the calls' own shapes:
///   github.status      ready with the active account's name when gh has one; else not connected, with how to
///   github.repos.list  the repositories read (a search reads further and finds `owner/name` by name)
///   github.connect     nothing to open: `opened: false` when gh has an account, else how to add one
/// Off (no `cloud-v2` harness), whenever the bridge has never answered, and whenever the gh login is not carried
/// (`cloud.useMyGitHubLogin`, off by default: cmux#76200) or gh has no account, each call goes to the host: the cmux
/// GitHub App's connection, its repositories and its install.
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
  /// What the bridge kept from an earlier read: a newer answer follows.
  pending?: boolean;
};

export type CloudV2GitHubPort = {
  /// Cloud v2 is on (`cloudV2On` of the catalog drawn now).
  on(): boolean;
  /// Starts a chat of the bridge nobody sees, in no folder, and hands `heard` each `_meta` the bridge says of it
  /// unasked (a chat in no folder is told the picker: extras.ts `announcePicker`), until `heard` answers true or
  /// the wait is over; the chat is ended then. Needs no press of the person: a menu opening has none to spend.
  told(heard: (meta: unknown) => boolean): Promise<void>;
  /// Asks the bridge `cloud_github <value>` in such a chat; its whole answer. Only with a press to spend (a
  /// search past what was told): refused otherwise.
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
    ...(raw.pending === true ? { pending: true } : {}),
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
  let running: Promise<CloudV2Picker | undefined> | undefined;
  // What the bridge tells of the open list. `fresh`: read now, whatever was read before. The first answer told
  // is the one drawn (what the bridge kept, at once); a newer one that follows is kept for the next read. A read
  // that hears nothing leaves what was read last; undefined when nothing ever was.
  const open = (fresh = false): Promise<CloudV2Picker | undefined> => {
    if (!fresh && last && now() - last.at < CLOUD_V2_PICKER_FRESH_MS) return Promise.resolve(last.picker);
    if (running) return running;
    // A read that just heard nothing is not made again for a while: each one starts and ends a chat of the bridge.
    if (!fresh && failed !== undefined && now() - failed < CLOUD_V2_PICKER_RETRY_MS)
      return Promise.resolve(last?.picker);
    const reading = new Promise<CloudV2Picker | undefined>((resolve) => {
      let any = false;
      const heard = (meta: unknown) => {
        const picker = cloudV2PickerOf({ _meta: meta });
        if (!picker) return false;
        // Kept from an earlier read with a newer one owed: drawn only when it has something to draw.
        if (picker.pending && !picker.repos.length) return false;
        last = { at: now(), picker };
        any = true;
        failed = undefined;
        resolve(picker);
        return !picker.pending;
      };
      const done = () => {
        running = undefined;
        if (!any) failed = now();
        resolve(last?.picker);
      };
      port.told(heard).then(done, done);
    });
    running = reading;
    return reading;
  };
  // `query`'s words over the open list; a search that finds nothing where more exists asks the bridge to read on
  // (it finds `owner/name` by name), which takes a press: refused, the search stays what the list answers.
  const read = async (query: string | null, fresh = false): Promise<CloudV2Picker | undefined> => {
    const all = await open(fresh);
    if (!all || query === null) return all;
    const near = stale(query) ?? all;
    if (near.repos.length || !near.truncated || !near.accounts.length || !near.carried) return near;
    const asking = out.get(query) ?? port.ask(`picker:${query}`).then(cloudV2PickerOf, () => undefined);
    out.set(query, asking);
    const far = await asking;
    out.delete(query);
    return far ?? near;
  };
  return async (method, params) => {
    if (!port.on()) return host(method, params);
    if (method === "github.status") {
      const picker = await read(null);
      return ownLogin(picker) ? cloudV2GitHubStatus(picker) : host(method, params);
    }
    if (method === "github.repos.list") {
      const query = typeof params.query === "string" && params.query.trim() ? params.query.trim() : null;
      const picker = await read(query);
      if (!ownLogin(picker)) return host(method, params);
      if (picker.error && !picker.repos.length)
        throw refusal(/rate limit/i.test(picker.error) ? "github.rate_limited" : "github.unavailable", picker.error);
      return { repos: picker.repos, truncated: picker.truncated };
    }
    if (method === "github.connect") {
      // Known not carried (the default): Connect is the App's install at once, with no fresh read of the bridge first.
      if (last && !ownLogin(last.picker)) return host(method, params);
      const picker = await read(null, true);
      if (!ownLogin(picker)) return host(method, params);
      // Connected already, and nothing of cmux's opens on GitHub: one more account is one more gh login on this
      // Mac, and a repository the accounts do not reach is GitHub's to share with them.
      return { opened: false };
    }
    return host(method, params);
  };
}

/// Whether the bridge's answer is the picker's connection: this Mac's gh login, carried (`cloud.useMyGitHubLogin`
/// on) with an account. Otherwise (the setting is off by default, cmux#76200, or gh has no account) the cmux GitHub
/// App is the connection: status, repositories and Connect are the app's own calls, so an installed App's
/// repositories list in Add project's GitHub page and Connect opens its install.
function ownLogin(picker: CloudV2Picker | undefined): picker is CloudV2Picker {
  return picker !== undefined && picker.carried && picker.accounts.length > 0;
}
