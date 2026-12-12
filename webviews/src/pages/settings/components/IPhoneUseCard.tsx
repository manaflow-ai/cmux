// Settings > iPhone Use, its own page (plans/cmux-next/iphone-use.md): what agents may do with the
// iPhones and simulators on this Mac. The card draws the mode (the schema row `iphoneUse.mode`,
// which SectionView does not draw a second time: IPHONE_USE_ROWS) with a plain line per choice, and
// the saved iPhone approvals from the host lists' `iphone_use`, live through
// cmux.settings.host.changed, each with Forget, which runs the app action `phone.approval.forget`.
// Set up iPhone… opens the Bluetooth onboarding (the app action `phone.setupGuide`), which asks for
// the one Bluetooth permission itself; no permission rows here.
import { useId } from "react";
import { Button } from "../../../ui/Button";
import { useRowState, useSettingsState, useStore } from "../context";
import type { IPhoneUseApproval } from "../ops";
import { rowsByKey } from "../schema";
import { t, text } from "../strings";
import { RowFrame, RowStatus } from "./SettingRow";
import { IPHONE_USE_MODE, IPHONE_USE_ROWS } from "../cardRows";

export { IPHONE_USE_MODE, IPHONE_USE_ROWS };

/** The modes in the order the picker lists them: most access first. */
export const IPHONE_USE_MODES = ["fullAccess", "approvedPhones", "askEveryTime", "off"] as const;

/** The mode: one radio per mode, each with its plain line. */
function ModePicker({ focused }: { focused: boolean }) {
  const store = useStore();
  const row = rowsByKey.get(IPHONE_USE_MODE);
  const state = useRowState(IPHONE_USE_MODE);
  const labelId = useId();
  if (!row) return null;
  const disabled = !state.connected || !state.readable || state.managed !== null;
  const titles = new Map((row.choices ?? []).map((choice) => [choice.value, text(choice.title)]));
  return (
    <RowFrame settingKey={row.key} kind="iphone-use-mode" state={state}>
      <div className="row-main computer-use-mode-main">
        <div className="row-label">
          <div className="row-title" id={labelId}>
            {text(row.title)}
          </div>
          {row.help && <div className="row-help">{text(row.help)}</div>}
          <RowStatus settingKey={row.key} state={state} />
        </div>
      </div>
      <fieldset className="computer-use-modes" aria-labelledby={labelId} data-focused={focused ? "" : undefined}>
        {IPHONE_USE_MODES.map((mode) => (
          <label
            key={mode}
            className="computer-use-mode"
            data-iphone-mode={mode}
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
              <span className="row-help">{t(`settingsWindow.iphoneUse.mode.${mode}.line`)}</span>
            </span>
          </label>
        ))}
      </fieldset>
    </RowFrame>
  );
}

/** Saved iPhone Approvals: each phone's saved answer, with Forget. */
function Approvals({
  approvals,
  forget,
  disabled,
}: {
  approvals: IPhoneUseApproval[];
  forget: (phone: string) => void;
  disabled: boolean;
}) {
  const labelId = useId();
  return (
    <div className="row" data-iphone-approvals="" tabIndex={-1}>
      <div className="row-main">
        <div className="row-label">
          <div className="row-title" id={labelId}>
            {t("settingsWindow.iphoneUse.approvals")}
          </div>
          <div className="row-help">
            {approvals.length === 0
              ? t("settingsWindow.computerUse.approvalsEmpty")
              : t("settingsWindow.iphoneUse.approvals.help")}
          </div>
        </div>
      </div>
      {approvals.length > 0 && (
        <ul className="computer-use-list" aria-labelledby={labelId}>
          {approvals.map((approval) => (
            <li key={approval.phone_id} className="computer-use-list-row" data-iphone-approval={approval.phone_id}>
              <span className="computer-use-app">
                <span className="computer-use-app-name">{approval.name}</span>
                <span className="computer-use-app-id" data-iphone-decision={approval.decision}>
                  {t(`settingsWindow.computerUse.approval.${approval.decision === "always" ? "always" : "never"}`)}
                </span>
              </span>
              <span className="computer-use-approval-controls">
                <Button
                  type="button"
                  className="button"
                  data-iphone-forget={approval.phone_id}
                  aria-label={`${t("settingsWindow.computerUse.forget")} ${approval.name}`}
                  disabled={disabled}
                  onClick={() => forget(approval.phone_id)}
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

/** Set up iPhone…: opens Set Up iPhone (the app action `phone.setupGuide`), the Bluetooth onboarding for a real
 * iPhone. */
function SetupRow({ disabled }: { disabled: boolean }) {
  const store = useStore();
  const labelId = useId();
  return (
    <div className="row" data-iphone-setup="" tabIndex={-1}>
      <div className="row-main">
        <div className="row-label">
          <div className="row-title" id={labelId}>
            {t("settingsWindow.iphoneUse.setup")}
          </div>
          <div className="row-help">{t("settingsWindow.iphoneUse.setup.help")}</div>
        </div>
        <Button
          type="button"
          className="button"
          data-iphone-setup-open=""
          aria-describedby={labelId}
          disabled={disabled}
          onClick={() => void store.runAction("phone.setupGuide", {})}
        >
          {t("settingsWindow.iphoneUse.setup.button")}
        </Button>
      </div>
    </div>
  );
}

export function IPhoneUseCard({ focus = null }: { focus?: string | null }) {
  const store = useStore();
  const { host } = useSettingsState();
  const mode = useRowState(IPHONE_USE_MODE);
  const approvals = host?.iphone_use?.approvals ?? [];
  const forget = (phone: string) => void store.runAction("phone.approval.forget", { phone });
  return (
    <section className="group" data-card="iphone-use" data-iphone-mode-value={String(mode.value ?? "")}>
      <div className="rows">
        <ModePicker focused={focus === IPHONE_USE_MODE} />
        <SetupRow disabled={!mode.connected} />
        <Approvals approvals={approvals} forget={forget} disabled={!mode.connected} />
      </div>
    </section>
  );
}
