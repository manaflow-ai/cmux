// Settings > Cloud > Use my GitHub login (RFD 0241, Settings states): the toggle's key and the machines
// whose host row carries a `github_login` state (GitHubLoginStatesRow draws them under the toggle).
import type { HostListRow } from "../ops";

export const USE_MY_GITHUB_LOGIN_KEY = "cloud.useMyGitHubLogin";

/** The machines with a GitHub login state, in the host's order. */
export function gitHubLoginMachines(machines: readonly HostListRow[] | undefined): HostListRow[] {
  return (machines ?? []).filter((machine) => machine.github_login);
}
