// Unified GitHub card on Settings > Accounts: combines cmux GitHub App connection,
// connected GitHub App installations, and personal GitHub CLI (`gh`) accounts in one card
// so Settings never renders duplicate GitHub sections or redundant cmux sign-in prompts.
import { useState } from "react";
import { Button } from "../../../ui/Button";
import { DeviceSignInCard, ProviderMark } from "../../shared/signIn/DeviceSignInCard";
import { ACCOUNT_ACTIONS, parseAccountRow, type AccountRowWire } from "../../shared/signIn/accountSignIn";
import type { ActiveSignIn } from "../../shared/signIn/AccountSwitcher";
import { useSignInStrings } from "../../shared/signIn/strings";
import { useSettingsSelector, useStore } from "../context";
import { LOAD_FADE_CLASS, useLoadFade } from "../../../agent-session/shared/loadFade";
import { terminalSignIn, type SettingsSignIn } from "./useSettingsSignIn";
import { t } from "../strings";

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

/** The host owns GitHub App authentication; this card never receives a credential. */
export function GitHubAccountsCard({ signIn }: { signIn: SettingsSignIn }) {
  const accounts = useSettingsSelector((state) => state.accounts);
  const github = accounts?.github;
  const store = useStore();
  const strings = useSignInStrings();
  const [confirming, setConfirming] = useState<string | null>(null);

  const githubCliRows = (accounts?.signInAccounts ?? [])
    .flatMap((raw) => parseAccountRow(raw) ?? [])
    .filter((row) => row.family === "github");

  const hasContent = Boolean(github) || githubCliRows.length > 0;
  const fade = useLoadFade(hasContent);
  if (!hasContent) return null;

  const signedOutOfCmux = Boolean(github?.signIn);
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
      <div className="accounts-sec-head">
        <h3 className="group-title">{github?.title ?? "GitHub"}</h3>
        {github && !signedOutOfCmux && (
          <Button
            type="button"
            variant="ghost"
            size="sm"
            className="accounts-sec-action"
            disabled={github.busy}
            onClick={() => void store.runAccounts({ action: "githubRefresh" })}
          >
            {github.refresh}
          </Button>
        )}
      </div>

      <div className="rows">
        {github && !signedOutOfCmux && github.connections.length === 0 && (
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
                  <svg
                    className="accounts-ext-arrow"
                    viewBox="0 0 12 12"
                    width="12"
                    height="12"
                    fill="none"
                    aria-hidden="true"
                  >
                    <path
                      d="M3.5 8.5 8.5 3.5M4.5 3.5h4v4"
                      stroke="currentColor"
                      strokeWidth="1.4"
                      strokeLinecap="round"
                      strokeLinejoin="round"
                    />
                  </svg>
                </Button>
              </div>
            </div>
          </div>
        )}

        {github?.connections.map((connection) => (
          <div className="row accounts-row" key={connection.id} data-github-connection={connection.id}>
            <div className="row-main">
              <GitHubIcon />
              <div className="row-label">
                <div className="row-title">{connection.account}</div>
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
                        onClick={() => void store.runAccounts({ action: "githubReconfigure", account: connection.id })}
                      >
                        {github.reconfigure}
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
          const meta = [
            row.email && row.email !== row.name ? row.email : null,
            row.plan ?? null,
            row.builtin ? strings.t("signIn.account.cliLogin") : "GitHub CLI",
          ]
            .filter(Boolean)
            .join(" · ");
          return (
            <div className="row accounts-row" key={row.id} data-sign-in-account={row.id}>
              <div className="row-main">
                <GitHubIcon />
                <div className="row-label">
                  <div className="accounts-title-line">
                    <span className="row-title">{row.name}</span>
                    {githubCliRows.length > 1 && row.default && row.signedIn ? (
                      <span className="accounts-badge" data-sign-in-default="">
                        {strings.t("signIn.account.default")}
                      </span>
                    ) : !row.signedIn ? (
                      <span className="accounts-status" data-status="warning">
                        {strings.t("signIn.account.signedOut")}
                      </span>
                    ) : null}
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

        <div className="row accounts-row accounts-row-action" data-sign-in-add="github">
          <div className="row-main">
            <div className="row-label">
              <div className="row-title">GitHub CLI</div>
              <div className="row-help">{cliDetail}</div>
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
      </div>
    </section>
  );
}
