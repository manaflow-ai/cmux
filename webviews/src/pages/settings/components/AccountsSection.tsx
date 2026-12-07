// Settings > Accounts: cmux Account, unified GitHub card (App + CLI), Teams, and Team agent keys.
// AI model providers (ChatGPT/Codex, Claude, Anthropic, Other providers, Local Models) are
// intentionally excluded from Accounts so this page stays focused on personal & workspace accounts.
import { memo, useCallback, useEffect, useId, useState } from "react";
import { Button } from "../../../ui/Button";
import { useSettingsSelector, useStore } from "../context";
import type { SettingsState } from "../store";
import { Select } from "../editors/Select";
import type { AccountsButton, AccountsCmux, AccountsTeams } from "../ops";
import { isPlanTier, resolvePlanDisplay } from "../../shared/planDisplay";
import { t } from "../strings";
import { TeamsGroup } from "./AccountsTeams";
import { GitHubAccountsCard } from "./GitHubAccountsCard";
import { TeamAgentKeysCard } from "./TeamAgentKeysCard";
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
      if (document.visibilityState === "visible") void store.runAccounts({ action: "focus" });
    };
    window.addEventListener("focus", focused);
    document.addEventListener("visibilitychange", focused);
    return () => {
      window.removeEventListener("focus", focused);
      document.removeEventListener("visibilitychange", focused);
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
      <GitHubAccountsCard signIn={signIn} />
      {accounts.teams && <ActiveTeam teams={accounts.teams} />}
      {accounts.teamList && <TeamsGroup list={accounts.teamList} />}
      <TeamAgentKeysCard />
    </>
  );
}

function ActiveTeam({ teams }: { teams: AccountsTeams }) {
  const store = useStore();
  const labelId = useId();
  const active = teams.options.find((team) => team.active);
  return (
    <section className="group" data-accounts-teams="">
      <div className="rows">
        <div className="row accounts-teams">
          <div className="row-main">
            <div className="row-label">
              <div className="row-title" id={labelId}>
                {teams.title}
              </div>
              <div className="row-help">{teams.note ?? teams.help}</div>
              {teams.error && (
                <div className="row-error" role="alert">
                  {teams.error}
                </div>
              )}
            </div>
            <div className="row-control">
              <Select
                value={active?.id ?? ""}
                disabled={teams.disabled || teams.options.length < 2}
                labelId={labelId}
                onChange={(team) => void store.runAccounts({ action: "selectTeam", team })}
              >
                {teams.options.map((team) => (
                  <option key={team.id} value={team.id}>
                    {team.name}
                  </option>
                ))}
              </Select>
            </div>
          </div>
        </div>
      </div>
    </section>
  );
}

function CmuxAccountRow({ cmux }: { cmux: AccountsCmux }) {
  const store = useStore();
  const name = cmux.name?.trim() || null;
  const detail = cmux.detail?.trim() || null;
  const signedOut = cmux.statusKind !== "success" && !name && !detail && !cmux.plan;
  const showStatus = cmux.busy && !signedOut;
  const displayTitle = signedOut
    ? cmux.busy
      ? cmux.status || "Signing in…"
      : t("settingsWindow.harnesses.notAuthenticated")
    : name || detail || cmux.title;
  const resolved = !signedOut ? resolvePlanDisplay(cmux.planName ?? cmux.plan) : null;
  const planBadge = !signedOut ? (cmux.plan ?? resolved?.badge ?? "Free") : null;
  const planTier = !signedOut ? (isPlanTier(cmux.planTier) ? cmux.planTier : (resolved?.tier ?? "free")) : null;
  const planProductName = !signedOut
    ? cmux.planName && cmux.planName.toLowerCase() !== (planBadge ?? "").toLowerCase()
      ? cmux.planName
      : null
    : null;
  const detailLine = !signedOut && name && detail && detail !== name ? detail : null;
  const accountLine =
    detailLine && planProductName ? `${detailLine} · ${planProductName}` : (detailLine ?? planProductName);
  const noteLine = signedOut && cmux.busy && cmux.note ? t("settingsWindow.models.waiting.browser") : cmux.note;
  const subtitle = accountLine ?? noteLine;
  const trailingNote = accountLine ? noteLine : null;
  return (
    <div
      className="row accounts-row"
      data-account="cmux"
      data-signed-out={signedOut ? "" : undefined}
      data-busy={cmux.busy || undefined}
      aria-busy={cmux.busy || undefined}
    >
      <div className="row-main">
        <CmuxAvatar cmux={cmux} />
        <div className="row-label">
          <div className="accounts-title-line">
            <span className="row-title">{displayTitle}</span>
            {planBadge && planTier && (
              <span className="accounts-plan-badge" data-plan-tier={planTier} data-account-plan="">
                {planBadge}
              </span>
            )}
            {showStatus && (
              <span
                className="accounts-status"
                data-status={cmux.statusKind}
                data-busy={cmux.busy || undefined}
                aria-busy={cmux.busy}
              >
                {cmux.status}
              </span>
            )}
          </div>
          {subtitle && <div className="row-help">{subtitle}</div>}
          {!trailingNote && cmux.error && (
            <div className="row-error" data-outcome="danger">
              {cmux.error}
            </div>
          )}
        </div>
        {cmux.buttons.length > 0 && (
          <div className="row-control accounts-buttons">
            <Buttons buttons={cmux.buttons} onRun={(id) => void store.runAccounts({ action: id })} />
          </div>
        )}
      </div>
      {trailingNote && (
        <div className="accounts-body accounts-body-flush">
          <div className="row-help">{trailingNote}</div>
          {cmux.error && (
            <div className="row-error" data-outcome="danger">
              {cmux.error}
            </div>
          )}
        </div>
      )}
    </div>
  );
}

function Buttons({ buttons, onRun }: { buttons: AccountsButton[]; onRun: (id: string) => void }) {
  return buttons.map((button) => {
    const primary = button.id === "cmux.signIn";
    const danger = button.destructive || button.id === "cmux.cancelSignIn";
    return (
      <Button
        danger={danger}
        variant={primary ? "solid" : "subtle"}
        type="button"
        key={button.id}
        className={danger ? "button danger" : primary ? "button accounts-primary-btn" : "button"}
        disabled={button.disabled}
        data-account-button={button.id}
        onClick={() => onRun(button.id)}
      >
        {button.title}
      </Button>
    );
  });
}
