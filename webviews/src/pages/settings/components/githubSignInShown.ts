// Whether Settings > Accounts' GitHub card shows a new `gh` sign-in (GitHubAccountsCard.tsx), in a plain module so the
// component file exports only components and keeps Fast Refresh.
import type { AccountRowWire } from "../../shared/signIn/accountSignIn";
import type { ActiveSignIn } from "../../shared/signIn/AccountSwitcher";

export function shouldShowGitHubSignIn(running: ActiveSignIn | null, rows: readonly AccountRowWire[]): boolean {
  return running?.family === "github" && (running.account === null || !rows.some((row) => row.id === running.account));
}
