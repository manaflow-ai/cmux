import { useId, useRef, useState } from "react";
import { Markdown } from "./conversation/Markdown";
import { ChevronDown, Close } from "./conversation/icons";
import { useT } from "./i18n";
import { approvedPlanClosed, approvedPlanKey, rememberApprovedPlanClosed, type ApprovedPlan } from "./approvedPlan";
import "./ApprovedPlanBand.css";

/// The approved plan, a row of the composer hat beside the goal: folded to its heading by default,
/// open to the plan's Markdown, closed with × until a new plan is approved. Leo's row: "plan pane
/// that stays during the build, editable plan sent back".
export function ApprovedPlanBand({
  chat,
  plan,
  initiallyOpen = false,
}: {
  chat: string;
  plan: ApprovedPlan;
  initiallyOpen?: boolean;
}) {
  const t = useT();
  const bodyId = useId();
  const key = approvedPlanKey(chat, plan);
  const [openState, setOpenState] = useState<{ key: string; open: boolean }>(() => ({ key, open: initiallyOpen }));
  const open = openState.key === key ? openState.open : initiallyOpen;
  const [closedKey, setClosedKey] = useState<string | undefined>(() => (approvedPlanClosed(key) ? key : undefined));
  const toggleRef = useRef<HTMLButtonElement>(null);
  const bodyRef = useRef<HTMLDivElement>(null);
  if (closedKey === key || approvedPlanClosed(key)) return null;
  const title = firstPlanHeading(plan.markdown);
  return (
    // oxlint-disable-next-line jsx-a11y/no-noninteractive-element-interactions -- Escape folds the open plan from any focused control inside it.
    <section
      className="ui-glass ui-glass-floats acpmux-stack-material acpmux-approved-plan"
      data-open={open ? "true" : undefined}
      aria-label={t("approvedPlan.label")}
      onKeyDown={(event) => {
        if (
          event.key !== "Escape" ||
          !open ||
          event.defaultPrevented ||
          event.nativeEvent.isComposing ||
          event.keyCode === 229
        )
          return;
        event.preventDefault();
        event.stopPropagation();
        const focused = event.currentTarget.ownerDocument.activeElement;
        setOpenState({ key, open: false });
        if (focused && bodyRef.current?.contains(focused)) toggleRef.current?.focus();
      }}
    >
      <div className="acpmux-approved-plan-head">
        <button
          ref={toggleRef}
          type="button"
          className="acpmux-approved-plan-toggle"
          aria-expanded={open}
          aria-controls={bodyId}
          aria-label={open ? t("approvedPlan.hide") : t("approvedPlan.show")}
          onClick={() => setOpenState({ key, open: !open })}
        >
          <span className="acpmux-approved-plan-label">{t("approvedPlan.label")}</span>
          {plan.edited && <span className="acpmux-approved-plan-tag">{t("approvedPlan.edited")}</span>}
          <span className="acpmux-approved-plan-title">{title}</span>
          <ChevronDown size={14} />
        </button>
        <button
          type="button"
          className="acpmux-approved-plan-close"
          aria-label={t("approvedPlan.close")}
          title={t("approvedPlan.close")}
          onClick={() => {
            rememberApprovedPlanClosed(key);
            setClosedKey(key);
          }}
        >
          <Close size={14} />
        </button>
      </div>
      {open && (
        <div ref={bodyRef} id={bodyId} className="acpmux-approved-plan-body acpmux-permission-plan">
          <Markdown plainCode>{plan.markdown}</Markdown>
        </div>
      )}
    </section>
  );
}

const HEADING_LEAD_RE = /^#+\s*/;

function firstPlanHeading(markdown: string): string {
  let start = 0;
  while (start <= markdown.length) {
    const nl = markdown.indexOf("\n", start);
    const line = nl === -1 ? markdown.slice(start) : markdown.slice(start, nl);
    if (line.trim() !== "") return line.replace(HEADING_LEAD_RE, "").trim();
    if (nl === -1) break;
    start = nl + 1;
  }
  return "";
}
