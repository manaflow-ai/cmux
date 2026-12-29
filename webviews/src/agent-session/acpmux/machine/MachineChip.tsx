// The composer's machine chip, at the foot of a started chat's composer where the status dot was:
// where the chat runs (this Mac, another device or its Cloud machine) with a state dot, and one menu
// for everything about that machine. Leo, 2026-12-01: "that sort of composer dots button that I
// asked you guys to remove. Like that area is where we can have our machine sort of drop down
// thing", and of another product's: "you couldn't seem to like resize it after the fact, which was
// awkward".
//
// The menu (Austin's and Leo's reference, another product's card; our look): on Cloud the machine
// card (MachineCard.tsx: size, Awake or Asleep, its last load and memory reading; Wake machine
// while asleep); Move to a device, a submenu of the person's devices by name (Move to Cloud on a
// chat on this Mac); Cancel while a move runs; and one muted line when the last move failed, with
// Retry. No sizes or toggles: Leo, 2026-12-01, "keep it more simple ... without bothering about the
// resizing".
//
// Drawing only. Every row is an app action the palette and `cmux` CLI also run: `cloudMove`,
// `cloudBringBack`, `pane.moveToMachine`, `chatMove.cancel`, `chatMove.retry`. On for every started
// chat (Leo, 2026-12-01: "this is not an experiment. dont do off by default").
//
// Session Info's machine row opens this same menu (`trigger="row"`, MachineRowMenu.tsx; Leo, 2026-12-01: "the device
// name section can be like either context menu where it's like the bottom center composer thing"), with the chat's
// place choices (Local, AutoCloud, Cloud) and the plan's gate at its foot.
import { useEffect, useId, useRef } from "react";
import {
  Menu,
  MenuButton,
  MenuItem,
  MenuPopup,
  MenuSeparator,
  Submenu,
  MenuGroup,
  MenuRadioGroup,
  MenuRadioItem,
} from "../../../ui/Menu";
import { Tooltip } from "../../../ui/Tooltip";
import { gateAction } from "../hybrid/blockedAction";
import type { HybridBlocked, HybridPin } from "../hybrid/hybridModel";
import {
  MACHINE_PLACE_HINT_KEYS,
  MACHINE_PLACE_KEYS,
  machinePlaceGate,
  machinePlaceModes,
  machinePlaceOpen,
} from "../hybrid/machinePlace";
import { MACHINE_KIND_LABELS } from "../session-info/environmentSectionModel";
import { ChevronIcon } from "../ComposerPickers";
import { EnvironmentIcon } from "../environmentPickerIcons";
import type { OffloadKind, OffloadReasons } from "../environments";
import type { HeaderMoveTarget } from "../header/headerState";
import { useT, type Translate } from "../i18n";
import type { MachineResources } from "../machineResources";
import type { PlaceState } from "../place/placeModel";
import { refreshCloudMachines, useCloudMachines } from "../cloudMachines";
import { CHAT_COLUMN } from "../modelPickerLayout";
import { peerCloudMachine } from "../peerCloudMachine";
import { useMachineCard, useMachineName } from "../useMachineCard";
import {
  STATE_WORDS,
  anyMachineMenuRow,
  machineChipDot,
  machineChipState,
  machineChipStateWith,
  machineMenuRows,
  machineMoveItems,
  machineWhere,
  moveDestinationName,
  otherMoveTargets,
  shownMachineName,
  type MachineChipState,
  type MachineChipWhere,
  failedLines,
} from "./machineChipModel";
import { runMachineMoveItem } from "./sessionMachineMoves";
import "./machineChip.css";

export type MachineChipActions = {
  move(kind: OffloadKind): void;
  moveTo(id: string): void;
  cancel(): void;
  retry(): void;
};

export type MachineChipProps = {
  /// Where the chat's agent runs as the page knows it (chatMachine.ts); the app's `place` wins.
  machine: MachineChipWhere;
  /// This Mac's name, for Move to <this Mac>.
  localName?: string | undefined;
  place?: PlaceState | undefined;
  /// The machine's last one-minute reading (acpmux's peer health), for the card's meters.
  resources?: MachineResources | undefined;
  /// Whether acpmux currently holds a live link to the machine's peer (false when offline/asleep).
  connected?: boolean | undefined;
  /// Refreshes peer health and tab state when the menu opens.
  onRefresh?: (() => void) | undefined;
  /// The moves the app offers now (`cloudMove`, `cloudBringBack`) and why one would refuse.
  offloads?: readonly OffloadKind[] | undefined;
  offloadReasons?: OffloadReasons | undefined;
  /// Other places the chat can go (Cloud machines, this Mac).
  targets?: readonly HeaderMoveTarget[] | undefined;
  actions: MachineChipActions;
  /// `chip`: the composer's foot. `row`: Session Info's machine row, the same menu opened from the row.
  trigger?: "chip" | "row";
  /// Session Info: the chat's place choices at the menu's foot (`place.modes`), the pick, and the plan's gate.
  choices?: MachineChoices | undefined;
  /// How Session Info's row menu draws its choices (MachineChip.gallery / SessionInfoCloud.gallery compare them).
  chooser?: MachineChooserLook | undefined;
  /// Inline move error from a direct RPC refusal when `place.move` does not carry one.
  moveError?: string | undefined;
};

/// Session Info's machine chooser (Leo, 2026-12-04: "put the good refined one in session info"). With the chat's
/// place choices on the row, the menu is one choice list: picking Cloud is the move (`chatPlace.set`), so there is no
/// separate Move to Cloud or Bring Back row, and the row already names the machine, so there is no name head.
/// `list` (shipped): Local and Cloud with a one-line hint each. `thisMac`: the same, Local named This Mac.
/// `compact`: the names alone.
export type MachineChooserLook = "list" | "thisMac" | "compact";

/// The chat's place choices the menu offers at its foot: Local, AutoCloud, Cloud (`chatPlace.set`).
export type MachineChoices = {
  modes: readonly HybridPin[];
  pin: HybridPin;
  blocked?: HybridBlocked | undefined;
  setPin(pin: HybridPin): void;
  say?: ((text: string) => void) | undefined;
};

/// The machine's name as the chip shows it: its own name, else Cloud or This Mac. Never a raw id
/// (machineChipModel.ts shownMachineName).
function machineName(where: MachineChipWhere, t: Translate): string {
  return shownMachineName(where.name) ?? (where.kind === "cloud" ? t("place.cloud") : t("place.thisMac"));
}

function StateDot({ state }: { state: MachineChipState }) {
  if (state === "ready") return null;
  return <span className="acpmux-machine-chip-dot" data-dot={machineChipDot(state)} aria-hidden="true" />;
}

/// Past this many characters a name may be cut by the menu's width, so its row carries the whole
/// name as a tooltip; a short name gets none (a tooltip that repeats what is fully shown is noise).
const LONG_NAME = 28;

/// A name in the menu: one line, cut with an ellipsis (machineChip.css), the whole name on hover.
function MenuName({ className, children }: { className: string; children: string }) {
  return (
    <Tooltip label={children} side="top" disabled={children.length <= LONG_NAME}>
      <span className={className}>{children}</span>
    </Tooltip>
  );
}

/// A row the app would refuse now: disabled, with why under its title. The reason is the row's
/// second line on every build (the kit's own amber `reason` draws only under an experiment), so a
/// greyed row never leaves the person guessing, and a click never fails with what the menu knew.
function refused(reason: string | undefined): { disabled?: true; subtitle?: string } {
  if (reason === undefined) return {};
  return reason.trim() ? { disabled: true, subtitle: reason } : { disabled: true };
}

/// The chip and its menu, from what the page holds. No state of its own beyond the menu's open state.
export function MachineChipView({
  machine,
  localName,
  place,
  resources,
  connected,
  onRefresh,
  offloads = [],
  offloadReasons = {},
  targets = [],
  actions,
  trigger = "chip",
  choices,
  moveError,
}: MachineChipProps) {
  const t = useT();
  const failedId = useId();
  const retrying = useRef(false);
  const where = machineWhere(place, machine);
  // The name on screen: never a raw id (useMachineName); the id stays for the lookup and the tooltip.
  const shown = useMachineName(where.kind, where.name);
  const name = machineName({ ...where, ...(shown.name ? { name: shown.name } : {}) }, t);
  const id = shown.raw && shown.raw !== name ? shown.raw : undefined;
  const onCloud = where.kind === "cloud";
  // The account's record of the chat's Cloud machine, found by the name the app gave (an id still
  // finds its record; only what is shown is made friendly).
  const listedCloudMachines = useCloudMachines();
  const record = peerCloudMachine(listedCloudMachines, onCloud ? where.name : undefined);
  const state = machineChipStateWith(machineChipState(place), record?.stage);
  const lookup = where.name ?? name;
  // Never show stale pre-sleep meters or report a sleeping/down machine as Awake.
  const asleepOrDown = state === "paused" || state === "leaving" || state === "machineFailed";
  const cardConnected = asleepOrDown ? false : connected !== undefined ? connected : resources ? true : undefined;
  const cardResources = asleepOrDown ? undefined : resources;
  const cardComputer = onCloud
    ? {
        id: lookup,
        label: name,
        kind: "cloud",
        ...(record ? { cloudMachine: record } : {}),
        ...(cardConnected !== undefined ? { connected: cardConnected } : {}),
        ...(cardResources ? { resources: cardResources } : {}),
      }
    : undefined;
  const { card, model: cardModel } = useMachineCard(cardComputer, onCloud);
  const move = place?.move;
  const wordKey = STATE_WORDS[state];
  const word = wordKey ? t(wordKey) : undefined;
  const thisMac = shownMachineName(localName) ?? t("place.thisMac");
  const localCancelTarget = shownMachineName(localName) ?? t("place.local");
  // The person's devices by name: Move to Local first when running remotely, then each other non-local device.
  const localTarget = where.kind !== "local" ? targets.find((target) => target.kind === "local") : undefined;
  const devices = otherMoveTargets(targets, where, name);
  const modes = choices ? machinePlaceModes(choices.modes) : [];
  const row = trigger === "row";
  const showBringBack = offloads.includes("bringBack");
  const showLocalTarget = Boolean(localTarget && !showBringBack);
  const rows = machineMenuRows({
    onCloud,
    move,
    status: place?.status,
    canMoveToCloud: offloads.includes("move"),
    canBringBack: showBringBack || showLocalTarget,
    devices: devices.length,
  });
  const moving = move?.state === "moving" || place?.status?.phase === "moving";
  const rowMoveItems = row
    ? machineMoveItems(
        {
          where,
          shownName: name,
          moving,
          retrying: rows.retry,
          offloads,
          offloadReasons,
          targets,
          cloudMachines: listedCloudMachines,
          choices,
        },
        t,
      )
    : [];
  const inlineMoveError = moveError?.trim() || undefined;
  const rowFailed = rows.failed || inlineMoveError !== undefined;
  const gate = choices && where.kind === "local" ? machinePlaceGate(choices.blocked) : undefined;
  const rowHasActionableBody = rows.cancel || rowMoveItems.length > 0 || rowFailed || rows.retry || gate !== undefined;
  useEffect(() => {
    if (!rows.retry) retrying.current = false;
  }, [rows.retry]);
  const cancelMove =
    move ??
    (place?.status?.phase === "moving"
      ? { to: "", direction: place.status.move?.direction === "to_mac" ? ("toLocal" as const) : ("toCloud" as const) }
      : undefined);
  const label = word ? t("machineChip.labelState", { name, state: word }) : t("machineChip.label", { name });
  // What happened, in plain words (Rust's cause, machineChipModel.ts failedLines), and its detail under it.
  // Gated by `rows.failed` so a prior completed/cancelled `place.move` never shadows `inlineMoveError`.
  const failed =
    rows.failed && move
      ? failedLines(move, { thisMac: row ? localCancelTarget : thisMac, cloud: t("place.cloud") })
      : undefined;
  const failedLine = failed
    ? t(failed.headline.key, failed.headline.params)
    : (inlineMoveError ?? t("machineChip.lastFailedPlain"));
  const failedDetail = failed?.detail ? t(failed.detail.key, failed.detail.params) : undefined;
  const title = id ? `${label}\n${id}` : label;
  // The row draws a head only when it carries a Cloud machine's card (size, Awake, Wake) or when no move rows exist.
  const cardSaysMore =
    card !== undefined &&
    (cardModel?.specs !== undefined || cardModel?.status !== undefined || card.actions.length > 0);
  const showHead = !row || cardSaysMore || !rowHasActionableBody;
  // The row's end word: a move's state, else the machine's OS-neutral kind (Local, SSH, Cloud).
  const end = word ?? t(MACHINE_KIND_LABELS[where.kind]);
  return (
    <Menu
      onOpenChange={(open) => {
        if (!open) return;
        void refreshCloudMachines();
        onRefresh?.();
      }}
    >
      {row ? (
        <MenuButton
          className="acpmux-machine-row"
          label={label}
          title={title}
          data-menu="Machine"
          data-state={state}
          aria-haspopup="menu"
        >
          <span className="acpmux-machine-chip-icon">
            {state === "ready" ? <EnvironmentIcon kind={where.kind} name={name} /> : <StateDot state={state} />}
          </span>
          <span className="acpmux-session-info-row__name">{name}</span>
          <span className="acpmux-session-info-row__end" data-machine-kind={where.kind}>
            {end}
          </span>
          <ChevronIcon />
        </MenuButton>
      ) : (
        <MenuButton
          className="acpmux-machine-chip"
          label={label}
          title={title}
          data-menu="Machine"
          data-state={state}
          aria-haspopup="menu"
        >
          <span className="acpmux-machine-chip-icon">
            {state === "ready" ? <EnvironmentIcon kind={where.kind} name={name} /> : <StateDot state={state} />}
          </span>
          <span className="acpmux-machine-chip-name">{name}</span>
          {word && <span className="acpmux-machine-chip-state">{word}</span>}
          <ChevronIcon />
        </MenuButton>
      )}
      <MenuPopup
        label={label}
        // Session Info's row: the menu opens at the row and covers the rows under it (Share screen, the folder, the
        // branch) on purpose. Leo, 2026-12-05: 'you guys saying "waah overlap" well that's the whole point' /
        // "you might as well just leave it overlapped". Never re-anchor it under the panel or to the left.
        side={row ? "bottom" : "top"}
        align={row ? "end" : "center"}
        {...(!row ? { boundary: CHAT_COLUMN } : {})}
        className="acpmux-quick-menu acpmux-machine-menu"
      >
        {!showHead ? null : card ? (
          <>
            {card.header}
            {card.actions.map((action) => (
              <MenuItem
                key={action.id}
                data-value={`machine-${action.id}`}
                closeOnClick={action.id !== "wake"}
                onSelect={action.run}
              >
                {action.text}
              </MenuItem>
            ))}
          </>
        ) : (
          <div className="acpmux-machine-menu-head">
            <EnvironmentIcon kind={where.kind} name={name} />
            <MenuName className="acpmux-machine-menu-name">{name}</MenuName>
            <StateDot state={state} />
            {word && <span className="acpmux-machine-menu-state">{word}</span>}
          </div>
        )}
        {showHead && (row || anyMachineMenuRow(rows)) && <MenuSeparator />}
        {rows.cancel && cancelMove && (
          <MenuItem data-value="machine-cancel-move" onSelect={actions.cancel}>
            {t("machineChip.cancelMove", {
              to: moveDestinationName(cancelMove, row ? localCancelTarget : thisMac, t("place.cloud")),
            })}
          </MenuItem>
        )}
        {row ? (
          <>
            {rowMoveItems
              .filter((item) => item.group === "primary")
              .map((item) => (
                <MenuItem
                  key={item.id}
                  data-value={`machine-${item.id}`}
                  disabled={item.disabled}
                  {...(item.subtitle ? { subtitle: item.subtitle } : {})}
                  onSelect={() => runMachineMoveItem(item, actions, choices)}
                >
                  <MenuName className="acpmux-machine-menu-row-name">{item.label}</MenuName>
                </MenuItem>
              ))}
            {rowMoveItems.some((item) => item.group === "remote") && (
              <>
                {(rows.cancel || rowMoveItems.some((item) => item.group === "primary")) && <MenuSeparator />}
                <MenuGroup label={t("machineChip.remoteSection")}>
                  {rowMoveItems
                    .filter((item) => item.group === "remote")
                    .map((item) => (
                      <MenuItem
                        key={item.id}
                        data-value={`machine-${item.id}`}
                        disabled={item.disabled}
                        {...(item.subtitle ? { subtitle: item.subtitle } : {})}
                        onSelect={() => runMachineMoveItem(item, actions, choices)}
                      >
                        <MenuName className="acpmux-machine-menu-row-name">{item.label}</MenuName>
                      </MenuItem>
                    ))}
                </MenuGroup>
              </>
            )}
            {!rowHasActionableBody && <p className="acpmux-machine-menu-note">{t("machineChip.nowhere")}</p>}
            {rowFailed && (
              <div className="acpmux-machine-menu-failed" data-cause={move?.failure?.cause}>
                <p id={failedId} className="acpmux-machine-menu-failed-head">
                  {failedLine}
                </p>
                {failedDetail && <p className="acpmux-machine-menu-failed-detail">{failedDetail}</p>}
              </div>
            )}
            {rows.retry && (
              <MenuItem
                data-value="machine-retry-move"
                aria-describedby={rowFailed ? failedId : undefined}
                onSelect={() => {
                  if (retrying.current) return;
                  retrying.current = true;
                  actions.retry();
                }}
              >
                {t("place.move.retry")}
              </MenuItem>
            )}
            {gate && choices && (
              <>
                {(rows.cancel || rowMoveItems.length > 0 || rowFailed || rows.retry) && <MenuSeparator />}
                <MenuItem
                  data-value={`place-gate-${gate.why}`}
                  subtitle={t(gate.note)}
                  onSelect={() => gateAction(gate.why, choices.say)}
                >
                  {t(gate.action)}
                </MenuItem>
              </>
            )}
          </>
        ) : (
          <>
            {rows.toCloud && (
              <MenuItem
                data-value="machine-move-cloud"
                {...refused(offloadReasons.move)}
                onSelect={() => actions.move("move")}
              >
                {t("composer.moveToCloud")}
              </MenuItem>
            )}
            {rows.devices && (
              <Submenu label={t("machineChip.moveToDevice")} popupClassName="acpmux-quick-menu acpmux-machine-menu">
                {showBringBack && (
                  <MenuItem
                    data-value="machine-move-local"
                    {...(offloadReasons.bringBack ? refused(offloadReasons.bringBack) : { subtitle: thisMac })}
                    onSelect={() => actions.move("bringBack")}
                  >
                    <MenuName className="acpmux-machine-menu-row-name">{t("composer.bringBackLocal")}</MenuName>
                  </MenuItem>
                )}
                {showLocalTarget && localTarget && (
                  <MenuItem
                    data-value="machine-move-local"
                    {...(localTarget.reason ? refused(localTarget.reason) : { subtitle: thisMac })}
                    onSelect={() => actions.moveTo(localTarget.id)}
                  >
                    <MenuName className="acpmux-machine-menu-row-name">{t("composer.bringBackLocal")}</MenuName>
                  </MenuItem>
                )}
                {devices.map((target) => {
                  // A device the app would refuse says why; one it would take says its state, if any.
                  const note = refused(target.reason);
                  return (
                    <MenuItem
                      key={target.id}
                      data-value={`machine-move-${target.id}`}
                      {...(note.disabled || !target.status ? note : { subtitle: target.status })}
                      onSelect={() => actions.moveTo(target.id)}
                    >
                      <MenuName className="acpmux-machine-menu-row-name">
                        {shownMachineName(target.label) ?? t("place.cloud")}
                      </MenuName>
                    </MenuItem>
                  );
                })}
              </Submenu>
            )}
            {rows.nowhere && <p className="acpmux-machine-menu-note">{t("machineChip.nowhere")}</p>}
            {rows.failed && (
              // The whole reason, wrapped (machineChip.css), and its detail under it: never cut mid-word.
              // Shown only while the tab's last move is the failed one, so the next move that goes through clears it.
              // Its headline is linked to Retry for VoiceOver (aria-describedby).
              <div className="acpmux-machine-menu-failed" data-cause={move?.failure?.cause}>
                <p id={failedId} className="acpmux-machine-menu-failed-head">
                  {failedLine}
                </p>
                {failedDetail && <p className="acpmux-machine-menu-failed-detail">{failedDetail}</p>}
              </div>
            )}
            {rows.retry && (
              <MenuItem
                data-value="machine-retry-move"
                aria-describedby={rows.failed ? failedId : undefined}
                onSelect={() => {
                  if (retrying.current) return;
                  retrying.current = true;
                  actions.retry();
                }}
              >
                {t("place.move.retry")}
              </MenuItem>
            )}
            {choices && modes.length > 0 && (
              <>
                <MenuSeparator />
                <MenuGroup label={t("place.label")}>
                  <MenuRadioGroup value={choices.pin} onValueChange={(next) => choices.setPin(next as HybridPin)}>
                    {modes.map((mode) => (
                      <MenuRadioItem
                        key={mode}
                        value={mode}
                        closeOnClick
                        disabled={!machinePlaceOpen(mode, choices.blocked)}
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
                </MenuGroup>
                {gate && (
                  <MenuItem
                    data-value={`place-gate-${gate.why}`}
                    subtitle={t(gate.note)}
                    onSelect={() => gateAction(gate.why, choices.say)}
                  >
                    {t(gate.action)}
                  </MenuItem>
                )}
              </>
            )}
          </>
        )}
      </MenuPopup>
    </Menu>
  );
}
