// Inline chip for a child helper/subagent id or `conversation://<id>` link in chat Markdown:
// draws with the helper/agent mark (never a GitHub commit mark), displays the helper's real title
// when the source text is just a raw helper id (while preserving custom link labels and raw-id
// fallbacks for untitled helpers), and opens that helper right inside cmux on click.
import type { ReactNode } from "react";
import { Button } from "../../../ui/Button";
import { Tooltip } from "../../../ui/Tooltip";
import { AgentMark } from "../../shared/AgentMark";
import { Icon } from "../icons/Icon";
import { SUBAGENT_FALLBACK } from "../subagents/agentIdentityModel";
import { openSessionAttributes } from "./menuParts";
import { helperDisplayTitle, isHelperIdText, type HelperLinkTarget } from "./helperLinks";
import "../started/startedSessions.css";
import "../chips/cmuxLinkChip.css";

export function HelperLinkChip({
  helper,
  written,
  children,
}: {
  helper: HelperLinkTarget;
  /** Original Markdown label text when `children` is pre-rendered JSX (e.g. a `conversation://` link). */
  written?: string;
  children: ReactNode;
}) {
  const fallbackIcon = helper.kind === "subagent" ? SUBAGENT_FALLBACK : "agent.chat";
  const detail = helper.detail && helper.detail !== helper.label ? helper.detail : undefined;
  const accessibleName = detail ? `${helper.label} — ${detail}` : helper.label;

  const rawText = written ?? (typeof children === "string" ? children : undefined);
  const title = helperDisplayTitle(helper);
  const replacedId = rawText !== undefined && title !== undefined && isHelperIdText(rawText, helper);
  const labelNode = replacedId ? title : children;
  const visibleText = replacedId ? title : rawText?.trim();

  // Only show a tooltip when it adds information not already shown on the chip (role/title or task detail).
  const showsHelperLabel = visibleText !== undefined && visibleText === helper.label;
  const tooltipLabel = showsHelperLabel ? detail : helper.label;
  const tooltipDetail = showsHelperLabel ? undefined : detail;
  const tooltipDisabled = !tooltipLabel;

  return (
    // tooltip-allow: disabled when the chip already displays the helper's title with no extra detail; otherwise names the helper role/title or task detail
    <Tooltip label={tooltipLabel ?? helper.label} detail={tooltipDetail} disabled={tooltipDisabled}>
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
        <span className="cv-helper-link__label">{labelNode}</span>
      </Button>
    </Tooltip>
  );
}
