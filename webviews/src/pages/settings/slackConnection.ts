import type { SettingsClient } from "./ops";

export type SlackTeam = { slackTeamId: string; name: string; cmuxTeamId: string };
export type SlackConnection = { connected: boolean; teams: SlackTeam[] };
export type SlackState = {
  phase: "loading" | "ready" | "connecting" | "awaiting" | "disconnecting";
  teams: SlackTeam[];
  error: "failed" | "signIn" | "unavailable" | "tokenInvalid" | "nameInvalid" | "rateLimited" | "createFailed" | null;
  confirmed: boolean;
};

/** What Slack accepts for an app name and for an app configuration token (the platform checks the same). */
export const BOT_NAME_MAX = 35;
const BOT_NAME_INVALID_RE = /[\p{Cc}<>@#*_~`]/u;
const CONFIG_TOKEN_RE = /^xoxe\.xoxp-[A-Za-z0-9-]{10,1000}$/;
// Punycode-safe fast path for clean ASCII https hand-off URLs with no userinfo.
const FAST_HTTPS_HANDOFF_RE =
  /^https:\/\/(?:(?!xn--)[a-z0-9-]+(?:\.(?!xn--)[a-z0-9-]+)*\.(?!xn--)[a-z][a-z0-9-]*)(?::(\d{1,5}))?(?:\/[A-Za-z0-9\-._~!$&'()*+,;=:@/%]*)?(?:\?[A-Za-z0-9\-._~!$&'()*+,;=:@/?%]*)?(?:#[A-Za-z0-9\-._~!$&'()*+,;=:@/?%]*)?$/i;

function isSafeHttpsHandOffUrl(url: string): boolean {
  const fast = FAST_HTTPS_HANDOFF_RE.exec(url);
  if (fast && (fast[1] === undefined || Number(fast[1]) <= 65_535)) return true;
  try {
    const parsed = new URL(url);
    return parsed.protocol === "https:" && !parsed.username && !parsed.password;
  } catch {
    return false;
  }
}
const FAIL_PATTERNS: readonly (readonly [RegExp, NonNullable<SlackState["error"]>])[] = [
  [/config_token_invalid/, "tokenInvalid"],
  [/rate_limited/, "rateLimited"],
  [/app_create_failed|app_limit/, "createFailed"],
  [/unauthorized|signed_out|not_signed_in|http_401|authentication/, "signIn"],
  [/not_found|not_configured|unavailable|http_404|http_501/, "unavailable"],
];

export const validBotName = (name: string): boolean =>
  name.length >= 1 && name.length <= BOT_NAME_MAX && name.trim() === name && !BOT_NAME_INVALID_RE.test(name);
export const validConfigToken = (token: string): boolean => CONFIG_TOKEN_RE.test(token);

function isNonEmptyString(value: unknown): value is string {
  return typeof value === "string" && value.trim().length > 0;
}

function isSlackTeam(value: unknown): value is SlackTeam {
  if (value === null || typeof value !== "object" || Array.isArray(value)) return false;
  const team = value as Record<string, unknown>;
  return isNonEmptyString(team.slackTeamId) && isNonEmptyString(team.name) && isNonEmptyString(team.cmuxTeamId);
}

/** Only the native Cloud client sees the bearer. No credential or install URL is persisted. */
export class SlackConnectionController {
  private state: SlackState = { phase: "loading", teams: [], error: null, confirmed: false };
  private listeners = new Set<() => void>();
  private listenersSnapshot: (() => void)[] | null = null;
  private revision = 0;
  private disposed = false;
  private refreshAfterMutation = false;
  private confirmationRequested = false;

  constructor(private readonly client: Pick<SettingsClient, "call">) {}

  getSnapshot = (): SlackState => this.state;
  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    this.listenersSnapshot = null;
    return () => {
      if (this.listeners.delete(listener)) this.listenersSnapshot = null;
    };
  };

  private set(patch: Partial<SlackState>): void {
    if (this.disposed) return;
    this.state = { ...this.state, ...patch };
    if (this.listeners.size === 0) return;
    this.listenersSnapshot ??= Array.from(this.listeners);
    const snapshot = this.listenersSnapshot;
    for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
  }

  private fail(error: unknown): void {
    const code = (error as { code?: string } | null)?.code ?? "";
    let mapped: NonNullable<SlackState["error"]> = "failed";
    for (let i = 0; i < FAIL_PATTERNS.length; i += 1) {
      const entry = FAIL_PATTERNS[i]!;
      if (entry[0].test(code)) {
        mapped = entry[1];
        break;
      }
    }
    this.set({ phase: "ready", error: mapped });
  }

  async refresh(confirm = false): Promise<void> {
    if (this.disposed) return;
    this.confirmationRequested ||= confirm;
    if (this.state.phase === "connecting" || this.state.phase === "disconnecting") {
      this.refreshAfterMutation ||= confirm;
      return;
    }
    const revision = ++this.revision;
    try {
      const result = await this.client.call<SlackConnection>("cmux.settings.slack.request", { method: "GET" });
      if (this.disposed || revision !== this.revision) return;
      if (!Array.isArray(result.teams) || !result.teams.every(isSlackTeam) || typeof result.connected !== "boolean") {
        throw new Error("invalid response");
      }
      this.set({
        phase: "ready",
        teams: result.connected ? result.teams : [],
        error: null,
        confirmed: result.connected && (this.confirmationRequested || this.state.phase === "awaiting"),
      });
      this.confirmationRequested = false;
    } catch (error) {
      if (revision === this.revision) this.fail(error);
    }
  }

  async connect(): Promise<void> {
    await this.handOff(async () => {
      const { url } = await this.client.call<{ url: string }>("cmux.settings.slack.request", { method: "POST" });
      return url;
    });
  }

  /**
   * "Use your own bot name": the platform makes the app from the pasted configuration token (used once; this
   * class never keeps it) and answers with its install link, which opens like the default door's.
   */
  async createOwnBot(name: string, configToken: string): Promise<void> {
    const trimmed = name.trim();
    if (trimmed && !validBotName(trimmed)) return this.set({ error: "nameInvalid" });
    const trimmedToken = configToken.trim();
    if (!validConfigToken(trimmedToken)) return this.set({ error: "tokenInvalid" });
    await this.handOff(async () => {
      const params: Record<string, unknown> = { configToken: trimmedToken };
      if (trimmed) params.name = trimmed;
      const { installUrl } = await this.client.call<{ installUrl: string }>("cmux.settings.slack.create_app", params);
      return installUrl;
    });
  }

  /** Opens the one-time Slack Allow page the platform returned, then waits for cmux://slack/connected. */
  private async handOff(install: () => Promise<string>): Promise<void> {
    const phase = this.state.phase;
    if (this.disposed || phase === "connecting" || phase === "disconnecting" || phase === "awaiting") return;
    const revision = ++this.revision;
    this.set({ phase: "connecting", error: null, confirmed: false });
    try {
      const url = await install();
      if (this.disposed || revision !== this.revision) return;
      // The platform may return its own browser hand-off URL (to establish the OAuth cookie).
      if (!isSafeHttpsHandOffUrl(url)) throw new Error("invalid URL");
      await this.client.call("cmux.settings.slack.open", { url });
      if (this.disposed || revision !== this.revision) return;
      this.set({ phase: "awaiting" });
    } catch (error) {
      if (revision === this.revision) this.fail(error);
    } finally {
      if (this.refreshAfterMutation) {
        this.refreshAfterMutation = false;
        await this.refresh(true);
      }
    }
  }

  /** Opens Slack's page that shows the configuration token (api.slack.com/apps) in the system browser. */
  async openTokenPage(): Promise<void> {
    try {
      await this.client.call("cmux.settings.slack.open", { url: "https://api.slack.com/apps" });
    } catch (error) {
      this.fail(error);
    }
  }

  async disconnect(): Promise<void> {
    if (this.disposed || this.state.phase !== "ready" || !this.state.teams.length) return;
    const revision = ++this.revision;
    this.set({ phase: "disconnecting", error: null, confirmed: false });
    try {
      await this.client.call("cmux.settings.slack.request", { method: "DELETE" });
      if (this.disposed || revision !== this.revision) return;
      this.set({ phase: "ready", teams: [] });
      await this.refresh();
    } catch (error) {
      if (revision === this.revision) this.fail(error);
    } finally {
      this.refreshAfterMutation = false;
    }
  }

  dispose(): void {
    this.disposed = true;
    this.revision++;
    this.listeners.clear();
    this.listenersSnapshot = null;
  }
}
