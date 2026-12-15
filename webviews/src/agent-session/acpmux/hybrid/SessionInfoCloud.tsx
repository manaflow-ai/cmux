// Session Info's cloud controls (RFD 0078), in the place the Remote Control row had (Leo,
// 2026-11-23: "we can replace that area with our cloud... paradigms"). Remote Control stays one
// app-wide switch in Settings; a chat no longer shows it. Rows of the Environment list: Keep
// Running (the same switch as the composer's cloud button, with the plan's slots) and, in the
// `where` look, where the chat is allowed to run.
import { gatedPlaceModes } from "../autoCloudLab";
import { useAutoCloudLab } from "../chatDisplay";
import { useT } from "../i18n";
import { Icon } from "../icons/Icon";
import { rowIconSize } from "../icons/iconSize";
import { Button } from "../../../ui/Button";
import { Switch } from "../../../ui/Switch";
import { Menu, MenuButton, MenuItem, MenuPopup, MenuRadioGroup, MenuRadioItem, MenuSeparator } from "../../../ui/Menu";
import { WithFacts } from "../chips/FactsHoverCard";
import { MoveProgress } from "../place/MoveProgress";
import type { MoveView } from "../place/placeModel";
import { KeepRunningCount } from "../keep-count/KeepRunningCount";
import type { KeepCount } from "../keep-count/keepCount";
import { gateAction } from "./blockedAction";
import { CloudToggle } from "./CloudToggle";
import type { HybridBlocked, HybridLook, HybridPin, HybridView } from "./hybridModel";
import {
  MACHINE_PLACE_HINT_KEYS,
  MACHINE_PLACE_KEYS,
  machinePlaceGate,
  machinePlaceModes,
  machinePlaceOpen,
  type MachinePlaceLook,
} from "./machinePlace";
import "./cloudToggle.css";

const ROW_ICON = rowIconSize(12);

/// `switch`: one row, a switch (as Remote Control's was). `where`: the switch and a second row that
/// picks where the chat may run. `button`: one row whose control is the composer's cloud button.
export type SessionInfoCloudLook = "switch" | "where" | "button";

export type SessionInfoCloudControl = {
  view: HybridView;
  /// The validated Rust count, only while the keep-running-count experiment is on and its native
  /// reply is valid. Absent keeps the established `hybrid.slots` row.
  keepCount?: KeepCount;
  /// Absent while high priority has no wire: the Keep Running row is not drawn.
  setLit?(on: boolean): void;
  setPin(pin: HybridPin): void;
  /// AutoCloud's choices for the machine row (`place.modes`): with them, Session Info's top row, the
  /// chat's machine, is where the chat's place is picked (Leo, 2026-11-29: "the toggle for moving
  /// chats from local to autocloud/forced cloud should be near the top in session info"), and the
  /// Runs On row below is not drawn. Absent while the app offers no choices: the rows are as they were.
  modes?: readonly HybridPin[];
  /// Why Cloud and AutoCloud cannot be picked now (Rust `priority::control`'s `blocked`: signed out, or a plan
  /// that keeps no chat in Cloud). Local stays open; the row says why and offers the way in (Leo, 2026-11-29:
  /// "obviously these features can only be enabled if you have a subscription with us").
  blocked?: HybridBlocked;
  /// The chat's move under way or just stopped (`place.move`): the same state the composer's machine chip and
  /// move dock read, never a second copy. Its Cancel and Retry are the app's `chatMove.cancel` and `chatMove.retry`.
  move?: MoveView;
  cancel?(): void;
  retry?(): void;
  /// Says a refused Subscribe in the pane.
  say?(text: string): void;
};

/// Session Info's machine area under its row: the subscription gate's line, then the chat's move as the composer
/// shows it (MoveProgress `line`: the step and Cancel while it runs, the plain failure, "Still running on ...", and
/// Retry once it stopped). Nothing while there is neither.
/// `moveLine` false: the row above is the machine chip's own menu (MachineRowMenu), whose end word already says the
/// move's state (Copying, Failed) and whose menu holds Cancel and Retry, so no progress line is drawn under it.
export function MachinePlaceStatus({
  control,
  moveLine = true,
  gateLine = true,
}: {
  control: SessionInfoCloudControl;
  moveLine?: boolean;
  /// The gate's line (what a move to Cloud needs); none where the row offers no move.
  gateLine?: boolean;
}) {
  const t = useT();
  const gate = gateLine ? machinePlaceGate(control.blocked) : undefined;
  const move = control.move;
  return (
    <>
      {gate && (
        <li className="acpmux-session-info-note acpmux-machine-place-gate" data-gate={gate.why}>
          <span>{t(gate.note)}</span>
          <Button bare className="acpmux-session-info-link" onClick={() => gateAction(gate.why, control.say)}>
            {t(gate.action)}
          </Button>
        </li>
      )}
      {move && moveLine && (
        <li className="acpmux-session-info-row acpmux-machine-place-move" data-move={move.state}>
          <MoveProgress move={move} look="line" onCancel={() => control.cancel?.()} onRetry={() => control.retry?.()} />
        </li>
      )}
    </>
  );
}

const PINS = ["local", "auto", "cloud"] as const;
const PIN_KEYS = { auto: "composer.auto", cloud: "hybrid.pin.cloud", local: "hybrid.pin.local" } as const;
// A short hint under each choice: what happens to the chat when this Mac sleeps.
const PIN_HINT_KEYS = {
  local: "hybrid.pin.local.hint",
  auto: "hybrid.pin.auto.hint",
  cloud: "hybrid.pin.cloud.hint",
} as const;

/// The choice drawn at the machine row's end, or under it (`stacked`). A pick runs `setPin`, which
/// is `chatPlace.set`: the app moves the chat the way `cmux move` does. Drawing only.
export function MachinePlace({
  control,
  look = "menu",
}: {
  control: SessionInfoCloudControl;
  look?: MachinePlaceLook;
}) {
  const t = useT();
  const modes = machinePlaceModes(control.modes ?? []);
  const pin = control.view.pin;
  const label = t("place.label");
  const gate = machinePlaceGate(control.blocked);
  if (look === "menu")
    return (
      <Menu>
        <MenuButton
          className="acpmux-session-info-link acpmux-session-info-row__end acpmux-machine-place"
          data-menu="MachinePlace"
          label={label}
        >
          {t(MACHINE_PLACE_KEYS[pin])}
          <Icon name="disclosure.expanded" size={rowIconSize(10)} />
        </MenuButton>
        <MenuPopup align="end" label={label} className="acpmux-menu acpmux-picker-menu acpmux-hybrid-pin-menu">
          <MenuRadioGroup value={pin} onValueChange={(next) => control.setPin(next as HybridPin)}>
            {modes.map((mode) => (
              <MenuRadioItem
                key={mode}
                value={mode}
                closeOnClick
                disabled={!machinePlaceOpen(mode, control.blocked)}
                data-value={`place-${mode}`}
              >
                <span className="ui-menu-text">
                  <span className="ui-menu-label">{t(MACHINE_PLACE_KEYS[mode])}</span>
                  <span className="ui-menu-subtitle" data-popup-detail="">
                    {t(MACHINE_PLACE_HINT_KEYS[mode])}
                  </span>
                </span>
              </MenuRadioItem>
            ))}
          </MenuRadioGroup>
          {gate && (
            <>
              <MenuSeparator />
              <MenuItem
                data-value={`place-gate-${gate.why}`}
                subtitle={t(gate.note)}
                onSelect={() => gateAction(gate.why, control.say)}
              >
                {t(gate.action)}
              </MenuItem>
            </>
          )}
        </MenuPopup>
      </Menu>
    );
  return (
    <div
      className="acpmux-machine-place-seg"
      data-look={look}
      data-testid="session-info-machine-place"
      role="radiogroup"
      aria-label={label}
    >
      {modes.map((mode) => (
        <WithFacts key={mode} facts={[{ value: t(MACHINE_PLACE_HINT_KEYS[mode]) }]}>
          {(facts) => (
            <Button
              bare
              {...facts}
              // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- a segmented control's button radios, as PlaceControl's
              role="radio"
              aria-checked={pin === mode}
              data-on={pin === mode ? "true" : undefined}
              data-value={`place-${mode}`}
              disabled={!machinePlaceOpen(mode, control.blocked)}
              className="acpmux-machine-place-segbtn"
              onClick={() => pin !== mode && control.setPin(mode)}
            >
              {t(MACHINE_PLACE_KEYS[mode])}
            </Button>
          )}
        </WithFacts>
      ))}
    </div>
  );
}

export function SessionInfoCloudRows({
  control,
  look = "where",
  toggleLook = "rainbow",
  runsOn = true,
}: {
  control: SessionInfoCloudControl;
  look?: SessionInfoCloudLook;
  toggleLook?: HybridLook;
  /// Whether Runs On's menu (Local, Auto, Cloud: a move of the chat) is drawn.
  runsOn?: boolean;
}) {
  const t = useT();
  const { view } = control;
  const on = view.lit || view.waiting === true;
  const name = t("hybrid.keepRunning");
  const help = view.waiting ? t("hybrid.waiting") : t(view.lit ? "hybrid.keepRunning.help" : "hybrid.auto.help");
  const count = t("hybrid.slots", { used: view.used, total: view.total });
  const setLit = control.setLit;
  // Runs On's choices come from the app's offered list. AutoCloud is a normal placement choice.
  const pins = gatedPlaceModes(PINS, useAutoCloudLab());
  return (
    <>
      {setLit &&
        (control.keepCount ? (
          <li className="acpmux-session-info-row acpmux-hybrid-row" data-testid="session-info-keep-running">
            <Icon name="cloud" size={ROW_ICON} row fit />
            <KeepRunningCount
              count={control.keepCount}
              look={look === "button" ? "inline" : "stack"}
              on={on}
              onChange={setLit}
            />
          </li>
        ) : (
          <li className="acpmux-session-info-row acpmux-hybrid-row" data-testid="session-info-keep-running">
            <Icon name="cloud" size={ROW_ICON} row fit />
            {look === "button" ? (
              <>
                <span className="acpmux-session-info-row__name">{name}</span>
                <span className="acpmux-hybrid-row__count">{count}</span>
                <CloudToggle view={view} look={toggleLook} form="icon" onChange={setLit} />
              </>
            ) : (
              <WithFacts facts={[{ value: help }]}>
                {(facts) => (
                  <label {...facts} className="acpmux-session-info-switch">
                    <span className="acpmux-session-info-row__name">{name}</span>
                    <span className="acpmux-hybrid-row__count">{count}</span>
                    <Switch
                      className="acpmux-session-info-switch__input"
                      size="md"
                      aria-label={name}
                      checked={on}
                      onCheckedChange={setLit}
                    />
                  </label>
                )}
              </WithFacts>
            )}
          </li>
        ))}
      {runsOn && (look === "where" || !setLit) && !control.modes?.length && (
        // The row itself opens the menu, as the Environment list's other action rows (the folder,
        // Share Screen) are whole-row buttons; the choice is its muted end value, as the machine
        // row's kind (cmux#56150: a ghost pill here drew WebKit's bezel, the pane has no ui.css).
        <li data-testid="session-info-runs-on">
          <Menu>
            <MenuButton
              className="acpmux-session-info-row acpmux-session-info-row--button acpmux-hybrid-row"
              data-menu="RunsOn"
            >
              <Icon name="cloud" size={ROW_ICON} row fit />
              <span className="acpmux-session-info-row__name">{t("hybrid.pin")}</span>
              <span className="acpmux-session-info-row__end acpmux-hybrid-where">{t(PIN_KEYS[view.pin])}</span>
            </MenuButton>
            {/* The row's drop-down, its end on the row's end: each choice with a short hint under
                its name, the check a trailing mark (cloudToggle.css). acpmux-picker-menu lets the
                positioner place it; bare acpmux-menu keeps the composer's absolute rule, and the
                pane's edge cut the menu off. */}
            <MenuPopup
              align="end"
              label={t("hybrid.pin")}
              className="acpmux-menu acpmux-picker-menu acpmux-hybrid-pin-menu"
            >
              <MenuRadioGroup value={view.pin} onValueChange={(next) => control.setPin(next as HybridPin)}>
                {pins.map((pin) => (
                  <MenuRadioItem key={pin} value={pin} closeOnClick>
                    <span className="ui-menu-text">
                      <span className="ui-menu-label">{t(PIN_KEYS[pin])}</span>
                      {/* data-popup-detail: the native popup host draws a dash before it, not "AutoMoves". */}
                      <span className="ui-menu-subtitle" data-popup-detail="">
                        {t(PIN_HINT_KEYS[pin])}
                      </span>
                    </span>
                  </MenuRadioItem>
                ))}
              </MenuRadioGroup>
            </MenuPopup>
          </Menu>
        </li>
      )}
    </>
  );
}
