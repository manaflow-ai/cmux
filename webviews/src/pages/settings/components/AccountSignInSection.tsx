// Settings > Accounts' in-place sign-in (logins done right). Leo, 2026-11-22: "we likewise want gh
// auth or device stuff to be much more convienient ui/ux wise ... WE ABSOLUELY MUST ERR ON THE SIDE
// OF BEING NOT ANNOYING". One click on Add account or Sign in starts the daemon's sign-in through
// the host (`cmux.settings.accounts.run`, shared/signIn ACCOUNT_ACTIONS); the host opens the
// provider's page in the app's browser pane, the code goes on the clipboard and shows in the row,
// and the row turns into the signed-in account by itself. Drawn only when the host lists the
// accounts (`accounts.signInAccounts`); an older host keeps the terminal sign-in (Agents >
// Harnesses), and a host that answers a start without a sign-in gets the same terminal gesture
// (GitHub's too: `gh auth login` in a terminal tab). The controller is useSettingsSignIn.ts over
// shared/signIn/useAccountSignIn.ts, the same one onboarding runs.
import { useEffect } from "react";
import { deepEqual, useSettingsSelector, useStore } from "../context";
import { rememberAccountEmails } from "../../shared/accountLabels";
import { ACCOUNT_ACTIONS, parseAccountRow, type AccountFamily } from "../../shared/signIn/accountSignIn";
import { AccountSwitcher } from "../../shared/signIn/AccountSwitcher";
import { terminalSignIn, type SettingsSignIn } from "./useSettingsSignIn";

export function AccountSignInSection({ signIn }: { signIn: SettingsSignIn }) {
  const store = useStore();
  const { listed, hasGithub } = useSettingsSelector(
    (state) => ({
      listed: state.accounts?.signInAccounts,
      hasGithub: Boolean(state.accounts?.github),
    }),
    deepEqual,
  );
  const start = (family: AccountFamily, account: string | null) =>
    signIn.begin(family, account, () => void store.runHarnesses(terminalSignIn(family, account)));

  const accounts: NonNullable<ReturnType<typeof parseAccountRow>>[] = [];
  if (Array.isArray(listed)) {
    for (let i = 0; i < listed.length; i += 1) {
      const parsed = parseAccountRow(listed[i]);
      if (parsed) accounts.push(parsed);
    }
  }
  useEffect(() => {
    const discovered: Record<string, string> = {};
    let hasDiscovered = false;
    for (let i = 0; i < accounts.length; i += 1) {
      const account = accounts[i]!;
      if (account.email) {
        discovered[account.id] = account.email;
        hasDiscovered = true;
      }
    }
    if (hasDiscovered) rememberAccountEmails(discovered);
  }, [listed]);
  if (!Array.isArray(listed)) return null;
  return (
    <div className="accounts-sign-in" data-card="account-sign-in">
      <AccountSwitcher
        accounts={accounts}
        signIn={signIn.running}
        busy={signIn.busy}
        look="inline"
        hideAddFamilies={hasGithub ? ["github"] : undefined}
        onAdd={(family) => start(family, null)}
        onSignIn={(account) => start(account.family, account.id)}
        onUse={(account) => signIn.gesture(ACCOUNT_ACTIONS.switch, account)}
        onSignOut={(account) => signIn.gesture(ACCOUNT_ACTIONS.signOut, account)}
        onRemove={(account) => signIn.gesture(ACCOUNT_ACTIONS.remove, account)}
        card={signIn.card}
      />
    </div>
  );
}
