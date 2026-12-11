// Unified GitHub card on Settings > Accounts: combines cmux GitHub App connection,
// connected GitHub App installations, personal GitHub CLI (`gh`) accounts, and the active
// Cloud GitHub auth method summary so Settings clearly shows which auth methods are connected.
import { useState, type ReactNode } from "react";
import { useReleaseFlag } from "../../../experiments/releaseFlags";
import { Button } from "../../../ui/Button";
import { DeviceSignInCard, ProviderMark } from "../../shared/signIn/DeviceSignInCard";
import { ACCOUNT_ACTIONS, parseAccountRow, type AccountRowWire } from "../../shared/signIn/accountSignIn";
import type { ActiveSignIn } from "../../shared/signIn/AccountSwitcher";
import { useSignInStrings } from "../../shared/signIn/strings";
import { useRowState, useSettingsRouter, useSettingsSelector, useStore } from "../context";
import { LOAD_FADE_CLASS, useLoadFade } from "../../../agent-session/shared/loadFade";
import { CLOUD_GITHUB_AUTH_MODE_KEY, CLOUD_USE_MY_GITHUB_LOGIN_KEY } from "./CloudGitHubRows";
import { terminalSignIn, type SettingsSignIn } from "./useSettingsSignIn";
import type { GitHubConnectionState } from "../ops";
import { t } from "../strings";

type GitHubConnectionRow = GitHubConnectionState["connections"][number];

/**
 * Collapses duplicate GitHub App rows referencing the same installation (`accountKey`, or identical
 * active rows on older hosts without `accountKey`), preferring an active/owned/newer entry.
 */
export function dedupeGitHubConnections(connections: readonly GitHubConnectionRow[]): GitHubConnectionRow[] {
  const result: GitHubConnectionRow[] = [];
  const indexByKey = new Map<string, number>();
  for (const row of connections) {
    const rawKey = row.accountKey?.trim().toLowerCase();
    const key = rawKey
      ? `key:${rawKey}`
      : row.canReconfigure
        ? `active:${row.account.trim().toLowerCase()}|${row.status}|${row.canDisconnect ? "1" : "0"}|${[...row.permissions].sort().join(",")}`
        : null;
    if (!key) {
      result.push(row);
      continue;
    }
    const existingIndex = indexByKey.get(key);
    if (existingIndex === undefined) {
      indexByKey.set(key, result.length);
      result.push(row);
      continue;
    }
    const existing = result[existingIndex]!;
    if (Boolean(row.canReconfigure) !== Boolean(existing.canReconfigure)) {
      if (row.canReconfigure) result[existingIndex] = row;
      continue;
    }
    if (row.canDisconnect !== existing.canDisconnect) {
      if (row.canDisconnect) result[existingIndex] = row;
      continue;
    }
    result[existingIndex] = row;
  }
  return result;
}

export function shouldShowGitHubSignIn(running: ActiveSignIn | null, rows: readonly AccountRowWire[]): boolean {
  return running?.family === "github" && (running.account === null || !rows.some((row) => row.id === running.account));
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

function cloudGitHubSummary({
  mode,
  useMyLogin,
  appConnected,
  cliAccount,
}: {
  mode: string;
  useMyLogin: boolean;
  appConnected: boolean;
  cliAccount: string | undefined;
}): { badge: string; detail: string; active: boolean } {
  if (mode === "none") {
    return { badge: "Off", detail: "Public repos only on Cloud machines.", active: false };
  }
  if (mode === "local" || (!appConnected && useMyLogin)) {
    return {
      badge: "Mac gh proxy",
      detail: cliAccount
        ? `Cloud proxies repos via this Mac's gh login (${cliAccount}).`
        : "Cloud uses this Mac's gh login once signed in above.",
      active: Boolean(cliAccount),
    };
  }
  if (appConnected) {
    return {
      badge: useMyLogin ? "App + Mac gh" : "GitHub App",
      detail: useMyLogin
        ? "Cloud uses the cmux GitHub App with Mac gh proxy fallback."
        : "Cloud uses the repo-scoped cmux GitHub App.",
      active: true,
    };
  }
  if (mode === "app") {
    return {
      badge: "GitHub App",
      detail: "Connect the cmux GitHub App above for private Cloud repos.",
      active: false,
    };
  }
  return {
    badge: "Not set",
    detail: "Choose GitHub App or Mac gh proxy in Settings > Cloud.",
    active: false,
  };
}

/** The host owns GitHub App authentication; this card never receives a credential. */
export function GitHubAccountsCard({
  signIn,
  hideCli = false,
  footer,
}: {
  signIn: SettingsSignIn;
  hideCli?: boolean;
  footer?: ReactNode;
}) {
  const cloudOn = useReleaseFlag("cloudRelease");
  const accounts = useSettingsSelector((state) => state.accounts);
  const github = accounts?.github;
  const store = useStore();
  const router = useSettingsRouter();
  const strings = useSignInStrings();
  const [confirming, setConfirming] = useState<string | null>(null);
  const authModeState = useRowState(CLOUD_GITHUB_AUTH_MODE_KEY);
  const useLoginState = useRowState(CLOUD_USE_MY_GITHUB_LOGIN_KEY);

  const githubCliRows = hideCli
    ? []
    : (accounts?.signInAccounts ?? [])
        .flatMap((raw) => parseAccountRow(raw) ?? [])
        .filter((row) => row.family === "github");

  const hasContent = Boolean(github) || githubCliRows.length > 0 || Boolean(footer);
  const fade = useLoadFade(hasContent);
  if (!hasContent) return null;

  const signedOutOfCmux = Boolean(github?.signIn);
  const appConnections = github ? dedupeGitHubConnections(github.connections) : [];
  const appConnected = appConnections.length > 0;
  const activeCliRow =
    githubCliRows.find((row) => row.default && row.signedIn) ?? githubCliRows.find((row) => row.signedIn);
  const mode = typeof authModeState.value === "string" ? authModeState.value : "unset";
  const useMyLogin = useLoginState.value === true;
  const cloudSummary = cloudGitHubSummary({
    mode,
    useMyLogin,
    appConnected,
    cliAccount: activeCliRow?.name,
  });

  const cliLabel = github?.cliSignIn ?? t("github.cliSignIn");
  const cliDetail = github?.cliSignInDetail ?? t("github.cliSignInDetail");
  const running = signIn.running;
  const showNewSignIn = shouldShowGitHubSignIn(running, githubCliRows);
  const startCliSignIn = (account: string | null) => {
    if (!signIn.inPlace) {
      void store.runHarnesses(terminalSignIn("github", account));
      return;
    }
    signIn.begin("github", account, () => void store.runHarnesses(terminalSignIn("github", account)));
  };

  return (
    <section
      className={fade ? `group ${LOAD_FADE_CLASS}` : "group"}
      data-card="github-connection"
      aria-busy={github?.busy || undefined}
    >
      <h3 className="group-title">{github?.title ?? "GitHub"}</h3>

      <div className="rows">
        {github && signedOutOfCmux && hideCli && (
          <div className="row accounts-row" data-github-app="">
            <div className="row-main">
              <GitHubIcon />
              <div className="row-label">
                <div className="row-title">GitHub App</div>
                <div className="row-help">{github.detail}</div>
              </div>
              <div className="row-control accounts-buttons">
                <Button
                  type="button"
                  className="button accounts-primary-btn"
                  data-github-action="sign-in"
                  disabled={github.busy}
                  onClick={() => void store.runAccounts({ action: "signIn" })}
                >
                  {github.signIn}
                </Button>
              </div>
            </div>
          </div>
        )}

        {github && !signedOutOfCmux && appConnections.length === 0 && (
          <div className="row accounts-row" data-github-app="">
            <div className="row-main">
              <GitHubIcon />
              <div className="row-label">
                <div className="row-title">GitHub App</div>
                <div className="row-help">{github.detail}</div>
              </div>
              <div className="row-control accounts-buttons">
                <Button
                  type="button"
                  variant="ghost"
                  className="button accounts-connect-btn"
                  data-github-action="connect"
                  disabled={!github.canConnect}
                  onClick={() => void store.runAccounts({ action: "githubConnect" })}
                >
                  {github.connect}
                  <ExternalArrow />
                </Button>
              </div>
            </div>
          </div>
        )}

        {github &&
          appConnections.map((connection, index) => (
            <div className="row accounts-row" key={connection.id} data-github-connection={connection.id}>
              <div className="row-main">
                <GitHubIcon />
                <div className="row-label">
                  <div className="accounts-title-line">
                    <span className="row-title">{connection.account}</span>
                    <span className="accounts-badge" data-github-method="app">
                      GitHub App
                    </span>
                  </div>
                  <div className="row-help">
                    {[connection.status, ...connection.permissions].filter(Boolean).join(" · ")}
                  </div>
                  {confirming === connection.id && <output className="row-help">{github.confirm}</output>}
                </div>
                <div className="row-control accounts-buttons">
                  {confirming === connection.id ? (
                    <>
                      <Button
                        danger
                        type="button"
                        className="button danger"
                        disabled={github.busy}
                        onClick={() => {
                          setConfirming(null);
                          void store.runAccounts({
                            action: "githubDisconnect",
                            account: connection.id,
                          });
                        }}
                      >
                        {github.disconnect}
                      </Button>
                      <Button type="button" className="button" onClick={() => setConfirming(null)}>
                        {github.cancel}
                      </Button>
                    </>
                  ) : (
                    <>
                      {github.reconfigure && connection.canReconfigure && (
                        <Button
                          type="button"
                          className="button"
                          data-github-action="reconfigure"
                          disabled={github.busy}
                          onClick={() =>
                            void store.runAccounts({ action: "githubReconfigure", account: connection.id })
                          }
                        >
                          {github.reconfigure}
                        </Button>
                      )}
                      {index === appConnections.length - 1 && github.canConnect && (
                        <Button
                          type="button"
                          variant="ghost"
                          className="button accounts-connect-btn"
                          data-github-action="connect"
                          disabled={github.busy}
                          onClick={() => void store.runAccounts({ action: "githubConnect" })}
                        >
                          {github.connect}
                          <ExternalArrow />
                        </Button>
                      )}
                      <Button
                        danger
                        variant="ghost"
                        type="button"
                        className="button accounts-ghost-danger"
                        data-github-action="disconnect"
                        disabled={github.busy || !connection.canDisconnect}
                        onClick={() => setConfirming(connection.id)}
                      >
                        {github.disconnect}
                      </Button>
                    </>
                  )}
                </div>
              </div>
            </div>
          ))}

        {githubCliRows.map((row) => {
          const signingThisRow = running?.family === "github" && running.account === row.id;
          const waits = signIn.busy === row.id || signingThisRow;
          const meta = [row.email && row.email !== row.name ? row.email : null, row.plan ?? null]
            .filter(Boolean)
            .join(" · ");
          return (
            <div className="row accounts-row" key={row.id} data-sign-in-account={row.id}>
              <div className="row-main">
                <GitHubIcon />
                <div className="row-label">
                  <div className="accounts-title-line">
                    <span className="row-title">{row.name}</span>
                    <span className="accounts-badge" data-github-method="cli">
                      GitHub CLI
                    </span>
                    {!row.signedIn ? (
                      <span className="accounts-status" data-status="warning">
                        {strings.t("signIn.account.signedOut")}
                      </span>
                    ) : useMyLogin ? (
                      <span className="accounts-status" data-status="success">
                        Cloud proxy
                      </span>
                    ) : null}
                    {githubCliRows.length > 1 && row.default && row.signedIn && (
                      <span className="accounts-badge" data-sign-in-default="">
                        {strings.t("signIn.account.default")}
                      </span>
                    )}
                  </div>
                  {meta && <div className="row-help">{meta}</div>}
                </div>
                <div className="row-control accounts-buttons">
                  {row.signedIn && !row.default && (
                    <Button
                      type="button"
                      className="button"
                      disabled={waits}
                      data-sign-in-row-action="use"
                      onClick={() => signIn.gesture(ACCOUNT_ACTIONS.switch, row)}
                    >
                      {strings.t("signIn.account.use")}
                    </Button>
                  )}
                  {row.signedIn ? (
                    <Button
                      type="button"
                      variant="ghost"
                      className="button accounts-ghost-btn"
                      disabled={waits}
                      data-sign-in-row-action="signOut"
                      onClick={() => signIn.gesture(ACCOUNT_ACTIONS.signOut, row)}
                    >
                      {strings.t("signIn.account.signOut")}
                    </Button>
                  ) : (
                    <Button
                      type="button"
                      className="button"
                      disabled={waits}
                      data-sign-in-row-action="signIn"
                      onClick={() => startCliSignIn(row.id)}
                    >
                      {strings.t("signIn.account.signIn")}
                    </Button>
                  )}
                  {!row.builtin && (
                    <Button
                      type="button"
                      danger
                      variant="ghost"
                      className="button accounts-ghost-danger"
                      disabled={waits}
                      data-sign-in-row-action="remove"
                      onClick={() => signIn.gesture(ACCOUNT_ACTIONS.remove, row)}
                    >
                      {strings.t("signIn.account.remove")}
                    </Button>
                  )}
                </div>
              </div>
              {signingThisRow && running && (
                <div className="accounts-body accounts-body-flush">
                  <DeviceSignInCard family="github" view={running.view} look="inline" {...signIn.card} />
                </div>
              )}
            </div>
          );
        })}

        {!hideCli && (
          <>
            <div className="row accounts-row accounts-row-action" data-sign-in-add="github">
              <div className="row-main">
                <div className="row-label">
                  {githubCliRows.length > 0 ? (
                    <div className="row-help">Add another GitHub CLI account</div>
                  ) : (
                    <>
                      <div className="row-title">GitHub CLI</div>
                      <div className="row-help">{cliDetail}</div>
                    </>
                  )}
                </div>
                <div className="row-control accounts-buttons">
                  <Button
                    type="button"
                    variant="ghost"
                    className="button accounts-connect-btn"
                    data-github-action="cli-sign-in"
                    data-sign-in-row-action="add"
                    disabled={Boolean(signIn.running)}
                    onClick={() => startCliSignIn(null)}
                  >
                    {cliLabel}
                  </Button>
                </div>
              </div>
              {showNewSignIn && running && (
                <div className="accounts-body accounts-body-flush">
                  <DeviceSignInCard family="github" view={running.view} look="inline" {...signIn.card} />
                </div>
              )}
            </div>

            {cloudOn && (
              <div className="row accounts-row accounts-row-action" data-github-cloud-summary="">
                <div className="row-main">
                  <div className="row-label">
                    <div className="accounts-title-line">
                      <span className="row-title">Cloud</span>
                      <span
                        className="accounts-status"
                        data-status={cloudSummary.active ? "success" : undefined}
                        data-github-cloud-mode={mode}
                      >
                        {cloudSummary.badge}
                      </span>
                    </div>
                    <div className="row-help">{cloudSummary.detail}</div>
                  </div>
                  <div className="row-control accounts-buttons">
                    <Button
                      type="button"
                      variant="ghost"
                      className="button accounts-connect-btn"
                      data-github-action="cloud-settings"
                      onClick={() => void router.history.push(`/settings/cloud?focus=${CLOUD_USE_MY_GITHUB_LOGIN_KEY}`)}
                    >
                      Cloud settings
                    </Button>
                  </div>
                </div>
              </div>
            )}
          </>
        )}
        {footer}
      </div>
    </section>
  );
}
