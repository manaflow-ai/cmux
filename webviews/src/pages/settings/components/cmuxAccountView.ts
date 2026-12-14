// What cmux's own account row says in each of its states, from the host's `AccountsCmux`. One model
// for every surface that draws the row (Settings > Account, Cloud > Environments' sign-in prompt), so
// they agree on wording and on which identity is current.
//
// Switch Account runs while still signed in: the host keeps sending the old name, email and avatar
// while the browser sign-in waits. Drawn as they were, they read as the account being switched to. The
// switching state names the old account only as the one that stays signed in until the new sign-in
// finishes, and the row's mark becomes the progress spinner.
import type { AccountsButton, AccountsCmux } from "../ops";
import { t } from "../strings";

export type CmuxAccountPhase = "signedOut" | "signingIn" | "switching" | "signedIn";

export type CmuxAccountView = {
  phase: CmuxAccountPhase;
  /** The row's mark: the account's picture or initials, the empty person, or the sign-in spinner. */
  mark: "account" | "placeholder" | "progress";
  title: string;
  /** Quiet lines under the title, in order (email, the dev backend line, the stays-signed-in line). */
  lines: string[];
  error: string | null;
};

const trimmed = (value: string | null | undefined) => value?.trim() || null;

export function cmuxAccountView(cmux: AccountsCmux): CmuxAccountView {
  const name = trimmed(cmux.name);
  const detail = trimmed(cmux.detail);
  const identity = name ?? detail;
  const note = trimmed(cmux.note);
  if (cmux.busy) {
    // The host's own note ("Finish signing in in your browser. If no page opened, choose Open in
    // Browser.") repeats the title and the button beside it, so the busy row leaves it out.
    return {
      phase: identity ? "switching" : "signingIn",
      mark: "progress",
      title: t("settingsWindow.accounts.cmux.waiting"),
      lines: identity ? [t("settingsWindow.accounts.cmux.staysSignedIn", identity)] : [],
      error: null,
    };
  }
  if (identity) {
    const lines = [name && detail && detail !== name ? detail : null, note].filter((line) => line !== null);
    return { phase: "signedIn", mark: "account", title: identity, lines, error: trimmed(cmux.error) };
  }
  return {
    phase: "signedOut",
    mark: "placeholder",
    title: t("settingsWindow.harnesses.notAuthenticated"),
    lines: note ? [note] : [],
    error: trimmed(cmux.error),
  };
}

/** How each of the row's buttons looks: Sign In is the row's one primary action, Open in Browser a
 * link beside it, Cancel a plain button (cancelling keeps the account as it was), Sign Out destructive. */
export function cmuxButtonLook(button: AccountsButton): {
  variant: "solid" | "subtle" | "ghost";
  danger: boolean;
  link: boolean;
} {
  switch (button.id) {
    case "cmux.signIn":
      return { variant: "solid", danger: false, link: false };
    case "cmux.continueInBrowser":
      return { variant: "ghost", danger: false, link: true };
    case "cmux.cancelSignIn":
      return { variant: "subtle", danger: false, link: false };
    default:
      return { variant: "subtle", danger: button.destructive, link: false };
  }
}
