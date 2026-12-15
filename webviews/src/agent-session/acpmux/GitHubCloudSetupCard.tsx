import { useId } from "react";
import { Button } from "../../ui/Button";
import { GitHubMark } from "./conversation/icons";
import type { GitHubCloudSetupChoice, LocalGitHubAccount } from "./githubCloudSetup";
import { useT } from "./i18n";
import "./githubCloudSetup.css";

export type GitHubCloudSetupCardProps = {
  /** Detected local `gh` login on this Mac, if any (e.g. `{ user: "alice", host: "github.com" }`). */
  localAccount?: LocalGitHubAccount;
  /** Choice currently being persisted or opened. */
  pending?: GitHubCloudSetupChoice;
  /** Refusal or error message from the last choice attempt. */
  error?: string;
  /** Compact variant for popovers like the source palette and repository picker. */
  compact?: boolean;
  /** Install cmux GitHub App (Recommended). */
  onChooseApp: () => void;
  /** Explicitly opt in to repo-scoped proxy through this Mac's `gh` login. */
  onChooseLocal: () => void;
  /** Skip for now (public repos only; can connect GitHub anytime in Settings). */
  onSkip: () => void;
};

/**
 * First-time Cloud GitHub onboarding card: explicitly asks how Cloud should access GitHub
 * instead of silently syncing local GitHub tokens.
 */
export function GitHubCloudSetupCard({
  localAccount,
  pending,
  error,
  compact = false,
  onChooseApp,
  onChooseLocal,
  onSkip,
}: GitHubCloudSetupCardProps) {
  const t = useT();
  const titleId = useId();
  const busy = pending !== undefined;
  const localDescription = localAccount?.user
    ? t("githubCloudSetup.local.descriptionAccount", {
        user: localAccount.user,
        host: localAccount.host ?? "github.com",
      })
    : t("githubCloudSetup.local.description");

  return (
    <section
      className="acpmux-github-cloud-setup"
      aria-labelledby={titleId}
      data-github-cloud-setup=""
      data-compact={compact ? "" : undefined}
    >
      <div className="acpmux-github-cloud-setup__header">
        <GitHubMark size={16} className="acpmux-github-cloud-setup__icon" />
        <strong className="acpmux-github-cloud-setup__title" id={titleId}>
          {t("githubCloudSetup.title")}
        </strong>
      </div>
      <div className="acpmux-github-cloud-setup__options">
        <Button
          bare
          type="button"
          className="acpmux-github-cloud-setup__option"
          data-choice="app"
          data-recommended="true"
          disabled={busy}
          aria-busy={pending === "app" || undefined}
          onClick={onChooseApp}
        >
          <span className="acpmux-github-cloud-setup__option-head">
            <span className="acpmux-github-cloud-setup__option-title">{t("githubCloudSetup.app.title")}</span>
            <span className="acpmux-github-cloud-setup__badge">{t("githubCloudSetup.recommended")}</span>
          </span>
          <span className="acpmux-github-cloud-setup__option-desc">{t("githubCloudSetup.app.description")}</span>
        </Button>

        <Button
          bare
          type="button"
          className="acpmux-github-cloud-setup__option"
          data-choice="local"
          disabled={busy}
          aria-busy={pending === "local" || undefined}
          onClick={onChooseLocal}
        >
          <span className="acpmux-github-cloud-setup__option-head">
            <span className="acpmux-github-cloud-setup__option-title">{t("githubCloudSetup.local.title")}</span>
          </span>
          <span className="acpmux-github-cloud-setup__option-desc">{localDescription}</span>
        </Button>

        <Button
          bare
          type="button"
          className="acpmux-github-cloud-setup__option"
          data-choice="none"
          disabled={busy}
          aria-busy={pending === "none" || undefined}
          onClick={onSkip}
        >
          <span className="acpmux-github-cloud-setup__option-head">
            <span className="acpmux-github-cloud-setup__option-title">{t("githubCloudSetup.skip.title")}</span>
          </span>
          <span className="acpmux-github-cloud-setup__option-desc">{t("githubCloudSetup.skip.description")}</span>
        </Button>
      </div>
      {error && (
        <output className="acpmux-github-cloud-setup__error" role="alert">
          {error}
        </output>
      )}
    </section>
  );
}
