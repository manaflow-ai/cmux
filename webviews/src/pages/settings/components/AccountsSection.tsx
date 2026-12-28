// Settings > Accounts: cmux Account, Teams (one list; the active team is the checked row) right under it,
// then the unified GitHub card (App + CLI).
// AI model providers (ChatGPT/Codex, Claude, Anthropic, Other providers, Local Models) are
// intentionally excluded from Accounts so this page stays focused on personal & workspace accounts.
import { memo, useCallback, useEffect, useState } from "react";
import { useSettingsSelector, useStore } from "../context";
import type { SettingsState } from "../store";
import type { AccountsCmux } from "../ops";
import { Spinner } from "../../../agent-session/acpmux/conversation/icons";
import { subscribePageVisibilityWake } from "../../../ui/pageVisibilityWake";
import { isPageHidden } from "../../../ui/visibleInterval";
import { CmuxAccountButtons } from "./CmuxAccountButtons";
import { cmuxAccountView } from "./cmuxAccountView";
import { TeamsGroup } from "./AccountsTeams";
import { GitHubAccountsCard } from "./GitHubAccountsCard";
import { useSettingsSignIn } from "./useSettingsSignIn";

const accountsOf = (state: SettingsState) => state.accounts;

function isInlineImage(src: string | null | undefined): src is string {
  return typeof src === "string" && src.startsWith("data:image/");
}

function CmuxAvatar({ cmux }: { cmux: AccountsCmux }) {
  const [failedSrc, setFailedSrc] = useState<string | null>(null);
  const avatar = isInlineImage(cmux.avatar) && cmux.avatar !== failedSrc ? cmux.avatar : null;
  if (avatar) {
    return (
      <span
        className="accounts-service-icon accounts-service-icon-cmux accounts-avatar accounts-avatar-photo"
        data-account-avatar="photo"
        aria-hidden="true"
      >
        <img
          className="accounts-avatar-img"
          src={avatar}
          alt=""
          draggable={false}
          onError={() => setFailedSrc(avatar)}
        />
      </span>
    );
  }
  const initials = cmux.initials?.trim();
  if (initials) {
    return (
      <span
        className="accounts-service-icon accounts-service-icon-cmux accounts-avatar accounts-avatar-initials"
        data-account-avatar="initials"
        aria-hidden="true"
      >
        {initials}
      </span>
    );
  }
  return (
    <span
      className="accounts-service-icon accounts-service-icon-cmux"
      data-account-avatar="placeholder"
      aria-hidden="true"
    >
      <svg viewBox="0 0 18 18" width="20" height="20" fill="none">
        <circle cx="9" cy="6.25" r="2.75" stroke="currentColor" strokeWidth="1.45" />
        <path
          d="M4 14.5c.65-2.25 2.55-3.5 5-3.5s4.35 1.25 5 3.5"
          stroke="currentColor"
          strokeWidth="1.45"
          strokeLinecap="round"
        />
      </svg>
    </span>
  );
}

export const AccountsSection = memo(function AccountsSection() {
  const store = useStore();
  const accounts = useSettingsSelector(accountsOf);
  // Like the Swift view's onAppear: detection runs again when the section mounts.
  const mounted = useCallback(
    (node: HTMLDivElement | null) => {
      if (node) void store.runAccounts({ action: "refresh" });
    },
    [store],
  );
  // Coming back to Settings frees rows a terminal login left busy.
  useEffect(() => {
    const focused = () => {
      if (!isPageHidden(document)) void store.runAccounts({ action: "focus" });
    };
    window.addEventListener("focus", focused);
    const stopVisibility = subscribePageVisibilityWake(focused);
    return () => {
      window.removeEventListener("focus", focused);
      stopVisibility();
    };
  }, [store]);
  return (
    <div className="accounts" data-card="accounts" ref={mounted}>
      {accounts && <AccountsBody />}
    </div>
  );
});

function AccountsBody() {
  const accounts = useSettingsSelector(accountsOf)!;
  const signIn = useSettingsSignIn();
  return (
    <>
      <section className="group" data-card="cmux-account">
        <h3 className="group-title">Account</h3>
        <div className="rows">
          <CmuxAccountRow cmux={accounts.cmux} />
        </div>
      </section>
      {/* The active-team choice sits directly under the personal profile, before GitHub. */}
      {(accounts.teamList || accounts.teams) && (
        <TeamsGroup list={accounts.teamList ?? null} teams={accounts.teams ?? null} />
      )}
      <GitHubAccountsCard signIn={signIn} />
    </>
  );
}

function CmuxAccountRow({ cmux }: { cmux: AccountsCmux }) {
  const store = useStore();
  const view = cmuxAccountView(cmux);
  return (
    <div
      className="row accounts-row"
      data-account="cmux"
      data-phase={view.phase}
      data-signed-out={view.phase === "signedOut" ? "" : undefined}
      data-busy={cmux.busy || undefined}
      aria-busy={cmux.busy || undefined}
    >
      <div className="row-main">
        {/* Keyed on the phase: the mark and the words fade in together when the state changes (the new
            account arriving after a switch), never a stale line beside a new one. */}
        <span className="accounts-cmux-mark" key={`mark-${view.phase}`} data-phase-in="">
          {view.mark === "progress" ? (
            <span
              className="accounts-service-icon accounts-service-icon-cmux accounts-avatar-progress"
              data-account-avatar="progress"
              aria-hidden="true"
            >
              <Spinner size={18} loading />
            </span>
          ) : (
            <CmuxAvatar cmux={view.mark === "account" ? cmux : { ...cmux, avatar: null, initials: null }} />
          )}
        </span>
        <div className="row-label accounts-cmux-label" key={`label-${view.phase}`} data-phase-in="" aria-live="polite">
          <div className="row-title" data-account-title="">
            {view.title}
          </div>
          {view.lines.map((line) => (
            // visible-only-ok: at most two quiet lines under the title
            <div className="row-help" key={line}>
              {line}
            </div>
          ))}
          {view.error && (
            <div className="row-error" data-outcome="danger" role="alert">
              {view.error}
            </div>
          )}
        </div>
        {cmux.buttons.length > 0 && (
          <div className="row-control accounts-buttons">
            <CmuxAccountButtons buttons={cmux.buttons} onRun={(id) => void store.runAccounts({ action: id })} />
          </div>
        )}
      </div>
    </div>
  );
}
