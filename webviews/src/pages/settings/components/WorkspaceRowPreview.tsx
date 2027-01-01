import { useId } from "react";
import { ContextMenu } from "../../../ui/ContextMenu";
import { Tooltip } from "../../../ui/Tooltip";
import { useRowState, useStore } from "../context";
import { Switch } from "../editors/ToggleEditor";
import { revealRow } from "../keyboard";
import { PHASE1_SUMMARIES, PHASE1_TITLES } from "../phase1Overhaul";
import { rowsByKey } from "../schema";
import { locale, text } from "../strings";
import { useRowMenu } from "./SettingRow";
import { WORKSPACE_ROW_FIELD_KEYS, WORKSPACE_ROW_ICONS, type WorkspaceRowFieldKey } from "./workspaceRowFields";

function FieldIcon({ settingKey, size }: { settingKey: WorkspaceRowFieldKey; size: 12 | 14 }) {
  if (settingKey === "sidebar.workspaceRow.agentStatus") {
    return (
      <svg viewBox="0 0 16 16" width={size} height={size} aria-hidden="true" className="ws-glyph ws-glyph-working">
        <circle cx="8" cy="8" r="5.5" fill="none" stroke="currentColor" strokeOpacity="0.24" strokeWidth="1.5" />
        <path
          d="M8 2.5A5.5 5.5 0 1 1 2.5 8"
          fill="none"
          stroke="currentColor"
          strokeWidth="1.5"
          strokeLinecap="round"
        />
      </svg>
    );
  }
  const ops = WORKSPACE_ROW_ICONS[settingKey];
  if (!ops) return null;
  return (
    <svg viewBox="0 0 24 24" width={size} height={size} aria-hidden="true" className="ws-glyph">
      {ops.map((item) =>
        item.op === "fill" ? (
          <path key={item.d} d={item.d} fill="currentColor" />
        ) : (
          <path
            key={item.d}
            d={item.d}
            fill="none"
            stroke="currentColor"
            strokeWidth={item.w}
            strokeLinecap="round"
            strokeLinejoin="round"
          />
        ),
      )}
    </svg>
  );
}

function FieldSwitchRow({ settingKey, focused }: { settingKey: WorkspaceRowFieldKey; focused: boolean }) {
  const store = useStore();
  const state = useRowState(settingKey);
  const menu = useRowMenu(settingKey);
  const labelId = useId();
  const row = rowsByKey.get(settingKey);
  const isEnglish = locale() === "en";
  const title = (isEnglish ? PHASE1_TITLES[settingKey] : undefined) ?? (row ? text(row.title) : settingKey);
  const summary =
    (isEnglish ? PHASE1_SUMMARIES[settingKey] : undefined) ?? (row?.summary ? text(row.summary) : undefined);
  const on = state.value === true;
  const disabled = !state.connected || !state.readable || state.managed !== null;

  const label = (
    <span className="ws-field-label">
      <span className="ws-field-icon">
        <FieldIcon settingKey={settingKey} size={14} />
      </span>
      <span className="ws-field-name" id={labelId}>
        {title}
      </span>
    </span>
  );

  return (
    <ContextMenu items={menu}>
      <div
        className="ws-field-row"
        data-row-key={settingKey}
        data-kind="toggle"
        data-on={on ? "" : undefined}
        data-managed={state.managed ? "" : undefined}
        ref={focused && state.readable ? revealRow : undefined}
      >
        {summary ? (
          <Tooltip
            /* tooltip-allow: explains what enabling this sidebar workspace metadata line shows */ label={summary}
          >
            {label}
          </Tooltip>
        ) : (
          label
        )}
        <Switch
          checked={on}
          disabled={disabled}
          labelId={labelId}
          onToggle={(next) => void store.set(settingKey, next)}
        />
      </div>
    </ContextMenu>
  );
}

/**
 * Live cmux sidebar workspace row preview paired side-by-side with compact native switches for its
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
  const hasDetailLines = showDirectory || showBranch || showNotification;

  return (
    <div className="row ws-preview-row" data-workspace-row-preview="">
      <div className="ws-preview-head">
        <div className="row-title">Workspace rows</div>
        <div className="row-help">Choose which details appear on each workspace row in the sidebar.</div>
      </div>

      <div className="ws-preview-split">
        <div className="ws-preview-rail-frame" aria-hidden="true">
          <div className="ws-preview-rail-header">Workspaces</div>

          <div className="ws-preview-card" data-active="" data-color-style={colorStyle} data-text-size={textSize}>
            <span className="ws-preview-rail" />
            <div className="ws-preview-content">
              <div className="ws-preview-top">
                <span className="ws-preview-dot" />
                <span className="ws-preview-name">cmux-next</span>
                {(showPullRequest || showAgentStatus) && (
                  <span className="ws-preview-trailing">
                    {showPullRequest && (
                      <span className="ws-preview-pr" data-ws-preview-pr="">
                        <FieldIcon settingKey="sidebar.workspaceRow.pullRequest" size={12} />
                        <span>#83011</span>
                      </span>
                    )}
                    {showAgentStatus && (
                      <span className="ws-preview-status" data-ws-preview-status="">
                        <FieldIcon settingKey="sidebar.workspaceRow.agentStatus" size={12} />
                      </span>
                    )}
                  </span>
                )}
              </div>

              {hasDetailLines && (
                <div className="ws-preview-lines">
                  {showDirectory && (
                    <div className="ws-preview-line" data-ws-preview-directory="">
                      <FieldIcon settingKey="sidebar.workspaceRow.directory" size={12} />
                      <span>~/Projects/cmux</span>
                    </div>
                  )}
                  {showBranch && (
                    <div className="ws-preview-line" data-ws-preview-branch="">
                      <FieldIcon settingKey="sidebar.workspaceRow.branch" size={12} />
                      <span>feat/settings</span>
                    </div>
                  )}
                  {showNotification && (
                    <div className="ws-preview-line ws-preview-notif" data-ws-preview-notification="">
                      <FieldIcon settingKey="sidebar.workspaceRow.notification" size={12} />
                      <span>Settings preview updated</span>
                    </div>
                  )}
                </div>
              )}
            </div>
          </div>

          <div className="ws-preview-card ws-preview-sibling" data-text-size={textSize}>
            <div className="ws-preview-content">
              <div className="ws-preview-top">
                <span className="ws-preview-name">api-server</span>
              </div>
              {(showDirectory || showBranch) && (
                <div className="ws-preview-lines">
                  {showDirectory && (
                    <div className="ws-preview-line">
                      <FieldIcon settingKey="sidebar.workspaceRow.directory" size={12} />
                      <span>~/Projects/api</span>
                    </div>
                  )}
                  {showBranch && (
                    <div className="ws-preview-line">
                      <FieldIcon settingKey="sidebar.workspaceRow.branch" size={12} />
                      <span>main</span>
                    </div>
                  )}
                </div>
              )}
            </div>
          </div>
        </div>

        {/* oxlint-disable-next-line jsx-a11y/prefer-tag-over-role */}
        <div className="ws-field-list" role="group" aria-label="Workspace row fields">
          {WORKSPACE_ROW_FIELD_KEYS.map((key) => (
            <FieldSwitchRow key={key} settingKey={key} focused={focus === key} />
          ))}
        </div>
      </div>
    </div>
  );
}
