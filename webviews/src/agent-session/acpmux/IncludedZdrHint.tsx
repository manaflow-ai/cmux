import { useState } from "react";
import { Button } from "../../ui/Button";
import { motionMode } from "../../ui/motion/motionMode";
import { AgentMark } from "../shared/AgentMark";
import { agentBrand } from "../shared/agentBrand";
import { EnvironmentIcon } from "./EnvironmentPicker";
import { useT } from "./i18n";
import "./conversation/cardFit.css";
import "./cloudChatHint.css";
import { Tooltip } from "../../ui/Tooltip";

/// The quiet row over a Cloud chat's composer for a person on a plan's included model in zero data retention
/// (includedZdrHintModel.ts says when): it says the mode is on and how much more included usage turning it off
/// gives (`times`, the backend's multiplier), See how opens the consent sheet that explains shared-data mode
/// (`onSeeHow`), and the X closes it for this install (`onClose`). It draws as the Cloud hint's line
/// (CloudChatHint.tsx, cloudChatHint.css): a row in the column above the composer that opens and folds away by
/// its own height. Only the X folds it away; See how leaves it until the person agrees or closes it.
///
/// `mark`: the mark of the provider whose model the plan includes (shared/harnessIcons.ts `providerMarkId`); it
/// leads the row, since the row is about that model. With none, or one no brand draws, the cloud glyph leads.
///
/// It is one line at every width, never wider than the composer under it (cloudChatHint.css): a pane too narrow
/// for the sentence shows its short form, then cuts that with an ellipsis (the whole sentence is its tooltip),
/// and See how and the X keep their size beside it.
export function IncludedZdrHint({
  times,
  mark,
  onSeeHow,
  onClose,
}: {
  times: number;
  mark?: string;
  onSeeHow(): void;
  onClose(): void;
}) {
  const t = useT();
  const body = t("cloudIncluded.zdrHint.body", { times });
  const [leaving, setLeaving] = useState(false);
  const close = () => {
    if (leaving) return;
    if (motionMode() !== "full") return onClose();
    setLeaving(true);
  };
  return (
    <div
      className="acpmux-cloud-hint-fold"
      data-leaving={leaving ? "true" : undefined}
      onAnimationEnd={(event) => {
        if (event.target === event.currentTarget && leaving) onClose();
      }}
    >
      <div className="acpmux-cloud-hint-clip">
        <aside
          className="acpmux-cloud-hint cv-fit"
          data-look="line"
          data-fit="line"
          aria-label={t("cloudIncluded.zdrHint.label")}
        >
          <div className="acpmux-cloud-hint-row cv-fit-row">
            <span className="acpmux-cloud-hint-icon" aria-hidden="true">
              {mark && agentBrand(mark) ? <AgentMark agent={mark} size={14} /> : <EnvironmentIcon kind="cloud" />}
            </span>
            <Tooltip label={body}>
              <span className="acpmux-cloud-hint-text cv-fit-text" data-tooltip-instant="">
                <span className="acpmux-cloud-hint-body" data-form="full" data-testid="included-zdr-hint-body">
                  {body}
                </span>
                <span className="acpmux-cloud-hint-body" data-form="short" data-testid="included-zdr-hint-short">
                  {t("cloudIncluded.zdrHint.short", { times })}
                </span>
              </span>
            </Tooltip>
            <span className="acpmux-cloud-hint-actions cv-fit-actions">
              <Button
                bare
                type="button"
                className="acpmux-cloud-hint-use"
                data-testid="included-zdr-hint-see-how"
                onClick={onSeeHow}
              >
                {t("cloudIncluded.zdrHint.seeHow")}
              </Button>
              <Button
                bare
                type="button"
                className="acpmux-cloud-hint-close"
                data-testid="included-zdr-hint-close"
                aria-label={t("cloudHint.close")}
                data-tooltip={t("cloudHint.close")}
                onClick={close}
              >
                <svg viewBox="0 0 16 16" width="12" height="12" aria-hidden="true">
                  <path d="M4 4l8 8M12 4l-8 8" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" />
                </svg>
              </Button>
            </span>
          </div>
        </aside>
      </div>
    </div>
  );
}
