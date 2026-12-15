import { useId } from "react";
import { ContextMenu } from "../../../ui/ContextMenu";
import { useRowState, useStore } from "../context";
import { Switch } from "../editors/ToggleEditor";
import { Icon } from "../icons";
import { PHASE1_SUMMARIES, PHASE1_TITLES } from "../phase1Overhaul";
import { rowsByKey } from "../schema";
import { locale, text } from "../strings";
import "../privacySection.css";
import { PRIVACY_GROUPS, type PrivacyItemSpec } from "./privacySectionKeys";
import { RowStatus, useRowMenu } from "./SettingRow";

function PrivacySwitchCell({ item, focused }: { item: PrivacyItemSpec; focused: boolean }) {
  const row = rowsByKey.get(item.key);
  const state = useRowState(item.key);
  const store = useStore();
  const menu = useRowMenu(item.key);
  const labelId = useId();
  const isEnglish = locale() === "en";
  const label = isEnglish ? item.shortLabel : row ? text(row.title) : item.shortLabel;
  const fullTitle = (isEnglish ? PHASE1_TITLES[item.key] : undefined) ?? (row ? text(row.title) : item.shortLabel);
  const summary =
    (isEnglish ? PHASE1_SUMMARIES[item.key] : undefined) ?? (row?.summary ? text(row.summary) : undefined);
  const checked = state.value === true;
  const disabled = !state.connected || !state.readable || state.managed !== null;

  return (
    <ContextMenu className="privacy-cell-menu" items={menu}>
      <div
        className="privacy-cell"
        data-row-key={item.key}
        data-kind="toggle"
        data-checked={checked ? "" : undefined}
        data-focused={focused ? "" : undefined}
        data-managed={state.managed ? "" : undefined}
        tabIndex={-1}
        /* tooltip-allow: compact 2-column switch grid moves each toggle's full description into its cell tooltip */
        title={summary ? `${fullTitle} — ${summary}` : fullTitle}
      >
        <div className="privacy-cell-main">
          <span className="privacy-cell-label">
            <span className="privacy-cell-icon" aria-hidden="true">
              <Icon name={item.icon} />
            </span>
            <span className="row-title privacy-cell-name" id={labelId}>
              {label}
            </span>
          </span>
          <RowStatus settingKey={item.key} state={state} />
        </div>
        <div className="row-control">
          <Switch
            checked={checked}
            disabled={disabled}
            labelId={labelId}
            onToggle={(next) => void store.set(item.key, next)}
          />
        </div>
      </div>
    </ContextMenu>
  );
}

/**
 * Replaces the seven stacked full-height toggle rows on Settings > Privacy and Security with a
 * live privacy posture summary bar and two compact 2-column native switch grids (`Data on This Mac`
 * and `Network and Diagnostics`), matching the native switch + 14px icon language of `#83013` v2.
 */
export function PrivacySectionCard({ focus }: { focus?: string | null }) {
  const localStates = [
    useRowState("history.terminalCommands").value === true,
    useRowState("home.attachments.keepLocation").value === true,
    useRowState("home.clipboardHistory").value === true,
  ];
  const netStates = [
    useRowState("browser.omnibar.remoteSuggestions").value === true,
    useRowState("announcements.fetch").value === true,
    useRowState("app.sendAnonymousTelemetry").value === true,
    useRowState("diagnostics.hangReports").value === true,
  ];
  const localOn = localStates.filter(Boolean).length;
  const netOn = netStates.filter(Boolean).length;
  const diagnosticsOff = !netStates[2] && !netStates[3];

  return (
    <div data-privacy-section-card="">
      <div className="privacy-posture" data-privacy-posture="">
        <span className="privacy-posture-lead">
          <span className="privacy-posture-icon" aria-hidden="true">
            <Icon name="lock" />
          </span>
          <span>{diagnosticsOff ? "Diagnostics off · Local-first" : "Diagnostics sharing active"}</span>
        </span>
        <span className="privacy-posture-counts" data-privacy-counts="">
          Local data {localOn}/{localStates.length} on · Network {netOn}/{netStates.length} on
        </span>
      </div>

      {PRIVACY_GROUPS.map((group) => (
        <section key={group.id} className="group" data-group={group.id}>
          <div>
            <h3 className="group-title">{group.title}</h3>
            <div className="rows privacy-grid-card">
              <div className="privacy-grid">
                {group.items.map((item) => (
                  <PrivacySwitchCell key={item.key} item={item} focused={focus === item.key} />
                ))}
              </div>
            </div>
          </div>
        </section>
      ))}
    </div>
  );
}
