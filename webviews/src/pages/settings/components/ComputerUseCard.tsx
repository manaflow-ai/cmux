// Settings > Computer Use: every cmux Computer Use setting on one page. cmux Computer Use is built
// in, so the card leads with one line saying no install is needed, then the status (engine,
// macOS permissions with Grant buttons that run the shared catalog actions, which open the guided
// Computer Use window at that grant and start its Allow there, the worker), the mode
// with a plain line per choice, the denied apps, the saved approvals and the switches. The status
// comes from the host lists' `computer_use`, live through cmux.settings.host.changed; every
// setting is a schema row (`settings.group.computerUse`), which SectionView does not draw a
// second time (COMPUTER_USE_ROWS).
import { useId, useState } from "react";
import { Button } from "../../../ui/Button";
import { Input } from "../../../ui/Input";
import { deepEqual, useRowState, useSettingsSelector, useStore } from "../context";
import { Select } from "../editors/Select";
import { Icon } from "../icons";
import type { ComputerUseApproval, ComputerUseState, SettingsPageAction } from "../ops";
import { rowsByKey } from "../schema";
import { t, text } from "../strings";
import { ActionRow } from "./ActionRow";
import { RowFrame, RowStatus, SettingRow } from "./SettingRow";
import {
  COMPUTER_USE_MODE,
  COMPUTER_USE_DENIED_APPS,
  COMPUTER_USE_MENUS,
  COMPUTER_USE_SWITCHES,
  COMPUTER_USE_ROWS,
} from "../cardRows";

export { COMPUTER_USE_MODE, COMPUTER_USE_DENIED_APPS, COMPUTER_USE_MENUS, COMPUTER_USE_SWITCHES, COMPUTER_USE_ROWS };

/** The modes in the order the picker lists them: most access first. */
export const COMPUTER_USE_MODES = ["fullAccess", "approvedApps", "askEveryTime", "lookOnly", "off"] as const;

function statusText(state: ComputerUseState): string {
  if (state.phase === "ready") {
    return state.accessibility && state.screen_recording
      ? t("settingsWindow.computerUse.phase.ready")
      : t("settingsWindow.computerUse.phase.missing");
  }
  return t(`settingsWindow.computerUse.phase.${state.phase}`);
}

/** Core switches shown by default; secondary fine-tuning switches sit under Advanced options. */
const CORE_SWITCHES = new Set<string>([
  "computerUse.allowOwnMachines",
  "computerUse.pauseOnTakeover",
  "computerUse.showCursor",
  "computerUse.livePreview",
  "computerUse.whileLocked",
]);

/** Schema rows kept off the Computer Use page. */
const HIDDEN_SWITCHES = new Set<string>(["computerUse.cursorTag"]);

function Grant({ granted }: { granted: boolean | null }) {
  if (granted === null) {
    return <span className="computer-use-status-text">{t("settingsWindow.computerUse.unknown")}</span>;
  }
  return granted ? (
    <span className="computer-use-status-text" data-granted="true">
      <svg
        className="agent-tools-check"
        width="14"
        height="14"
        viewBox="0 0 14 14"
        fill="none"
        stroke="currentColor"
        strokeWidth="1.75"
        strokeLinecap="round"
        strokeLinejoin="round"
        aria-hidden="true"
      >
        <path d="M2.8 7.4 5.7 10.3 11.2 4.2" />
      </svg>
      {t("settingsWindow.computerUse.allowed")}
    </span>
  ) : (
    <span className="computer-use-status-text" data-granted="false">
      <span className="computer-use-dot" aria-hidden="true" />
      {t("settingsWindow.computerUse.notAllowed")}
    </span>
  );
}

type Run = (action: SettingsPageAction, args?: Record<string, unknown>) => void;

/** Engine and macOS permissions. A policy lock or Off leaves only the status line. */
function StatusRows({ state, mode, run }: { state: ComputerUseState | null; mode: unknown; run: Run }) {
  const locked = state?.phase === "disabled_by_policy";
  const failed = state?.phase === "failed";
  const off = mode === "off" || state?.phase === "off";
  const grant = (
    pane: "accessibility" | "screenRecording",
    granted: boolean | null,
    action: "palette.computerUse.accessibility" | "palette.computerUse.screenRecording",
  ) => (
    <ActionRow title={t(`settingsWindow.computerUse.${pane}`)} help={t(`settingsWindow.computerUse.${pane}.help`)}>
      <Grant granted={granted} />
      {granted !== true && (
        <Button type="button" className="button" data-action={action} onClick={() => run(action)}>
          {t("settingsWindow.computerUse.grant")}
        </Button>
      )}
    </ActionRow>
  );
  return (
    <>
      <ActionRow
        title={t("settingsWindow.computerUse.engine")}
        help={
          off
            ? t("settingsWindow.computerUse.statusOff")
            : state
              ? statusText(state)
              : t("settingsWindow.computerUse.phase.starting")
        }
      >
        {state?.engine && <span className="computer-use-status-text">{state.engine}</span>}
        {failed && (
          <Button
            type="button"
            className="button"
            data-action="palette.computerUse.restart"
            onClick={() => run("palette.computerUse.restart")}
          >
            {t("settingsWindow.computerUse.restartWorker")}
          </Button>
        )}
      </ActionRow>
      {state && !locked && !failed && !off && (
        <>
          {grant("accessibility", state.accessibility, "palette.computerUse.accessibility")}
          {grant("screenRecording", state.screen_recording, "palette.computerUse.screenRecording")}
        </>
      )}
    </>
  );
}

function WorkerRow({ state, mode }: { state: ComputerUseState | null; mode: unknown }) {
  const locked = state?.phase === "disabled_by_policy";
  const off = mode === "off" || state?.phase === "off";
  const worker = state?.worker;
  if (!worker || locked || off) return null;
  return (
    <ActionRow
      title={t("settingsWindow.computerUse.worker")}
      help={
        worker.pid != null && worker.state === "running" ? t("settingsWindow.computerUse.workerPid", worker.pid) : ""
      }
    >
      <span className="computer-use-status-text" data-worker={worker.state}>
        {t(`settingsWindow.computerUse.worker.${worker.state}`)}
      </span>
    </ActionRow>
  );
}

/** The mode: one radio per mode, each with its plain line. */
function ModePicker({ focused }: { focused: boolean }) {
  const store = useStore();
  const row = rowsByKey.get(COMPUTER_USE_MODE);
  const state = useRowState(COMPUTER_USE_MODE);
  const labelId = useId();
  if (!row) return null;
  const disabled = !state.connected || !state.readable || state.managed !== null;
  const titles = new Map((row.choices ?? []).map((choice) => [choice.value, text(choice.title)]));
  return (
    <RowFrame settingKey={row.key} kind="computer-use-mode" state={state}>
      <div className="row-main computer-use-mode-main">
        <div className="row-label">
          <div className="row-title" id={labelId}>
            {text(row.title)}
          </div>
          {row.summary && <div className="row-help">{text(row.summary)}</div>}
          <RowStatus settingKey={row.key} state={state} />
        </div>
      </div>
      <fieldset className="computer-use-modes" aria-labelledby={labelId} data-focused={focused ? "" : undefined}>
        {COMPUTER_USE_MODES.map((mode) => (
          <label
            key={mode}
            className="computer-use-mode"
            data-mode={mode}
            data-checked={state.value === mode ? "" : undefined}
          >
            <input
              type="radio"
              name={`${labelId}-mode`}
              aria-label={titles.get(mode) ?? mode}
              value={mode}
              checked={state.value === mode}
              disabled={disabled}
              onChange={() => void store.set(row.key, mode)}
            />
            <span className="computer-use-mode-text">
              <span className="computer-use-mode-title">{titles.get(mode) ?? mode}</span>
              <span className="row-help">{t(`settingsWindow.computerUse.mode.${mode}.line`)}</span>
            </span>
          </label>
        ))}
      </fieldset>
    </RowFrame>
  );
}

/** Denied Apps: the list with Remove, Add by a running app or a typed id, Restore Defaults. */
function DeniedApps({ runningApps }: { runningApps: Array<{ id: string; name: string }> }) {
  const store = useStore();
  const row = rowsByKey.get(COMPUTER_USE_DENIED_APPS);
  const state = useRowState(COMPUTER_USE_DENIED_APPS);
  const labelId = useId();
  const [draft, setDraft] = useState("");
  if (!row) return null;
  const disabled = !state.connected || !state.readable || state.managed !== null;
  const apps = Array.isArray(state.value) ? state.value.map(String) : [];
  const write = (next: string[]) => void store.set(row.key, next);
  const add = (id: string) => {
    const app = id.trim();
    if (app === "" || apps.includes(app)) return;
    write([...apps, app]);
  };
  const names = new Map(runningApps.map((app) => [app.id, app.name]));
  const offered = runningApps.filter((app) => !apps.includes(app.id));
  return (
    <RowFrame settingKey={row.key} kind="computer-use-denied" state={state}>
      <div className="row-main">
        <div className="row-label">
          <div className="row-title" id={labelId}>
            {text(row.title)}
          </div>
          {row.summary && <div className="row-help">{text(row.summary)}</div>}
          <RowStatus settingKey={row.key} state={state} />
        </div>
        <div className="row-control action-row-control">
          <Button
            type="button"
            className="button"
            data-denied-restore=""
            disabled={disabled || !state.customized}
            onClick={() => void store.reset(row.key)}
          >
            {t("settingsWindow.computerUse.restoreDefaults")}
          </Button>
        </div>
      </div>
      <ul className="computer-use-list" aria-labelledby={labelId} data-denied-list="">
        {apps.length === 0 && <li className="row-help">{t("settingsWindow.computerUse.deniedEmpty")}</li>}
        {apps.map((app) => (
          <li key={app} className="computer-use-list-row" data-denied-app={app}>
            <span className="computer-use-app">
              {names.get(app) && <span className="computer-use-app-name">{names.get(app)}</span>}
              <span className="computer-use-app-id">{app}</span>
            </span>
            <Button
              type="button"
              icon
              size="sm"
              variant="ghost"
              aria-label={`${t("settingsPage.remove")} ${app}`}
              disabled={disabled}
              onClick={() => write(apps.filter((item) => item !== app))}
            >
              <Icon name="xmark" />
            </Button>
          </li>
        ))}
      </ul>
      <div className="computer-use-add">
        {offered.length > 0 && (
          <Select value="" disabled={disabled} labelId={labelId} onChange={(id) => add(id)}>
            <option value="" disabled>
              {t("settingsWindow.computerUse.addRunningApp")}
            </option>
            {offered.map((app) => (
              <option key={app.id} value={app.id}>
                {app.name}
              </option>
            ))}
          </Select>
        )}
        <Input
          className="field"
          type="text"
          spellCheck={false}
          value={draft}
          placeholder={t("settingsWindow.computerUse.appIdPlaceholder")}
          disabled={disabled}
          aria-label={t("settingsWindow.computerUse.appIdPlaceholder")}
          data-denied-input=""
          onChange={(event) => setDraft(event.currentTarget.value)}
          onKeyDown={(event) => {
            if (event.key !== "Enter") return;
            event.preventDefault();
            add(draft);
            setDraft("");
          }}
        />
        <Button
          type="button"
          className="button"
          data-denied-add=""
          disabled={disabled || draft.trim() === ""}
          onClick={() => {
            add(draft);
            setDraft("");
          }}
        >
          {t("settingsPage.add")}
        </Button>
      </div>
    </RowFrame>
  );
}

/** Saved Approvals: each app's Always allow or Never, changeable, with Forget. */
function Approvals({ approvals, run, disabled }: { approvals: ComputerUseApproval[]; run: Run; disabled: boolean }) {
  const labelId = useId();
  return (
    <div className="row" data-approvals="" tabIndex={-1}>
      <div className="row-main">
        <div className="row-label">
          <div className="row-title" id={labelId}>
            {t("settingsWindow.computerUse.approvals")}
          </div>
          <div className="row-help">
            {approvals.length === 0
              ? t("settingsWindow.computerUse.approvalsEmpty")
              : t("settingsWindow.computerUse.approvals.help")}
          </div>
        </div>
      </div>
      {approvals.length > 0 && (
        <ul className="computer-use-list" aria-labelledby={labelId}>
          {approvals.map((approval) => (
            <li key={approval.app_id} className="computer-use-list-row" data-approval={approval.app_id}>
              <span className="computer-use-app">
                <span className="computer-use-app-name">{approval.name}</span>
                <span className="computer-use-app-id">{approval.app_id}</span>
              </span>
              <span className="computer-use-approval-controls">
                <fieldset className="segmented" aria-label={approval.name}>
                  {(["always", "never"] as const).map((decision) => (
                    <label
                      key={decision}
                      className="segment"
                      data-checked={approval.decision === decision ? "" : undefined}
                    >
                      <input
                        type="radio"
                        name={`${labelId}-${approval.app_id}`}
                        aria-label={t(`settingsWindow.computerUse.approval.${decision}`)}
                        value={decision}
                        checked={approval.decision === decision}
                        disabled={disabled}
                        onChange={() => run("computerUse.approval.set", { app_id: approval.app_id, decision })}
                      />
                      {t(`settingsWindow.computerUse.approval.${decision}`)}
                    </label>
                  ))}
                </fieldset>
                <Button
                  type="button"
                  className="button"
                  data-forget={approval.app_id}
                  disabled={disabled}
                  onClick={() => run("computerUse.approval.forget", { app_id: approval.app_id })}
                >
                  {t("settingsWindow.computerUse.forget")}
                </Button>
              </span>
            </li>
          ))}
        </ul>
      )}
    </div>
  );
}

export function ComputerUseCard({ focus = null }: { focus?: string | null }) {
  const store = useStore();
  const state = useSettingsSelector((s) => s.host?.computer_use ?? null, deepEqual);
  const mode = useRowState(COMPUTER_USE_MODE);
  const run: Run = (action, args = {}) => void store.runAction(action, args);
  const locked = state?.phase === "disabled_by_policy";
  const coreSwitches = COMPUTER_USE_SWITCHES.filter((key) => CORE_SWITCHES.has(key));
  const extraSwitches = COMPUTER_USE_SWITCHES.filter((key) => !CORE_SWITCHES.has(key) && !HIDDEN_SWITCHES.has(key));
  const focusInMore =
    focus === COMPUTER_USE_DENIED_APPS ||
    focus === COMPUTER_USE_MENUS ||
    (focus !== null && extraSwitches.includes(focus as (typeof COMPUTER_USE_SWITCHES)[number]));
  const [showMore, setShowMore] = useState(focusInMore);
  const [prevFocus, setPrevFocus] = useState(focus);
  if (prevFocus !== focus) {
    setPrevFocus(focus);
    if (focusInMore) setShowMore(true);
  }
  const expanded = showMore;
  const approvals = state?.approvals ?? [];
  const row = (key: string) => {
    const schemaRow = rowsByKey.get(key);
    return schemaRow ? <SettingRow key={key} row={schemaRow} focused={focus === key} /> : null;
  };
  return (
    <section className="group" data-card="computer-use" data-phase={state?.phase ?? "unknown"}>
      <p className="computer-use-builtin" data-builtin="">
        {t("settingsWindow.computerUse.builtIn")}
      </p>
      <div className="rows">
        <StatusRows state={state} mode={mode.value} run={run} />
        <ModePicker focused={focus === COMPUTER_USE_MODE} />
        {coreSwitches.map(row)}
        {approvals.length > 0 && (
          <Approvals approvals={approvals} run={run} disabled={locked || !mode.connected || mode.value === "off"} />
        )}
      </div>
      <div className="computer-use-more-bar">
        <Button
          bare
          type="button"
          className="devices-advanced-toggle"
          aria-expanded={expanded}
          data-computer-use-more-toggle=""
          onClick={() => setShowMore((was) => !was)}
        >
          <span>{expanded ? "Hide advanced options" : "Advanced options"}</span>
          <svg
            className="bg-shelf-chevron"
            width="12"
            height="12"
            viewBox="0 0 16 16"
            fill="none"
            stroke="currentColor"
            strokeWidth="1.65"
            strokeLinecap="round"
            strokeLinejoin="round"
            aria-hidden="true"
          >
            <path d="m4.2 6.2 3.8 3.8 3.8-3.8" />
          </svg>
        </Button>
      </div>
      {expanded && (
        <div className="rows computer-use-more-rows" data-computer-use-more="">
          <WorkerRow state={state} mode={mode.value} />
          <DeniedApps runningApps={state?.running_apps ?? []} />
          {approvals.length === 0 && (
            <Approvals approvals={approvals} run={run} disabled={locked || !mode.connected || mode.value === "off"} />
          )}
          {row(COMPUTER_USE_MENUS)}
          {extraSwitches.map(row)}
        </div>
      )}
    </section>
  );
}
