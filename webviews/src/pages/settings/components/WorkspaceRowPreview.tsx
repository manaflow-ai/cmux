import { Button } from "../../../ui/Button";
import { ContextMenu } from "../../../ui/ContextMenu";
import { Tooltip } from "../../../ui/Tooltip";
import { useRowState, useStore } from "../context";
import { revealRow } from "../keyboard";
import { PHASE1_SUMMARIES, PHASE1_TITLES } from "../phase1Overhaul";
import { rowsByKey } from "../schema";
import { locale, text } from "../strings";
import { useRowMenu } from "./SettingRow";
import { WORKSPACE_ROW_FIELD_KEYS, type WorkspaceRowFieldKey } from "./workspaceRowFields";

function FieldChip({ settingKey, focused }: { settingKey: WorkspaceRowFieldKey; focused: boolean }) {
  const store = useStore();
  const state = useRowState(settingKey);
  const menu = useRowMenu(settingKey);
  const row = rowsByKey.get(settingKey);
  const isEnglish = locale() === "en";
  const title = (isEnglish ? PHASE1_TITLES[settingKey] : undefined) ?? (row ? text(row.title) : settingKey);
  const summary =
    (isEnglish ? PHASE1_SUMMARIES[settingKey] : undefined) ?? (row?.summary ? text(row.summary) : undefined);
  const on = state.value === true;
  const disabled = !state.connected || !state.readable || state.managed !== null;

  const chip = (
    <ContextMenu items={menu}>
      <Button
        bare
        type="button"
        // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- compact toggle chip acts as a switch for one boolean setting
        role="switch"
        aria-checked={on}
        className="ws-field-chip"
        data-row-key={settingKey}
        data-kind="toggle"
        data-on={on ? "" : undefined}
        data-managed={state.managed ? "" : undefined}
        disabled={disabled}
        ref={focused && state.readable ? revealRow : undefined}
        onClick={() => void store.set(settingKey, !on)}
      >
        <span className="ws-field-chip-check" aria-hidden="true" />
        <span>{title}</span>
      </Button>
    </ContextMenu>
  );

  return summary ? (
    <Tooltip /* tooltip-allow: describes what toggling this workspace row metadata chip shows */ label={summary}>
      {chip}
    </Tooltip>
  ) : (
    chip
  );
}

/**
 * Compact live preview of a sidebar workspace row paired with one-click toggle chips for its
 * five metadata fields (Folder, Git branch, Agent status, Pull request, Latest notification).
 */
export function WorkspaceRowPreview({ focus = null }: { focus?: string | null }) {
  const showDirectory = useRowState("sidebar.workspaceRow.directory").value === true;
  const showBranch = useRowState("sidebar.workspaceRow.branch").value === true;
  const showAgentStatus = useRowState("sidebar.workspaceRow.agentStatus").value === true;
  const showPullRequest = useRowState("sidebar.workspaceRow.pullRequest").value === true;
  const showNotification = useRowState("sidebar.workspaceRow.notification").value === true;
  const colorStyleRaw = useRowState("workspaceColors.indicatorStyle").value;
  const textSizeRaw = useRowState("sidebar.textSize").value;

  const colorStyle = typeof colorStyleRaw === "string" && colorStyleRaw ? colorStyleRaw : "glass";
  const textSize = typeof textSizeRaw === "string" && textSizeRaw ? textSizeRaw : "default";
  const hasMetaLine = showDirectory || showBranch;

  return (
    <div className="row ws-preview-row" data-workspace-row-preview="">
      <div className="ws-preview-head">
        <div className="row-title">Workspace row preview</div>
        <div className="row-help">Toggle details shown on each workspace row in the sidebar.</div>
      </div>

      <div className="ws-preview-stage" aria-hidden="true">
        <div className="ws-preview-card" data-color-style={colorStyle} data-text-size={textSize}>
          <span className="ws-preview-rail" />
          <div className="ws-preview-content">
            <div className="ws-preview-top">
              <span className="ws-preview-dot" />
              <span className="ws-preview-name">cmux-next</span>
              {showAgentStatus && (
                <span className="ws-preview-badge ws-preview-status">
                  <span className="ws-preview-status-dot" />
                  <span>Working</span>
                </span>
              )}
              {showPullRequest && <span className="ws-preview-badge">#83006</span>}
            </div>
            {hasMetaLine && (
              <div className="ws-preview-meta">
                {showDirectory && <span>~/Projects/cmux</span>}
                {showDirectory && showBranch && <span className="ws-preview-sep">·</span>}
                {showBranch && <span>feat/settings</span>}
              </div>
            )}
            {showNotification && <div className="ws-preview-notif">Settings preview updated and ready for review</div>}
          </div>
        </div>
      </div>

      {/* oxlint-disable-next-line jsx-a11y/prefer-tag-over-role */}
      <div className="ws-preview-chips" role="group" aria-label="Workspace row fields">
        {WORKSPACE_ROW_FIELD_KEYS.map((key) => (
          <FieldChip key={key} settingKey={key} focused={focus === key} />
        ))}
      </div>
    </div>
  );
}
