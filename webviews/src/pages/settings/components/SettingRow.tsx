import { memo, useId, useRef, type ComponentProps, type ReactNode, type Ref, useState } from "react";
import { Button } from "../../../ui/Button";
import { ContextMenu, type ContextMenuItem } from "../../../ui/ContextMenu";
import { deepEqual, useRowState, useSettingsSelector, useStore, type RowState } from "../context";
import { labsGateOf, releaseGateOf } from "../labsGates";
import { useReleaseFlag } from "../../../experiments/releaseFlags";
import { Editor } from "../editors/Editor";
import { editorFace } from "../editors/editorFaceKind";
import { MenuFace, SwitchFace } from "../editors/EditorFace";
import { useFaceWake, type WakeHandlers } from "../editors/useFaceWake";
import { Switch } from "../editors/ToggleEditor";
import { FONT_PREVIEWS } from "../fontPreviewModel";
import { Icon } from "../icons";
import { revealRow } from "../keyboard";
import { rowsByKey, type SchemaRow } from "../schema";
import { managedText, type SettingsStore } from "../store";
import { locale, t, text } from "../strings";
import { isExperimentalRow, useBetaChips } from "../betaChips";
import { PHASE1_CONDITIONAL, PHASE1_SUMMARIES, PHASE1_TITLES } from "../phase1Overhaul";
import { BetaChip } from "./BetaChip";
import { CloudGitHubLoginRowBody } from "./CloudGitHubRows";
import { CLOUD_USE_MY_GITHUB_LOGIN_KEY, useLocalGitHubAccountName } from "./cloudGitHubSync";
import { Highlight } from "./Highlight";
import { asksConsent, ConsentPrompt } from "./ConsentPrompt";
import { FontPreview } from "./FontPreview";
import { RowNotes } from "./RowNotes";
import { RowNotice } from "./RowNotice";

/**
 * The menu of a setting's title and summary (right-click): copy its cmux.json key, or reset it. The
 * row has no Reset button (standup 2026-11-11: it shifted the row's controls), so this menu is the
 * page's one reset path. Every row that edits a setting uses it, including the Theme page's own
 * rows (cx-64hi).
 */
export function useRowMenu(key: string): ContextMenuItem[] {
  return rowMenu(key, useRowState(key), useStore());
}

function rowMenu(key: string, state: RowState, store: SettingsStore, locked = false): ContextMenuItem[] {
  const { managed, customized } = state;
  return [
    { id: "copyKey", label: t("settingsPage.copySettingKey"), onSelect: () => void store.copy(key) },
    {
      id: "reset",
      // A color row's default is the theme's color.
      label: rowsByKey.get(key)?.kind === "color" ? t("settingsPage.useThemeColor") : t("settingsPage.resetToDefault"),
      separatorBefore: true,
      disabled: locked || !customized || managed !== null || !state.connected || !state.readable,
      onSelect: () => void store.reset(key),
    },
  ];
}

/** Editable text, whose right-click keeps WebKit's Cut, Copy and Paste. */
const TEXT_FIELDS =
  'input:not([type="checkbox"]):not([type="radio"]):not([type="range"]), textarea, [contenteditable]:not([contenteditable="false"])';

/** One setting: title and its one short summary line on the left, its editor on the right. It
 * renders when its props or its own key's state change, never for another key's change. */
const SettingRowBody = memo(function SettingRowBody({
  row,
  focused = false,
  filtered = false,
  inactive = false,
  searching = false,
  lazyEditor = false,
  lockedReason = null,
  lockedLabel = null,
}: {
  row: SchemaRow;
  /** A search result: a switch or menu draws its face (EditorFace.tsx) until the pointer enters the
   * row or the row takes the focus; then its real editor. */
  lazyEditor?: boolean;
  /** A search result: its key shows; the search's terms are marked in the title, summary and key
   * (Highlight, from the results' SearchMarks). */
  searching?: boolean;
  focused?: boolean;
  /** Shown but off: it applies only to a choice not made now (Change Picture without a shuffle). */
  inactive?: boolean;
  /** Outside the search filter: collapsed in place, inert and hidden from assistive technology. */
  filtered?: boolean;
  /** Host-localized explanation when the running build locks this setting (e.g. fixed update feed). */
  lockedReason?: string | null;
  /** Host-localized fixed track label rendered directly in the disabled control when locked. */
  lockedLabel?: string | null;
}) {
  const state = useRowState(row.key);
  const condition = PHASE1_CONDITIONAL[row.key];
  const parentState = useRowState(condition?.parent ?? row.key);
  const store = useStore();
  const labelId = useId();
  const isLocked = lockedReason !== null;
  const isInactive = inactive || isLocked || Boolean(condition && !condition.active(parentState.value));
  const disabled = isInactive || !state.connected || !state.readable || state.managed !== null;
  const menu = rowMenu(row.key, state, store, isLocked);
  const beta = useBetaChips() && isExperimentalRow(row);
  const consent = asksConsent(row);
  const [asking, setAsking] = useState(false);
  const isEnglish = locale() === "en";
  const localGitHubAccount = useLocalGitHubAccountName();
  const titleText = (isEnglish ? PHASE1_TITLES[row.key] : undefined) ?? text(row.title);
  const baseSummaryText =
    (isEnglish ? PHASE1_SUMMARIES[row.key] : undefined) ?? (row.summary ? text(row.summary) : null);
  const summaryText =
    row.key === CLOUD_USE_MY_GITHUB_LOGIN_KEY && isEnglish && localGitHubAccount
      ? `Use @${localGitHubAccount} via this Mac while cmux is open.`
      : baseSummaryText;
  const frame = useRef<HTMLDivElement | null>(null);
  const lazy = useFaceWake(lazyEditor, frame);
  const face = lazy.live || consent ? null : editorFace(row);
  return (
    <RowFrame
      wakeOn={face ? lazy.on : undefined}
      settingKey={row.key}
      kind={row.kind}
      state={state}
      filtered={filtered}
      data-inactive={isInactive ? "" : undefined}
      data-channel-locked={isLocked ? "" : undefined}
      // Revealed once the owner's values arrive: before that every control is disabled.
      rowRef={focused && state.readable ? revealRow : undefined}
    >
      <div className="row-main">
        <ContextMenu className="row-label" items={menu}>
          <div className="row-title" id={labelId}>
            <Highlight text={titleText} />
            {beta && <BetaChip />}
          </div>
          {summaryText && (
            <div className="row-help">
              <Highlight text={summaryText} />
            </div>
          )}
          {lockedReason && (
            <div className="row-help" data-channel-locked-reason="">
              {lockedReason}
            </div>
          )}
          {searching && (
            <div className="row-key">
              <Highlight text={row.key} />
            </div>
          )}
          <RowStatus settingKey={row.key} state={state} />
        </ContextMenu>
        {/* The control has the row's menu too (cx-2lm4); a text field keeps its own Cut, Copy and Paste. */}
        <ContextMenu className="row-control-menu" items={menu} ignore={TEXT_FIELDS}>
          <div className="row-control" ref={frame}>
            {lockedLabel ? (
              <LockedChannelControl label={lockedLabel} labelId={labelId} />
            ) : consent ? (
              // Turning it on asks first (ConsentPrompt.tsx); turning it off never does.
              <Switch
                checked={state.value === true}
                disabled={disabled}
                labelId={labelId}
                onToggle={(next) => {
                  setAsking(next);
                  if (!next) void store.set(row.key, false);
                }}
              />
            ) : face === "switch" ? (
              <SwitchFace row={row} checked={state.value === true} disabled={disabled} labelId={labelId} />
            ) : face === "menu" ? (
              <MenuFace row={row} value={state.value} disabled={disabled} labelId={labelId} onOpen={lazy.open} />
            ) : (
              <Editor row={row} value={state.value} disabled={disabled} labelId={labelId} syncAppTheme={!searching} />
            )}
          </div>
        </ContextMenu>
      </div>
      {asking && !disabled && (
        <ConsentPrompt
          row={row}
          labelId={labelId}
          onAccept={() => {
            setAsking(false);
            void store.set(row.key, true);
          }}
          onCancel={() => setAsking(false)}
        />
      )}
      {row.key === CLOUD_USE_MY_GITHUB_LOGIN_KEY && <CloudGitHubLoginRowBody />}
      {FONT_PREVIEWS[row.key] && <FontPreview row={row} value={state.value} disabled={disabled} />}
    </RowFrame>
  );
});

type SettingRowProps = Omit<ComponentProps<typeof SettingRowBody>, "lockedReason" | "lockedLabel">;

function LockedChannelControl({ label, labelId }: { label: string; labelId: string }) {
  const valueId = `${labelId}-value`;
  return (
    <span className="select" data-channel-locked-control="">
      <span className="ui-select ui-select-shared">
        <Button
          bare
          type="button"
          className="ui-button ui-select-button field"
          aria-labelledby={`${labelId} ${valueId}`}
          aria-disabled="true"
          disabled
          data-disabled=""
        >
          <span id={valueId} className="ui-select-value">
            {label}
          </span>
        </Button>
      </span>
    </span>
  );
}

function UpdatesChannelSettingRow(props: SettingRowProps) {
  const lock = useSettingsSelector((s) => {
    const update = s.host?.app_update;
    return update?.supports_rings === false
      ? { label: update.channel_locked_label ?? null, reason: update.channel_locked_reason ?? "" }
      : null;
  }, deepEqual);
  return (
    <SettingRowBody
      {...props}
      lockedReason={lock ? lock.reason : null}
      lockedLabel={lock?.label ?? null}
    />
  );
}

/**
 * A setting row, or nothing while the Labs feature flag that gates it is off (labsGates.ts).
 */
export const SettingRow = memo(function SettingRow(props: SettingRowProps) {
  const gate = labsGateOf(props.row.key);
  const flag = useRowState(gate ?? props.row.key);
  // A row behind a release flag (cmux Cloud's) is hidden the same way while the flag is off.
  const release = releaseGateOf(props.row.key);
  const released = useReleaseFlag(release ?? "cloudRelease");
  if (gate && flag.value !== true) return null;
  if (release && !released) return null;
  if (props.row.key === "updates.channel") return <UpdatesChannelSettingRow {...props} />;
  return <SettingRowBody {...props} />;
});

/**
 * A setting row's frame, shared by SettingRow and the Theme page's own rows: the row Up/Down and
 * `?focus=` reach (`data-row-key`, focusable), and the settings file's diagnostic about the key
 * above the row's content.
 */
export function RowFrame({
  settingKey,
  kind,
  state,
  filtered = false,
  rowRef,
  wakeOn,
  children,
  ...attributes
}: {
  settingKey: string;
  kind: string;
  /** The key's state; omit on the second and later rows of one key, which repeat no notice. */
  state?: RowState;
  /** Outside the search filter: collapsed in place, inert and hidden from assistive technology. */
  filtered?: boolean;
  rowRef?: Ref<HTMLDivElement>;
  /** A lazy editor's wake (editors/useFaceWake.ts): the row's events that draw its editor. */
  wakeOn?: WakeHandlers;
  children: ReactNode;
  [data: `data-${string}`]: string | undefined;
}) {
  const disabled = !state?.connected || !state.readable || state.managed !== null;
  return (
    <div
      className="row"
      data-row-key={settingKey}
      data-kind={kind}
      data-managed={state?.managed ? "" : undefined}
      data-filtered={filtered ? "" : undefined}
      inert={filtered}
      aria-hidden={filtered ? true : undefined}
      tabIndex={-1}
      ref={rowRef}
      {...wakeOn}
      {...attributes}
    >
      {state?.diagnostics && <RowNotice settingKey={settingKey} messages={state.diagnostics} disabled={disabled} />}
      {state?.notes && <RowNotes notes={state.notes} disabled={disabled} />}
      {children}
    </div>
  );
}

/** Under a row's title: why the key is managed, and why its last write failed. */
export function RowStatus({ settingKey, state }: { settingKey: string; state: RowState }) {
  const { managed, error } = state;
  return (
    <>
      {managed && (
        <div className="row-managed" data-managed-reason="">
          <Icon name="lock" />
          {managedText(managed)}
        </div>
      )}
      {error && (
        <div
          className="row-error"
          role="alert"
          /* tooltip-allow: the failure's detail, shown nowhere else */ title={error.detail}
        >
          {settingKey === "agents.chats.roots" && error.detail ? error.detail : error.message}
        </div>
      )}
    </>
  );
}
