// Harness updates available (harnessUpdateList.ts): the model menus' update footer. One outdated
// agent renders a single row with its primary Update button and dismiss X. Two or more collapse
// into one 36 px Compact Strip matching the account footer above (stacked marks, count + chevron,
// flush-right primary Update all); clicking the strip or holding Option expands the per-agent
// rows inline with quiet Update and X actions (Lucas 2026-12-15, Lab Studio compact-strip).
import { type ComponentProps, type KeyboardEvent, type Ref, useState } from "react";
import { Button } from "../../ui/Button";
import { AgentMark } from "../shared/AgentMark";
import { WaitSpinner } from "./conversation/WaitSpinner";
import { useT } from "./i18n";
import { useOptionHeld } from "./useOptionHeld";
import type { HarnessUpdateRow, HarnessUpdates } from "./harnessUpdateList";
import "./harnessUpdates.css";

const ChevronRightIcon = () => (
  <svg
    className="acpmux-harness-updates-chev"
    viewBox="0 0 12 12"
    width="12"
    height="12"
    fill="none"
    stroke="currentColor"
    strokeWidth="1.35"
    strokeLinecap="round"
    strokeLinejoin="round"
    aria-hidden="true"
  >
    <path d="M4.5 2.5 8 6 4.5 9.5" />
  </svg>
);

export function HarnessUpdateButton({
  row,
  onOwnUpdate,
  showAgent,
  ...props
}: Pick<ComponentProps<"button">, "ref" | "onKeyDown" | "title" | "className"> & {
  row: HarnessUpdateRow;
  onOwnUpdate?: () => void;
  showAgent?: boolean;
  "data-default"?: string;
}) {
  const t = useT();
  return (
    <button
      {...props}
      type="button"
      className={`acpmux-harness-update-run ${props.className ?? ""}`}
      disabled={row.phase === "updating"}
      aria-busy={row.phase === "updating" || undefined}
      aria-label={showAgent ? `${t("harness.update")} ${row.agent}` : undefined}
      onClick={() => {
        row.update();
        if (row.own) onOwnUpdate?.();
      }}
    >
      {row.phase === "updating" ? (
        <WaitSpinner size={12} loading />
      ) : row.phase === "failed" ? (
        // retry-prompt-ok: runs the agent's updater again (an install).
        t("harness.tryAgain")
      ) : showAgent ? (
        `${t("harness.update")} ${row.agent}`
      ) : (
        t("harness.update")
      )}
    </button>
  );
}

export function HarnessUpdateDismissButton({
  harness,
  disabled = false,
  onDismiss,
}: {
  harness?: string;
  disabled?: boolean;
  onDismiss: () => void;
}) {
  const t = useT();
  return (
    <Button
      bare
      type="button"
      className="acpmux-harness-update-dismiss"
      data-harness-update-dismiss={harness ?? ""}
      aria-label={t("harness.skipVersion")}
      disabled={disabled}
      onClick={onDismiss}
    >
      <svg viewBox="0 0 12 12" width="12" height="12" aria-hidden="true">
        <path d="M3 3l6 6M9 3l-6 6" stroke="currentColor" strokeWidth="1.25" strokeLinecap="round" />
      </svg>
    </Button>
  );
}

export function HarnessUpdatesSection({
  updates,
  onOwnUpdate,
  firstAction,
  onFirstKeyDown,
}: {
  updates: HarnessUpdates;
  /// The section's first button (Update all, else the first row's Update), for a menu whose arrows
  /// move from its last model row into the footer (QuickModelColumns).
  firstAction?: Ref<HTMLButtonElement>;
  onFirstKeyDown?: (event: KeyboardEvent<HTMLButtonElement>) => void;
  /// The chat's own agent's Update ran: its progress shows in the composer's notice, so the menu closes.
  onOwnUpdate?: () => void;
}) {
  const t = useT();
  const title = t("harness.updatesAvailable");
  const all = updates.rows.length > 1;
  const detailed = useOptionHeld();
  const [userExpanded, setUserExpanded] = useState<boolean | null>(null);
  let failedCount = 0;
  let hasActivePhase = false;
  let allUpdating = updates.rows.length > 0;
  for (let i = 0; i < updates.rows.length; i += 1) {
    const phase = updates.rows[i]!.phase;
    if (phase === "failed") {
      failedCount += 1;
      hasActivePhase = true;
      allUpdating = false;
    } else if (phase === "updating") {
      hasActivePhase = true;
    } else {
      allUpdating = false;
    }
  }
  const expanded = all ? (detailed ? true : (userExpanded ?? hasActivePhase)) : true;
  const previewRows = updates.rows.length > 3 ? updates.rows.slice(0, 3) : updates.rows;
  const summary =
    failedCount > 0
      ? t("harness.updatesFailedCount", { n: failedCount })
      : t("harness.updatesCount", { n: updates.rows.length });

  return (
    <section
      className="acpmux-harness-updates"
      aria-label={title}
      data-harness-updates={updates.rows.length}
      data-expanded={expanded ? "" : undefined}
    >
      {all && (
        <div className="acpmux-harness-updates-head">
          {/* tooltip-allow: Lawrence 2026-11-21 put the reason in the heading's tooltip, not a line of its own. */}
          <Button
            bare
            type="button"
            className="acpmux-harness-updates-toggle"
            aria-expanded={expanded}
            title={t("harness.updatesHint")}
            onKeyDown={onFirstKeyDown}
            onClick={() => {
              if (detailed) return;
              setUserExpanded(!expanded);
            }}
          >
            <span className="acpmux-harness-updates-marks" aria-hidden="true">
              {previewRows.map((row) => (
                <AgentMark key={row.harness} agent={row.harness} size={14} />
              ))}
            </span>
            <span className="acpmux-harness-updates-title" data-failed={failedCount > 0 ? "" : undefined}>
              {summary}
            </span>
            <ChevronRightIcon />
          </Button>
          <span className="acpmux-harness-updates-bar-actions">
            <button
              ref={firstAction}
              onKeyDown={onFirstKeyDown}
              type="button"
              className="acpmux-harness-updates-all"
              data-default=""
              disabled={allUpdating}
              onClick={() => {
                if (userExpanded === false) setUserExpanded(null);
                updates.updateAll();
                if (updates.rows.some((row) => row.own)) onOwnUpdate?.();
              }}
            >
              {t("harness.updateAll")}
            </button>
          </span>
        </div>
      )}
      {expanded && (
        <ul className="acpmux-harness-updates-list" data-drawer={all ? "" : undefined}>
          {updates.rows.map((row, index) => (
            <li
              key={row.harness}
              className="acpmux-harness-update"
              data-harness-update={row.harness}
              data-phase={row.phase}
            >
              {/* A failed row is its red line alone: the mark's space stays, empty, so names stay aligned. */}
              <AgentMark agent={row.phase === "failed" ? "" : row.harness} size={16} reserve />
              {/* The versions go under the name, so holding Option never cuts the name short. */}
              <span className="acpmux-harness-update-label">
                <span className="acpmux-harness-update-name">
                  {row.phase === "failed" ? t("harness.updateFailedShort", { agent: row.agent }) : row.agent}
                </span>
                {detailed && row.phase !== "failed" && (
                  <span className="acpmux-harness-update-versions">
                    {t("harness.versionChange", { version: row.version, latest: row.latest })}
                  </span>
                )}
              </span>
              <span className="acpmux-harness-update-actions">
                <HarnessUpdateButton
                  ref={!all && index === 0 ? firstAction : undefined}
                  onKeyDown={!all && index === 0 ? onFirstKeyDown : undefined}
                  data-default={all ? undefined : ""}
                  row={row}
                  onOwnUpdate={onOwnUpdate}
                />
                {detailed && row.skip && (
                  <button
                    type="button"
                    className="acpmux-harness-update-skip"
                    disabled={row.phase === "updating"}
                    onClick={row.skip}
                  >
                    {t("harness.skipVersion")}
                  </button>
                )}
                {!detailed && row.skip && (
                  <HarnessUpdateDismissButton
                    harness={row.harness}
                    disabled={row.phase === "updating"}
                    onDismiss={row.skip}
                  />
                )}
              </span>
            </li>
          ))}
        </ul>
      )}
    </section>
  );
}
