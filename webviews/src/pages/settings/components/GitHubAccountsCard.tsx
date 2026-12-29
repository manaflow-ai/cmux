// Settings > Accounts' GitHub card: one list, one row per GitHub identity. A row says what the account
// grants (gh and git on this Mac through the GitHub CLI, the cmux GitHub App and its repositories), marks
// the one default, and has one primary action; the rest sit in its More menu. Adding an account is one
// Add GitHub Account… menu: sign in with the GitHub CLI, or install the cmux GitHub App.
//
// The host joins the App's installations and gh's logins by identity (`github.identities`,
// GitHubConnections+Identities.swift); this card draws that list as it comes. An older host sends the two
// lists apart: they are drawn one row per entry, as that host listed them.
import { Fragment, useState, type ReactNode } from "react";
import { Button } from "../../../ui/Button";
import { Menu, MenuButton, MenuItem, MenuPopup, MenuSeparator } from "../../../ui/Menu";
import { DeviceSignInCard, ProviderMark } from "../../shared/signIn/DeviceSignInCard";
import { ACCOUNT_ACTIONS, parseAccountRow } from "../../shared/signIn/accountSignIn";
import { useSignInStrings } from "../../shared/signIn/strings";
import { deepEqual, useRowState, useSettingsRouter, useSettingsSelector, useStore } from "../context";
import { Icon } from "../icons";
import type { GitHubConnectionState, GitHubIdentity } from "../ops";
import { LOAD_FADE_CLASS, useLoadFade } from "../../../agent-session/shared/loadFade";
import { CLOUD_GITHUB_AUTH_MODE_KEY, CLOUD_USE_MY_GITHUB_LOGIN_KEY } from "./cloudGitHubSync";
import { terminalSignIn, type SettingsSignIn } from "./useSettingsSignIn";
import { dedupeGitHubConnections, githubIdentities } from "./githubIdentities";
import { shouldShowGitHubSignIn } from "./githubSignInShown";
import { t } from "../strings";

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
/** `hideCli` (Settings > Cloud): only the GitHub App side of each identity, with no GitHub CLI actions.
 * `footer`: a row the host page adds under the list. */
export function GitHubAccountsCard({
  signIn,
  hideCli = false,
  footer,
}: {
  signIn: SettingsSignIn;
  hideCli?: boolean;
  footer?: ReactNode;
}) {
  const { github, signInAccounts } = useSettingsSelector(
    (state) => ({
      github: state.accounts?.github,
      signInAccounts: hideCli ? undefined : state.accounts?.signInAccounts,
    }),
    deepEqual,
  );
  const store = useStore();
  const router = useSettingsRouter();
  const strings = useSignInStrings();
  const [confirming, setConfirming] = useState<string | null>(null);
  const authModeState = useRowState(CLOUD_GITHUB_AUTH_MODE_KEY);
  const useLoginState = useRowState(CLOUD_USE_MY_GITHUB_LOGIN_KEY);

  const cliRows: ReturnType<typeof parseAccountRow> extends infer R ? NonNullable<R>[] : never = [];
  if (!hideCli && signInAccounts) {
    for (let i = 0; i < signInAccounts.length; i += 1) {
      const parsed = parseAccountRow(signInAccounts[i]);
      if (parsed && parsed.family === "github") cliRows.push(parsed);
    }
  }
  // One row per App installation even when the backend reports it twice (older hosts send the raw list).
  const deduped = github ? { ...github, connections: dedupeGitHubConnections(github.connections) } : github;
  const joined = githubIdentities(deduped, cliRows);
  let identities: typeof joined;
  if (hideCli) {
    identities = [];
    for (let i = 0; i < joined.length; i += 1) {
      const identity = joined[i]!;
      if (identity.app) identities.push({ ...identity, cli: null, default: false });
    }
  } else {
    identities = joined;
  }

  const hasContent = Boolean(github) || identities.length > 0 || Boolean(footer);
  const fade = useLoadFade(hasContent);
  if (!hasContent) return null;

  const signedOutOfCmux = Boolean(github?.signIn);
  const running = signIn.running;
  const showNewSignIn = shouldShowGitHubSignIn(running, cliRows);
  const canInstallApp = Boolean(github && !signedOutOfCmux && github.canConnect);
  const startCliSignIn = (account: string | null) => {
    if (!signIn.inPlace) {
      void store.runHarnesses(terminalSignIn("github", account));
      return;
    }
    signIn.begin("github", account, () => void store.runHarnesses(terminalSignIn("github", account)));
  };
  const installApp = () => void store.runAccounts({ action: "githubConnect" });
  const appConnected = (deduped?.connections.length ?? 0) > 0;
  const activeCli = cliRows.find((row) => row.default && row.signedIn) ?? cliRows.find((row) => row.signedIn);
  const mode = typeof authModeState.value === "string" ? authModeState.value : "unset";
  const useMyLogin = useLoginState.value === true;
  const cloudSummary = cloudGitHubSummary({ mode, useMyLogin, appConnected, cliAccount: activeCli?.name });

  return (
    <section
      className={fade ? `group ${LOAD_FADE_CLASS}` : "group"}
      data-card="github-connection"
      aria-busy={github?.busy || undefined}
    >
      <h3 className="group-title">{github?.title ?? "GitHub"}</h3>

      <div className="rows">
        {identities.map((identity) => {
          const { cli, app } = identity;
          const signingThisRow = Boolean(cli) && running?.family === "github" && running.account === cli?.id;
          const waits = (cli && signIn.busy === cli.id) || signingThisRow || Boolean(github?.busy);
          const grants = [
            cli ? (cli.signedIn ? t("settingsPage.github.grant.cli") : null) : null,
            cli?.signedIn && useMyLogin && cli.id === activeCli?.id ? "Cloud proxy" : null,
            app ? t("settingsPage.github.grant.app", app.status) : null,
            ...(app?.permissions ?? []),
          ].filter(Boolean);
          const primary =
            cli && !cli.signedIn
              ? { id: "signIn", title: strings.t("signIn.account.signIn"), run: () => startCliSignIn(cli.id) }
              : cli && !identity.default && identities.length > 1
                ? {
                    id: "use",
                    title: strings.t("signIn.account.use"),
                    run: () => signIn.gesture(ACCOUNT_ACTIONS.switch, cli),
                  }
                : null;
          const more = [
            cli?.signedIn && {
              id: "signOut",
              title: strings.t("signIn.account.signOut"),
              run: () => signIn.gesture(ACCOUNT_ACTIONS.signOut, cli),
            },
            cli &&
              !cli.builtin && {
                id: "remove",
                title: strings.t("signIn.account.remove"),
                run: () => signIn.gesture(ACCOUNT_ACTIONS.remove, cli),
              },
            !app &&
              cli &&
              canInstallApp && { id: "installApp", title: t("settingsPage.github.add.app"), run: installApp },
            app &&
              github?.reconfigure &&
              app.canReconfigure && {
                id: "reconfigure",
                title: github.reconfigure,
                run: () => void store.runAccounts({ action: "githubReconfigure", account: app.id }),
              },
            app &&
              app.canDisconnect &&
              github && { id: "disconnect", title: github.disconnect, run: () => setConfirming(app.id), danger: true },
          ].filter((item): item is { id: string; title: string; run: () => void; danger?: boolean } => Boolean(item));
          const confirmingThis = Boolean(app && confirming === app.id);
          return (
            <div
              className="row accounts-row"
              key={identity.id}
              data-github-identity={identity.id}
              data-sign-in-account={cli?.id}
              data-github-connection={app?.id}
            >
              <div className="row-main">
                <GitHubIcon />
                <div className="row-label">
                  <div className="accounts-title-line">
                    <span className="row-title">{identity.login}</span>
                    {identities.length > 1 && identity.default ? (
                      <span className="accounts-badge" data-sign-in-default="">
                        {strings.t("signIn.account.default")}
                      </span>
                    ) : cli && !cli.signedIn ? (
                      <span className="accounts-status" data-status="warning">
                        {strings.t("signIn.account.signedOut")}
                      </span>
                    ) : null}
                  </div>
                  {grants.length > 0 && (
                    <div className="row-help" data-github-grants="">
                      {grants.join(" · ")}
                    </div>
                  )}
                  {confirmingThis && github && <output className="row-help">{github.confirm}</output>}
                </div>
                <div className="row-control accounts-buttons">
                  {confirmingThis && app && github ? (
                    <>
                      <Button
                        danger
                        type="button"
                        className="button danger"
                        data-github-action="confirm-disconnect"
                        disabled={github.busy}
                        onClick={() => {
                          setConfirming(null);
                          void store.runAccounts({ action: "githubDisconnect", account: app.id });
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
                      {primary && (
                        <Button
                          type="button"
                          className="button"
                          disabled={waits}
                          data-sign-in-row-action={primary.id}
                          onClick={primary.run}
                        >
                          {primary.title}
                        </Button>
                      )}
                      {more.length > 0 && (
                        <Menu>
                          <MenuButton
                            className="ui-btn accounts-more"
                            variant="ghost"
                            size="sm"
                            aria-haspopup="menu"
                            label={t("settingsPage.github.more", identity.login)}
                            data-menu={`github-${identity.id}`}
                            aria-disabled={waits || undefined}
                          >
                            <Icon name="ellipsis" />
                          </MenuButton>
                          <MenuPopup align="end">
                            {more.map((item, index) => (
                              <Fragment key={item.id}>
                                {item.danger && index > 0 && <MenuSeparator />}
                                <MenuItem
                                  data-value={item.id}
                                  disabled={Boolean(waits)}
                                  destructive={item.danger}
                                  onSelect={item.run}
                                >
                                  {item.title}
                                </MenuItem>
                              </Fragment>
                            ))}
                          </MenuPopup>
                        </Menu>
                      )}
                    </>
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

        {hideCli ? (
          github &&
          (signedOutOfCmux || canInstallApp) && (
            <div className="row accounts-row accounts-row-action" data-github-app="">
              <div className="row-main">
                <div className="row-label">
                  {identities.length === 0 && <div className="row-title">GitHub App</div>}
                  <div className="row-help">{github.detail}</div>
                </div>
                <div className="row-control accounts-buttons">
                  {signedOutOfCmux ? (
                    <Button
                      type="button"
                      className="button accounts-primary-btn"
                      data-github-action="sign-in"
                      disabled={github.busy}
                      onClick={() => void store.runAccounts({ action: "signIn" })}
                    >
                      {github.signIn}
                    </Button>
                  ) : (
                    <Button
                      type="button"
                      variant="ghost"
                      className="button accounts-connect-btn"
                      data-github-action="connect"
                      disabled={github.busy}
                      onClick={installApp}
                    >
                      {github.connect}
                      <ExternalArrow />
                    </Button>
                  )}
                </div>
              </div>
            </div>
          )
        ) : (
          <>
            <div className="row accounts-row accounts-row-action" data-sign-in-add="github">
              <div className="row-main">
                <div className="row-label">
                  {identities.length === 0 && (
                    <div className="row-title" data-github-empty="">
                      {t("settingsPage.github.empty")}
                    </div>
                  )}
                  <div className="row-help">
                    {signedOutOfCmux && github ? github.detail : t("settingsPage.github.add.detail")}
                  </div>
                </div>
                <div className="row-control accounts-buttons">
                  <Menu>
                    <MenuButton
                      className="ui-btn button accounts-connect-btn"
                      variant="ghost"
                      aria-haspopup="menu"
                      data-menu="github-add"
                      disabled={Boolean(signIn.running)}
                    >
                      {t("settingsPage.github.add")}
                    </MenuButton>
                    <MenuPopup align="end">
                      <MenuItem
                        data-value="cli"
                        subtitle={t("settingsPage.github.add.cliDetail")}
                        onSelect={() => startCliSignIn(null)}
                      >
                        {t("settingsPage.github.add.cli")}
                      </MenuItem>
                      {github && (
                        <MenuItem
                          data-value="app"
                          disabled={!canInstallApp}
                          subtitle={signedOutOfCmux ? github.detail : t("settingsPage.github.add.appDetail")}
                          onSelect={installApp}
                        >
                          {t("settingsPage.github.add.app")}
                        </MenuItem>
                      )}
                    </MenuPopup>
                  </Menu>
                </div>
              </div>
              {showNewSignIn && running && (
                <div className="accounts-body accounts-body-flush">
                  <DeviceSignInCard family="github" view={running.view} look="inline" {...signIn.card} />
                </div>
              )}
            </div>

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
          </>
        )}
        {footer}
      </div>
    </section>
  );
}
