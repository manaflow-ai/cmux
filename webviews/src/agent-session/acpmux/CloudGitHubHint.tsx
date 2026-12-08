// One-time inline strip right above the composer shown when Cloud is selected and GitHub is not
// yet set up. Recommends installing the cmux GitHub App, opens Settings -> Cloud, and can be
// dismissed permanently with its X button. Matches CloudChatHint's borderless tonal fold strip.
import { useState } from "react";
import { motionMode } from "../../ui/motion/motionMode";
import { GitHubMark } from "./conversation/icons";
import { useT } from "./i18n";
import "./conversation/cardFit.css";
import "./cloudChatHint.css";

export function CloudGitHubHint({
  onSetUp,
  onClose,
}: {
  /** Opens Settings -> Cloud (after the fold animation completes). */
  onSetUp(): void;
  /** Dismisses permanently for this install (after the fold animation completes). */
  onClose(): void;
}) {
  const t = useT();
  const [leaving, setLeaving] = useState<(() => void) | undefined>(undefined);
  const leave = (then: () => void) => {
    if (leaving) return;
    if (motionMode() !== "full") return then();
    setLeaving(() => then);
  };
  return (
    <div
      className="acpmux-cloud-hint-fold"
      data-leaving={leaving ? "true" : undefined}
      onAnimationEnd={(event) => {
        if (event.target === event.currentTarget && leaving) leaving();
      }}
    >
      <div className="acpmux-cloud-hint-clip">
        <aside
          className="acpmux-cloud-hint cv-fit"
          data-look="line"
          data-cloud-github-hint=""
          aria-label={t("cloudGitHubHint.label")}
        >
          <div className="acpmux-cloud-hint-row cv-fit-row">
            <span className="acpmux-cloud-hint-icon" aria-hidden="true">
              <GitHubMark size={14} />
            </span>
            <span className="acpmux-cloud-hint-text cv-fit-text">
              <span className="acpmux-cloud-hint-body">{t("cloudGitHubHint.body")}</span>
            </span>
            <span className="acpmux-cloud-hint-actions cv-fit-actions">
              <button
                type="button"
                className="acpmux-cloud-hint-use"
                data-testid="cloud-github-hint-setup"
                onClick={() => leave(onSetUp)}
              >
                {t("cloudGitHubHint.action")}
              </button>
              <button
                type="button"
                className="acpmux-cloud-hint-close"
                data-testid="cloud-github-hint-close"
                aria-label={t("cloudGitHubHint.close")}
                data-tooltip={t("cloudGitHubHint.close")}
                onClick={() => leave(onClose)}
              >
                <svg viewBox="0 0 16 16" width="12" height="12" aria-hidden="true">
                  <path d="M4 4l8 8M12 4l-8 8" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" />
                </svg>
              </button>
            </span>
          </div>
        </aside>
      </div>
    </div>
  );
}
