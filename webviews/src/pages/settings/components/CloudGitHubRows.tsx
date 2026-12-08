// Unified GitHub setup & auth controls for Settings > Cloud:
// - `cloud.githubAuthMode` (synced choice menu for App vs local Mac `gh` proxy vs Off)
// - `cloud.githubApp` (Option 1: live cmux GitHub App status + Connect / Configure / Sign In)
// - `cloud.useMyGitHubLogin` (Option 2: synced toggle for Mac `gh` proxy, live `gh` CLI status,
//   and inline `gh` sign-in if no local account is connected yet)
import { Button } from "../../../ui/Button";
import { DeviceSignInCard, ProviderMark } from "../../shared/signIn/DeviceSignInCard";
import { parseAccountRow } from "../../shared/signIn/accountSignIn";
import { useRowState, useSettingsSelector, useStore } from "../context";
import { Select } from "../editors/Select";
import { Switch } from "../editors/ToggleEditor";
import type { EditorProps } from "../editors/types";
import type { SettingsStore } from "../store";
import { locale, text } from "../strings";
import { terminalSignIn, useSettingsSignIn } from "./useSettingsSignIn";

export const CLOUD_GITHUB_AUTH_MODE_KEY = "cloud.githubAuthMode";
export const CLOUD_USE_MY_GITHUB_LOGIN_KEY = "cloud.useMyGitHubLogin";
export const CLOUD_GITHUB_APP_ROW_KEY = "cloud.githubApp";

const ENGLISH_MODE_LABELS: Readonly<Record<string, string>> = {
  unset: "Not set",
  app: "cmux GitHub App (Recommended)",
  local: "Proxy this Mac's gh login",
  none: "Off (public repos only)",
};

export type SyncAuthModeContext = {
  loginValue: unknown;
  loginWritable: boolean;
  localBlocked: boolean;
};

export type SyncLoginContext = {
  modeValue: unknown;
  modeWritable: boolean;
  hasConnectedApp: boolean;
};

/**
 * Persists a new `cloud.githubAuthMode` and keeps `cloud.useMyGitHubLogin` in sync when writable.
 * Respects org/MDM policy locks: choosing `"local"` is a no-op if `cloud.useMyGitHubLogin` is
 * managed-off.
 */
export function syncCloudGitHubAuthMode(
  store: Pick<SettingsStore, "set">,
  next: string,
  ctx: SyncAuthModeContext,
): void {
  if (next === "local") {
    if (ctx.localBlocked) return;
    void store.set(CLOUD_GITHUB_AUTH_MODE_KEY, "local");
    if (ctx.loginValue !== true && ctx.loginWritable) {
      void store.set(CLOUD_USE_MY_GITHUB_LOGIN_KEY, true);
    }
    return;
  }
  void store.set(CLOUD_GITHUB_AUTH_MODE_KEY, next);
  if ((next === "app" || next === "none") && ctx.loginValue === true && ctx.loginWritable) {
    void store.set(CLOUD_USE_MY_GITHUB_LOGIN_KEY, false);
  }
}

/**
 * Persists `cloud.useMyGitHubLogin` and keeps `cloud.githubAuthMode` aligned when writable:
 * - Turning ON from `"unset"`, `"none"`, or `"app"` (with no App installed) switches mode to `"local"`.
 * - Turning ON while `"app"` is connected keeps mode `"app"` (App primary + Mac `gh` fallback).
 * - Turning OFF from `"local"` switches mode to `"app"` (if connected) or `"none"`.
 */
export function syncCloudUseMyGitHubLogin(
  store: Pick<SettingsStore, "set">,
  next: boolean,
  ctx: SyncLoginContext,
): void {
  void store.set(CLOUD_USE_MY_GITHUB_LOGIN_KEY, next);
  if (!ctx.modeWritable) return;
  if (next) {
    const mode = typeof ctx.modeValue === "string" ? ctx.modeValue : "unset";
    if (mode === "unset" || mode === "none" || (mode === "app" && !ctx.hasConnectedApp)) {
      void store.set(CLOUD_GITHUB_AUTH_MODE_KEY, "local");
    }
    return;
  }
  if (ctx.modeValue === "local") {
    void store.set(CLOUD_GITHUB_AUTH_MODE_KEY, ctx.hasConnectedApp ? "app" : "none");
  }
}

/** Synced choice editor for `cloud.githubAuthMode`. */
export function CloudGitHubAuthModeEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const loginState = useRowState(CLOUD_USE_MY_GITHUB_LOGIN_KEY);
  const localBlocked = loginState.managed !== null && loginState.value !== true;
  const loginWritable = loginState.connected && loginState.readable && loginState.managed === null;
  const isEnglish = locale() === "en";
  const selected = typeof value === "string" && value.length > 0 ? value : "unset";
  const choices = row.choices ?? [];

  return (
    <Select
      value={selected}
      disabled={disabled}
      labelId={labelId}
      onChange={(next) =>
        syncCloudGitHubAuthMode(store, next, {
          loginValue: loginState.value,
          loginWritable,
          localBlocked,
        })
      }
    >
      {choices.map((choice) => {
        const label = (isEnglish ? ENGLISH_MODE_LABELS[choice.value] : undefined) ?? text(choice.title);
        return (
          <option key={choice.value} value={choice.value} disabled={choice.value === "local" && localBlocked}>
            {label}
          </option>
        );
      })}
    </Select>
  );
}

/** Synced toggle editor for `cloud.useMyGitHubLogin`. */
export function CloudGitHubLoginEditor({ value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const modeState = useRowState(CLOUD_GITHUB_AUTH_MODE_KEY);
  const hasConnectedApp = useSettingsSelector((state) => (state.accounts?.github?.connections.length ?? 0) > 0);
  const modeWritable = modeState.connected && modeState.readable && modeState.managed === null;

  return (
    <Switch
      checked={value === true}
      disabled={disabled}
      labelId={labelId}
      onToggle={(next) =>
        syncCloudUseMyGitHubLogin(store, next, {
          modeValue: modeState.value,
          modeWritable,
          hasConnectedApp,
        })
      }
    />
  );
}

/**
 * Full-width inline setup bar under `cloud.useMyGitHubLogin` when no signed-in local `gh` CLI
 * account is detected: offers one-click in-place `gh` device sign-in (with terminal fallback on
 * older hosts) right inside Settings > Cloud.
 */
export function CloudGitHubLoginRowBody() {
  const store = useStore();
  const accounts = useSettingsSelector((state) => state.accounts);
  const loginState = useRowState(CLOUD_USE_MY_GITHUB_LOGIN_KEY);
  const signIn = useSettingsSignIn(() => void store.refreshAccounts());

  const githubCliRows = (accounts?.signInAccounts ?? [])
    .flatMap((raw) => parseAccountRow(raw) ?? [])
    .filter((row) => row.family === "github");
  const hasLocalCli = githubCliRows.some((row) => row.signedIn);
  const running = signIn.running?.family === "github" ? signIn.running : null;
  const managedOff = loginState.managed !== null && loginState.value !== true;
  const canOfferCliSignIn =
    !managedOff && Boolean(accounts?.github || Array.isArray(accounts?.signInAccounts)) && !hasLocalCli;

  if (!canOfferCliSignIn && !running) return null;

  const startCliSignIn = () => {
    if (!signIn.inPlace) {
      void store.runHarnesses(terminalSignIn("github", null));
      return;
    }
    signIn.begin("github", null, () => void store.runHarnesses(terminalSignIn("github", null)));
  };

  return (
    <div className="accounts-body" data-cloud-github-cli-setup="">
      {canOfferCliSignIn && !running && (
        <div className="accounts-buttons">
          <Button
            type="button"
            variant="ghost"
            className="button accounts-connect-btn"
            data-cloud-github-action="cli-sign-in"
            onClick={startCliSignIn}
          >
            Sign in with GitHub CLI
          </Button>
        </div>
      )}
      {running && (
        <div data-cloud-github-cli-signin="">
          <DeviceSignInCard family="github" view={running.view} look="inline" {...signIn.card} />
        </div>
      )}
    </div>
  );
}

/** Compact status badge showing the local `gh` CLI login state on the `cloud.useMyGitHubLogin` row. */
export function CloudGitHubLocalBadge() {
  const accounts = useSettingsSelector((state) => state.accounts);
  const loginState = useRowState(CLOUD_USE_MY_GITHUB_LOGIN_KEY);
  const githubCliRows = (accounts?.signInAccounts ?? [])
    .flatMap((raw) => parseAccountRow(raw) ?? [])
    .filter((row) => row.family === "github" && row.signedIn);
  const active = githubCliRows.find((row) => row.default) ?? githubCliRows[0];
  if (active) {
    return (
      <>
        <span className="accounts-badge" data-cloud-github-local-account="">
          {active.name}
        </span>
        {loginState.value === true && (
          <span className="accounts-status" data-status="success" data-cloud-github-local-active="">
            Active
          </span>
        )}
      </>
    );
  }
  if (Array.isArray(accounts?.signInAccounts)) {
    return (
      <span className="accounts-status" data-cloud-github-local-missing="">
        Not signed in
      </span>
    );
  }
  return null;
}

function GitHubIcon() {
  return (
    <span className="accounts-service-icon" aria-hidden="true">
      <ProviderMark family="github" size={20} />
    </span>
  );
}

function ExternalArrow() {
  return (
    <svg className="accounts-ext-arrow" viewBox="0 0 12 12" width="12" height="12" fill="none" aria-hidden="true">
      <path
        d="M3.5 8.5 8.5 3.5M4.5 3.5h4v4"
        stroke="currentColor"
        strokeWidth="1.4"
        strokeLinecap="round"
        strokeLinejoin="round"
      />
    </svg>
  );
}

/**
 * Live cmux GitHub App status & Connect/Configure row inside Settings > Cloud > GitHub.
 * Reuses the host-owned Accounts GitHub App actions (`githubConnect`, `githubReconfigure`, `signIn`).
 */
export function CloudGitHubAppRow() {
  const store = useStore();
  const connected = useSettingsSelector((state) => state.connected);
  const github = useSettingsSelector((state) => state.accounts?.github);
  const modeState = useRowState(CLOUD_GITHUB_AUTH_MODE_KEY);
  const mode = typeof modeState.value === "string" ? modeState.value : "unset";
  const appActive = mode === "app" || mode === "unset";

  if (github && github.connections.length > 0) {
    return (
      <>
        {github.connections.map((connection, index) => {
          const detail = [connection.status, ...connection.permissions].filter(Boolean).join(" · ");
          const showConnect = index === github.connections.length - 1 && github.canConnect;
          return (
            <div
              className="row accounts-row"
              key={connection.id}
              data-row-key={index === 0 ? CLOUD_GITHUB_APP_ROW_KEY : undefined}
              data-cloud-github-app=""
              data-cloud-github-connection={connection.id}
              tabIndex={-1}
            >
              <div className="row-main">
                <GitHubIcon />
                <div className="row-label">
                  <div className="accounts-title-line">
                    <span className="row-title">{connection.account}</span>
                    <span className="accounts-badge">GitHub App</span>
                    <span className="accounts-status" data-status="success" data-cloud-github-app-status="connected">
                      {appActive ? "Active" : "Connected"}
                    </span>
                  </div>
                  {detail && <div className="row-help">{detail}</div>}
                </div>
                <div className="row-control accounts-buttons">
                  {github.reconfigure && connection.canReconfigure && (
                    <Button
                      type="button"
                      className="button"
                      data-cloud-github-action="reconfigure"
                      disabled={github.busy}
                      onClick={() => void store.runAccounts({ action: "githubReconfigure", account: connection.id })}
                    >
                      {github.reconfigure}
                    </Button>
                  )}
                  {showConnect && (
                    <Button
                      type="button"
                      variant="ghost"
                      className="button accounts-connect-btn"
                      data-cloud-github-action="connect"
                      disabled={github.busy}
                      onClick={() => void store.runAccounts({ action: "githubConnect" })}
                    >
                      {github.connect}
                      <ExternalArrow />
                    </Button>
                  )}
                </div>
              </div>
            </div>
          );
        })}
      </>
    );
  }

  if (github?.signIn) {
    return (
      <div className="row accounts-row" data-row-key={CLOUD_GITHUB_APP_ROW_KEY} data-cloud-github-app="" tabIndex={-1}>
        <div className="row-main">
          <GitHubIcon />
          <div className="row-label">
            <div className="accounts-title-line">
              <span className="row-title">cmux GitHub App</span>
              <span className="accounts-status" data-cloud-github-app-status="signed-out">
                Not connected
              </span>
            </div>
            <div className="row-help">{github.detail}</div>
          </div>
          <div className="row-control accounts-buttons">
            <Button
              type="button"
              className="button accounts-primary-btn"
              data-cloud-github-action="sign-in"
              disabled={github.busy}
              onClick={() => void store.runAccounts({ action: "signIn" })}
            >
              {github.signIn}
            </Button>
          </div>
        </div>
      </div>
    );
  }

  const connectLabel = github?.connect ?? "Connect GitHub";
  const detail = github?.detail || "Install or configure repo-scoped GitHub App access for Cloud machines.";
  const canConnect = github ? github.canConnect && !github.busy : connected;

  return (
    <div className="row accounts-row" data-row-key={CLOUD_GITHUB_APP_ROW_KEY} data-cloud-github-app="" tabIndex={-1}>
      <div className="row-main">
        <GitHubIcon />
        <div className="row-label">
          <div className="accounts-title-line">
            <span className="row-title">cmux GitHub App</span>
            <span className="accounts-status" data-cloud-github-app-status="disconnected">
              Not connected
            </span>
          </div>
          <div className="row-help">{detail}</div>
        </div>
        <div className="row-control accounts-buttons">
          <Button
            type="button"
            variant="ghost"
            className="button accounts-connect-btn"
            data-cloud-github-action="connect"
            disabled={!canConnect}
            onClick={() => void store.runAccounts({ action: "githubConnect" })}
          >
            {connectLabel}
            <ExternalArrow />
          </Button>
        </div>
      </div>
    </div>
  );
}
