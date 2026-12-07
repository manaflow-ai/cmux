// Settings > Cloud > Cloud Workspaces: the cmux GitHub App, right under Share GitHub login (cmux#76200). Sharing this
// Mac's gh login is off by default, so the App is how a Cloud machine reaches GitHub: this row says where it stands
// (not connected, or installed on which accounts) and connects it or opens its installation's GitHub page. It is the
// Accounts GitHub card's App part (GitHubAccountsCard.tsx), the same host state (`accounts.github`) and gestures
// (`githubConnect`, `githubReconfigure`): the host owns the connection; this row never receives a credential.
import { useEffect } from "react";
import { Button } from "../../../ui/Button";
import type { GitHubConnectionState } from "../ops";
import { useSettingsSelector, useStore } from "../context";
import type { SettingsState } from "../store";
import { ActionRow } from "./ActionRow";

/** The row this one is drawn under. */
export const SHARE_GITHUB_LOGIN_KEY = "cloud.useMyGitHubLogin";

const githubOf = (state: SettingsState) => state.accounts?.github;

/** What the row says and offers, from the host's GitHub state. */
export type CloudGitHubAppView =
  | { kind: "signedOut"; help: string; button: string }
  | { kind: "notConnected"; help: string; button: string; enabled: boolean }
  | { kind: "installed"; help: string; reconfigure?: { label: string; account: string } };

function cloudGitHubAppView(github: GitHubConnectionState): CloudGitHubAppView {
  if (github.signIn) return { kind: "signedOut", help: github.detail, button: github.signIn };
  if (github.connections.length === 0)
    return { kind: "notConnected", help: github.detail, button: github.connect, enabled: github.canConnect };
  const help = github.connections
    .map((connection) => [connection.account, connection.status].filter(Boolean).join(" · "))
    .join(", ");
  const configurable = github.connections.find((connection) => connection.canReconfigure);
  return {
    kind: "installed",
    help,
    ...(github.reconfigure && configurable
      ? { reconfigure: { label: github.reconfigure, account: configurable.id } }
      : {}),
  };
}

export function CloudGitHubAppRow() {
  const store = useStore();
  const github = useSettingsSelector(githubOf);
  // The host reads the App's installations only on a GitHub refresh (Accounts runs one as it opens): the Cloud page may
  // open first, so it asks for one as it mounts, which reads the Accounts state again after it (no poll; the host
  // pushes later changes, an install's finish among them).
  useEffect(() => {
    void store.runAccounts({ action: "githubRefresh" });
  }, [store]);
  // An older host draws no GitHub state: no row.
  if (!github) return null;
  const view = cloudGitHubAppView(github);
  return (
    <div data-cloud-github-app={view.kind} aria-busy={github.busy || undefined} style={{ display: "contents" }}>
      <ActionRow title="GitHub App" help={view.help}>
        {view.kind === "signedOut" ? (
          <Button
            type="button"
            className="button"
            data-github-action="sign-in"
            disabled={github.busy}
            onClick={() => void store.runAccounts({ action: "cmux.signIn" })}
          >
            {view.button}
          </Button>
        ) : view.kind === "notConnected" ? (
          <Button
            type="button"
            className="button"
            data-github-action="connect"
            disabled={!view.enabled || github.busy}
            onClick={() => void store.runAccounts({ action: "githubConnect" })}
          >
            {view.button}
          </Button>
        ) : view.reconfigure ? (
          <Button
            type="button"
            className="button"
            data-github-action="reconfigure"
            disabled={github.busy}
            onClick={() => void store.runAccounts({ action: "githubReconfigure", account: view.reconfigure!.account })}
          >
            {view.reconfigure.label}
          </Button>
        ) : null}
      </ActionRow>
    </div>
  );
}
