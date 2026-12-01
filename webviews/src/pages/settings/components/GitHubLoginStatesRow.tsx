// Settings > Cloud > Use my GitHub login (RFD 0241, Settings states): under the toggle, each machine's
// GitHub login as the last sync answered (`github_login` on the host's machine rows: the bundled cmux's
// reconciler decides the state, its label and the one next step). Only the flagged sync
// (`CMUX_GITHUB_LOGIN_SYNC=1`) answers with a state, so without it no row has one and this draws nothing.
import { useSettingsState } from "../context";
import type { HostListRow } from "../ops";
import { t } from "../strings";

export const USE_MY_GITHUB_LOGIN_KEY = "cloud.useMyGitHubLogin";

/** The machines with a GitHub login state, in the host's order. */
export function gitHubLoginMachines(machines: readonly HostListRow[] | undefined): HostListRow[] {
  return (machines ?? []).filter((machine) => machine.github_login);
}

export function GitHubLoginStatesRow() {
  const machines = gitHubLoginMachines(useSettingsState().host?.machines);
  if (machines.length === 0) return null;
  return (
    <div className="row" tabIndex={-1} data-github-login-states="">
      <div className="row-main">
        <div className="row-label">
          <div className="row-title">{t("settingsPage.cloud.githubLoginStates.title")}</div>
          {machines.map((machine) => {
            const login = machine.github_login!;
            return (
              <div
                className="row-help"
                key={machine.id}
                data-github-login-machine={machine.id}
                data-state={login.state}
              >
                {machine.title}: {login.label}
                {login.next_step ? `. ${login.next_step}` : ""}
              </div>
            );
          })}
        </div>
      </div>
    </div>
  );
}
