/// Cloud v2 behind the composer's GitHub repository picker (githubRepos.ts): Add project's GitHub row, its
/// repository list and Connect, supporting BOTH Cloud GitHub auth methods:
///   1. cmux GitHub App (answered by `host`, the native app's `AgentPaneGitHub`), AND
///   2. Local Mac `gh` login proxy (answered by the `cmux-bridge` picker when `cloud.useMyGitHubLogin` is enabled).
///
/// Routing rules:
///   - `cloud.github.setAuthMode`: clears the cached bridge picker and forwards to `host` so an immediate
///     re-read after opting into `"local"` or `"app"` sees the updated setting.
///   - `github.status`:
///       * When `picker.carried` is true AND a signed-in local `gh` account exists: return the bridge status
///         (`own_login: true`, `repos_scope: "all"`) directly with zero extra host round-trips.
///       * Otherwise (local `gh` proxy is off, or no local `gh` account is signed in): check `host("github.status")`.
///         If the host reports a connected cmux GitHub App (`state === "ready"`), or an explicit
///         `github_auth_mode` (`"unset"`, `"app"`, `"none"`), return the host reply (enriched with any
///         detected `local_account`) so both the GitHub App and first-time `GitHubCloudSetupCard` work.
///         Only fall back to the bridge's `not_connected` message when the host has no App and no `github_auth_mode`.
///   - `github.repos.list`:
///       * When `picker.carried` is true AND a signed-in local `gh` account exists: list repositories from the
///         local `gh` bridge (`gh api user/repos`), with search past the initial page via `picker:<q>`.
///       * Otherwise delegate to `host` (cmux GitHub App) when the App is connected, or report `not_connected`.
///   - `github.connect`:
///       * When `picker.carried` is true AND a signed-in local `gh` account exists (local-only mode): re-read
///         and return `{ opened: false }`.
///       * When `picker.carried` is false and the host manages App onboarding/connections: forward to `host`
///         so installing/reconfiguring the cmux GitHub App works seamlessly.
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

function activeBridgeAccount(picker: CloudV2Picker | undefined): { host: string; user: string } | undefined {
  if (!picker) return undefined;
  const account = picker.accounts.find((a) => a.active) ?? picker.accounts[0];
  return account?.user ? { host: account.host || "github.com", user: account.user } : undefined;
}

/// `github.status` for what the bridge read.
export function cloudV2GitHubStatus(picker: CloudV2Picker): Record<string, unknown> {
  const account = activeBridgeAccount(picker);
  const own = { repos_scope: null, own_login: true };
  if (!account) return { state: "not_connected", ...own, message: translate("cloudV2.github.noLogin") };
  if (!picker.carried) return { state: "not_connected", ...own, message: translate("cloudV2.github.notCarried") };
  return { state: "ready", ...own, repos_scope: "all", ...(account.user ? { account: account.user } : {}) };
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

/// The picker's host (`createGitHubPicker`'s `call`) with Cloud v2 local `gh` and cmux GitHub App routing.
export function cloudV2GitHubCall(port: CloudV2GitHubPort, host: Call, now: () => number = Date.now): Call {
  let last: { at: number; picker: CloudV2Picker } | undefined;
  let lastHostStatus: HostStatusReply | undefined;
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
    const asking = out.get(query) ?? port.ask(`picker:${query}`).then(cloudV2PickerOf, () => undefined);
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
      // Clear cached picker state so the next status/list read reflects the newly chosen auth mode.
      last = undefined;
      failed = undefined;
      lastHostStatus = undefined;
      return host(method, params);
    }
    if (method === "github.status") {
      const picker = await read(null);
      if (!picker) return readHostStatus(params).then((reply) => reply ?? host(method, params));
      // When the user explicitly opted into Mac `gh` login proxy and has an active local `gh` account,
      // serve the local bridge status directly without extra host round-trips.
      if (picker.carried && picker.accounts.length > 0) {
        return cloudV2GitHubStatus(picker);
      }
      // Otherwise (Mac `gh` proxy is off — the default — or no local `gh` login is present), check the host
      // so a connected cmux GitHub App or first-time `GitHubCloudSetupCard` (`github_auth_mode: "unset"`)
      // is never shadowed by the disabled local bridge.
      const hostReply = await readHostStatus(params);
      if (hostOwnsFlow(hostReply)) {
        const localAccount = activeBridgeAccount(picker);
        return localAccount && !hostReply!.local_account ? { ...hostReply!, local_account: localAccount } : hostReply!;
      }
      return cloudV2GitHubStatus(picker);
    }
    if (method === "github.repos.list") {
      const query = typeof params.query === "string" && params.query.trim() ? params.query.trim() : null;
      if (lastHostStatus?.state === "ready" && lastHostStatus.github_auth_mode !== "local") {
        return host(method, params);
      }
      const picker = await read(query);
      if (!picker) return host(method, params);
      if (!picker.carried) {
        if (lastHostStatus === undefined) await readHostStatus({});
        if (lastHostStatus?.state === "ready") return host(method, params);
      }
      if (!picker.accounts.length || !picker.carried) throw refusal("github.not_connected", "");
      if (picker.error && !picker.repos.length)
        throw refusal(/rate limit/i.test(picker.error) ? "github.rate_limited" : "github.unavailable", picker.error);
      return { repos: picker.repos, truncated: picker.truncated };
    }
    if (method === "github.connect") {
      const picker = await read(null, true);
      if (!picker) return host(method, params);
      if (!picker.carried) {
        if (lastHostStatus === undefined) await readHostStatus({});
        if (hostOwnsFlow(lastHostStatus)) return host(method, params);
      }
      if (!picker.accounts.length) throw refusal("github.connect_failed", translate("cloudV2.github.noLogin"));
      if (!picker.carried) throw refusal("github.connect_failed", translate("cloudV2.github.notCarried"));
      // Connected already via this Mac's gh login, and nothing of cmux's opens on GitHub.
      return { opened: false };
    }
    return host(method, params);
  };
}
