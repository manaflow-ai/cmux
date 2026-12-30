/// Cloud v2 behind the composer's GitHub repository picker (githubRepos.ts): Add project's GitHub row, its
/// repository list and Connect, supporting BOTH Cloud GitHub auth methods:
///   1. cmux GitHub App (answered by `host`, the native app's `AgentPaneGitHub`), AND
///   2. Local Mac `gh` login proxy (answered by the `cmux-bridge` picker when `cloud.useMyGitHubLogin` is enabled).
///
/// Routing rules (App-first, #76486):
///   - `cloud.github.setAuthMode`: forwards to `host`, clears cached picker/host state and failure cooldown,
///     and routes immediately to `"bridge"` or `"host"` so opting into Mac's GitHub login reads fresh repos
///     without waiting 20 s.
///   - `github.status`:
///       * Ask `host("github.status")` first (~100 ms). If the cmux GitHub App is connected (`state === "ready"`
///         and `github_auth_mode !== "local"`) OR `use_my_github_login === false`, return the host reply
///         immediately without spawning a hidden Cloud v2 bridge session (avoiding a 12 s timeout on every open).
///       * Otherwise (`use_my_github_login` is opted in, `github_auth_mode === "local"`, or an older host omits
///         `use_my_github_login`): read from the local `gh` bridge. When `picker.carried` is true and an active
///         local account exists, return the bridge status (`own_login: true`, `repos_scope: "all"`) merged with
///         host auth metadata. If the bridge is disabled or has no account and `hostOwnsFlow(hostReply)`, let the
///         host reply win (enriched with any detected `local_account`).
///   - `github.repos.list`:
///       * When routed to `"host"` (or a ready GitHub App outside `"local"` mode): delegate directly to `host`.
///       * Otherwise read from the local `gh` bridge (`gh api user/repos`), with search past the initial page via
///         `picker:<q>`, falling back to `host` if the bridge is disabled while the App is ready.
///   - `github.connect`:
///       * When routed to `"host"`: forward to `host` so installing/reconfiguring the cmux GitHub App works.
///       * Otherwise re-read the local `gh` bridge (forwarding to `host` if disabled and `hostOwnsFlow`).
import { cloudV2Refused, cloudV2RefusedHold } from "./cloudV2Refused";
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

const WS_SPLIT_RE = /\s+/;
const RATE_LIMIT_RE = /rate limit/i;
const RETURN_UNDEF = () => undefined;
const EMPTY_PARAMS: Record<string, unknown> = {};
const OPENED_FALSE = { opened: false };

/// How long one answer serves the menu: its status read, then its list read, are one ask.
export const CLOUD_V2_PICKER_FRESH_MS = 60_000;
/// How long after an ask that failed the next is held back.
export const CLOUD_V2_PICKER_RETRY_MS = 20_000;

/// The picker of an answer, undefined for an answer that carries none (an older bridge).
export function cloudV2PickerOf(answer: unknown): CloudV2Picker | undefined {
  const cloud = (answer as { _meta?: Record<string, unknown> } | undefined)?._meta?.["cmux.cloud"];
  const raw = (cloud as { githubPicker?: unknown } | undefined)?.githubPicker as Partial<CloudV2Picker> | undefined;
  if (!raw || typeof raw !== "object" || !Array.isArray(raw.accounts) || !Array.isArray(raw.repos)) return undefined;
  const accounts: CloudV2Picker["accounts"] = [];
  for (let i = 0; i < raw.accounts.length; i += 1) {
    const a = raw.accounts[i];
    if (a && typeof a.user === "string") accounts.push(a);
  }
  const picker: CloudV2Picker = {
    accounts,
    carried: raw.carried !== false,
    repos: raw.repos,
    truncated: raw.truncated === true,
  };
  if (typeof raw.error === "string" && raw.error) picker.error = raw.error;
  if (raw.pending === true) picker.pending = true;
  return picker;
}

function activeBridgeAccount(picker: CloudV2Picker | undefined): { host: string; user: string } | undefined {
  if (!picker) return undefined;
  const accounts = picker.accounts;
  let account: CloudV2Picker["accounts"][number] | undefined;
  for (let i = 0; i < accounts.length; i += 1) {
    if (accounts[i]!.active) {
      account = accounts[i];
      break;
    }
  }
  if (!account) account = accounts[0];
  return account?.user ? { host: account.host || "github.com", user: account.user } : undefined;
}

/// `github.status` for what the bridge read.
export function cloudV2GitHubStatus(picker: CloudV2Picker): Record<string, unknown> {
  const account = activeBridgeAccount(picker);
  if (!account) {
    return { state: "not_connected", repos_scope: null, own_login: true, message: translate("cloudV2.github.noLogin") };
  }
  if (!picker.carried) {
    return {
      state: "not_connected",
      repos_scope: null,
      own_login: true,
      message: translate("cloudV2.github.notCarried"),
    };
  }
  const status: Record<string, unknown> = { state: "ready", repos_scope: "all", own_login: true };
  if (account.user) status.account = account.user;
  return status;
}

const refusal = (code: string, message: string) => Object.assign(new Error(message), { code });

type HostStatusReply = Record<string, unknown> & {
  state?: unknown;
  github_auth_mode?: unknown;
  use_my_github_login?: unknown;
  local_account?: unknown;
};

function asHostStatus(reply: unknown): HostStatusReply | undefined {
  return reply && typeof reply === "object" ? (reply as HostStatusReply) : undefined;
}

function hostOwnsFlow(reply: HostStatusReply | undefined): boolean {
  if (!reply) return false;
  if (reply.state === "ready") return true;
  const mode = reply.github_auth_mode;
  return mode === "unset" || mode === "app" || mode === "none";
}

function mergeHostAuthMeta(
  status: Record<string, unknown>,
  hostReply: HostStatusReply | undefined,
): Record<string, unknown> {
  const out: Record<string, unknown> = { ...status };
  if (hostReply?.github_auth_mode !== undefined) out.github_auth_mode = hostReply.github_auth_mode;
  if (hostReply?.use_my_github_login !== undefined) out.use_my_github_login = hostReply.use_my_github_login;
  if (hostReply?.local_account !== undefined) out.local_account = hostReply.local_account;
  return out;
}

/// The picker's host (`createGitHubPicker`'s `call`) with App-first Cloud v2 local `gh` and cmux GitHub App routing.
export function cloudV2GitHubCall(port: CloudV2GitHubPort, host: Call, now: () => number = Date.now): Call {
  let last: { at: number; picker: CloudV2Picker } | undefined;
  let lastHostStatus: HostStatusReply | undefined;
  const out = new Map<string, Promise<CloudV2Picker | undefined>>();
  let failed: number | undefined;
  /// Which backing answered the latest `github.status`: `"host"` (cmux GitHub App connected, or
  /// `cloud.useMyGitHubLogin` is explicitly off) skips spawning a hidden bridge session.
  let route: "unknown" | "host" | "bridge" = "unknown";
  // What was read last, with `query`'s words over it; undefined when nothing ever was.
  const stale = (query: string | null): CloudV2Picker | undefined => {
    if (!last) return undefined;
    const trimmed = query?.trim();
    if (!trimmed) return last.picker;
    const words = trimmed.toLowerCase().split(WS_SPLIT_RE);
    const source = last.picker.repos;
    const repos: CloudV2Picker["repos"] = [];
    for (let i = 0; i < source.length; i += 1) {
      const repo = source[i]!;
      const lower = repo.full_name.toLowerCase();
      let ok = true;
      for (let j = 0; j < words.length; j += 1) {
        if (!lower.includes(words[j]!)) {
          ok = false;
          break;
        }
      }
      if (ok) repos.push(repo);
    }
    return { ...last.picker, repos };
  };
  let running: Promise<CloudV2Picker | undefined> | undefined;
  // A read the host refused holds the next ones back, a fresh one too (cloudV2Refused.ts).
  const refusedHold = cloudV2RefusedHold();
  // What the bridge tells of the open list. `fresh`: read now, whatever was read before.
  const open = (fresh = false): Promise<CloudV2Picker | undefined> => {
    if (!fresh && last && now() - last.at < CLOUD_V2_PICKER_FRESH_MS) return Promise.resolve(last.picker);
    if (running) return running;
    if (refusedHold.held(now())) return Promise.resolve(last?.picker);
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
      port.told(heard).then(
        () => {
          refusedHold.let();
          done();
        },
        (error: unknown) => {
          if (cloudV2Refused(error)) refusedHold.refused(now());
          done();
        },
      );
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
    const asking = out.get(query) ?? port.ask(`picker:${query}`).then(cloudV2PickerOf, RETURN_UNDEF);
    out.set(query, asking);
    const far = await asking;
    out.delete(query);
    return far ?? near;
  };
  const readHostStatus = async (params: Record<string, unknown>): Promise<HostStatusReply | undefined> => {
    try {
      const reply = asHostStatus(await host("github.status", params));
      lastHostStatus = reply;
      return reply;
    } catch {
      return undefined;
    }
  };
  return async (method, params) => {
    if (!port.on()) return host(method, params);
    if (method === "cloud.github.setAuthMode") {
      // Switching auth mode invalidates any cached bridge/host state or failure cooldown so opting into
      // Mac's GitHub login immediately reads fresh repositories instead of waiting 20 s.
      const reply = await host(method, params);
      last = undefined;
      failed = undefined;
      lastHostStatus = undefined;
      route = params.mode === "local" || params.use_my_github_login === true ? "bridge" : "host";
      return reply;
    }
    if (method === "github.status") {
      const hostReply = await readHostStatus(params);
      // App-first (#76486): an installed cmux GitHub App (outside explicit "local" mode) or an explicit
      // opt-out of Mac's GitHub login settles status immediately without spawning a hidden bridge session.
      if (
        hostReply &&
        ((hostReply.state === "ready" && hostReply.github_auth_mode !== "local") ||
          hostReply.use_my_github_login === false)
      ) {
        route = "host";
        const localAccount = activeBridgeAccount(last?.picker);
        return localAccount && !hostReply.local_account ? { ...hostReply, local_account: localAccount } : hostReply;
      }
      const picker = await read(null);
      if (picker) {
        if (picker.carried && picker.accounts.length > 0) {
          route = "bridge";
          return mergeHostAuthMeta(cloudV2GitHubStatus(picker), hostReply);
        }
        // Local gh proxy is disabled (`carried: false`) or no local account is present:
        // let an App-managing host reply win over the bridge's `not_connected` message.
        if (hostOwnsFlow(hostReply)) {
          route = "host";
          const localAccount = activeBridgeAccount(picker);
          return localAccount && !hostReply!.local_account
            ? { ...hostReply!, local_account: localAccount }
            : hostReply!;
        }
        route = "bridge";
        return mergeHostAuthMeta(cloudV2GitHubStatus(picker), hostReply);
      }
      route = "host";
      return hostReply ?? host(method, params);
    }
    if (method === "github.repos.list") {
      if (route === "host") return host(method, params);
      const query = typeof params.query === "string" && params.query.trim() ? params.query.trim() : null;
      if (lastHostStatus?.state === "ready" && lastHostStatus.github_auth_mode !== "local") {
        return host(method, params);
      }
      const picker = await read(query);
      if (!picker) return host(method, params);
      if (!picker.carried) {
        if (lastHostStatus === undefined) await readHostStatus(EMPTY_PARAMS);
        if (lastHostStatus?.state === "ready") return host(method, params);
      }
      if (!picker.accounts.length || !picker.carried) throw refusal("github.not_connected", "");
      if (picker.error && !picker.repos.length)
        throw refusal(RATE_LIMIT_RE.test(picker.error) ? "github.rate_limited" : "github.unavailable", picker.error);
      return { repos: picker.repos, truncated: picker.truncated };
    }
    if (method === "github.connect") {
      if (route === "host") return host(method, params);
      const picker = await read(null, true);
      if (!picker) return host(method, params);
      if (!picker.carried) {
        if (lastHostStatus === undefined) await readHostStatus(EMPTY_PARAMS);
        if (hostOwnsFlow(lastHostStatus)) return host(method, params);
      }
      if (!picker.accounts.length) throw refusal("github.connect_failed", translate("cloudV2.github.noLogin"));
      if (!picker.carried) throw refusal("github.connect_failed", translate("cloudV2.github.notCarried"));
      // Connected already via this Mac's gh login, and nothing of cmux's opens on GitHub.
      return OPENED_FALSE;
    }
    return host(method, params);
  };
}
