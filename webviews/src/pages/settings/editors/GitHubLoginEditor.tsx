import { useEffect, useState } from "react";
import { useStore } from "../context";
import type { GitHubLoginStatus, GitHubLoginSyncState } from "../ops";
import { t } from "../strings";
import { Switch } from "./ToggleEditor";
import type { EditorProps } from "./types";

export const GITHUB_LOGIN_KEY = "cloud.useMyGitHubLogin";

/** Each state's sentence (cmux#69162, RFD 0241's state table). */
export const GITHUB_LOGIN_STATE_KEYS: Record<GitHubLoginSyncState, string> = {
  off: "settingsPage.cloud.githubLogin.off",
  forgotten: "settingsPage.cloud.githubLogin.forgotten",
  forgetting: "settingsPage.cloud.githubLogin.forgetting",
  policy_off: "settingsPage.cloud.githubLogin.policyOff",
  ready: "settingsPage.cloud.githubLogin.ready",
  syncing: "settingsPage.cloud.githubLogin.syncing",
  carried: "settingsPage.cloud.githubLogin.carried",
  rejected: "settingsPage.cloud.githubLogin.rejected",
  sso: "settingsPage.cloud.githubLogin.sso",
  signed_out: "settingsPage.cloud.githubLogin.signedOut",
  missing_scopes: "settingsPage.cloud.githubLogin.missingScopes",
  unverified: "settingsPage.cloud.githubLogin.unverified",
};

/** States the person fixes on this Mac: drawn as a warning, with the step. */
const NEEDS_YOU = new Set<GitHubLoginSyncState>(["rejected", "sso", "signed_out", "missing_scopes"]);

/** `cloud.useMyGitHubLogin`: the switch, and beside it where this Mac's gh login stands on the person's Cloud
 * machines, as the bundled cmux decided it (`carrier github-login-status`; Leo, 2026-11-29: "we also need to deal
 * with the lifecycle and states and edge cases there"). The page decides nothing: it shows the state's sentence and
 * the step the answer carries. A host with no answer (RFD 0241's flag unset) draws the switch alone, as before.
 * Read on open, after each flip, and on window focus (a `gh auth login` in Terminal shows on coming back). */
export function GitHubLoginEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const [status, setStatus] = useState<GitHubLoginStatus | null>(null);
  const [flips, setFlips] = useState(0);
  useEffect(() => {
    let live = true;
    const read = () =>
      void store
        .gitHubLoginStatus()
        .then((next) => live && setStatus(next))
        .catch(() => undefined);
    read();
    window.addEventListener("focus", read);
    return () => {
      live = false;
      window.removeEventListener("focus", read);
    };
  }, [store, value, flips]);
  const sentence = status && GITHUB_LOGIN_STATE_KEYS[status.state];
  const warn = status !== null && NEEDS_YOU.has(status.state);
  const toggle = (
    <Switch
      checked={value === true}
      disabled={disabled}
      labelId={labelId}
      onToggle={(next) =>
        void store
          .set(row.key, next)
          .then(() => setFlips((n) => n + 1))
          .catch(() => undefined)
      }
    />
  );
  // No answer (the flag unset, or an older host): the same bare switch ToggleEditor draws, so the page is unchanged.
  if (!status || !sentence) return toggle;
  return (
    <span className="inline-flex items-center gap-2">
      <span
        className={`flex flex-col items-end text-detail ${warn ? "text-warning" : "text-dim"}`}
        data-github-login-state={status.state}
        title={status.login}
      >
        <span>{t(sentence)}</span>
        {status.next_step && <span data-github-login-next="">{status.next_step}</span>}
      </span>
      {toggle}
    </span>
  );
}
