// Inline chip for a child helper/subagent id or `conversation://<id>` link in chat Markdown:
// draws with the helper/agent mark (never a GitHub commit mark), names the helper role/title in
// its tooltip, and opens that helper right inside cmux on click.
import type { ReactNode } from "react";
import { Button } from "../../../ui/Button";
import { Tooltip } from "../../../ui/Tooltip";
import { AgentMark } from "../../shared/AgentMark";
import { Icon } from "../icons/Icon";
import { SUBAGENT_FALLBACK } from "../subagents/agentIdentityModel";
import { openSessionAttributes } from "./menuParts";
import type { HelperLinkTarget } from "./helperLinks";
import "../started/startedSessions.css";
import "../chips/cmuxLinkChip.css";

export function HelperLinkChip({ helper, children }: { helper: HelperLinkTarget; children: ReactNode }) {
  const fallbackIcon = helper.kind === "subagent" ? SUBAGENT_FALLBACK : "agent.chat";
  const detail = helper.detail && helper.detail !== helper.label ? helper.detail : undefined;
  const accessibleName = detail ? `${helper.label} — ${detail}` : helper.label;
  return (
    // tooltip-allow: the chip shows a short helper id or link text; the tooltip names the helper role and title
    <Tooltip label={helper.label} detail={detail}>
      <Button
        bare
        className="acpmux-started-chip cv-helper-link"
        data-helper-link=""
        data-helper-kind={helper.kind}
        data-helper-id={helper.id}
        aria-label={accessibleName}
        {...(helper.kind === "subsession" ? openSessionAttributes(helper.id) : {})}
        onClick={() => helper.open()}
      >
        <span className="cv-cmux-link__icon" aria-hidden="true">
          {helper.harness ? (
            <AgentMark agent={helper.harness} size={14} fallback={<Icon name={fallbackIcon} size={14} />} />
          ) : (
            <Icon name={fallbackIcon} size={14} />
          )}
        </span>
        <span className="cv-helper-link__label">{children}</span>
      </Button>
    </Tooltip>
  );
}
