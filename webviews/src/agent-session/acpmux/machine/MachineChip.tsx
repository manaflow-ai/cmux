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
import { memo, useEffect, useId, useMemo, useRef } from "react";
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
import { EnvironmentIcon } from "../EnvironmentPicker";
import type { OffloadKind, OffloadReasons } from "../environments";
import { useHeaderState, type HeaderMoveTarget } from "../header/headerState";
import { useT, type Translate } from "../i18n";
import type { MachineResources } from "../machineResources";
import type { PlaceState } from "../place/placeModel";
import { refreshCloudMachines, useCloudMachines } from "../cloudMachines";
import { CHAT_COLUMN } from "../modelPickerLayout";
import { SESSION_INFO } from "../session-info/sessionInfoSelectors";
import { peerCloudMachine } from "../peerCloudMachine";
import type { PlaceClaims } from "../place/usePlace";
import { useMachineCard, useMachineName } from "../useMachineCard";
import {
  STATE_WORDS,
  anyMachineMenuRow,
  machineChipDot,
  machineChipState,
  machineChipStateWith,
  machineMenuRows,
  machineWhere,
  moveDestinationName,
  otherMoveTargets,
  shownMachineName,
  type MachineChipState,
  type MachineChipWhere,
  failedLines,
} from "./machineChipModel";
import { machineChipActions } from "./machineChipActions";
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

/// Session Info's one choice list: Local and Cloud (AutoCloud when offered), the current one checked, a one-line hint
/// under each unless `compact`. A pick is `chatPlace.set`, the app's move. While a move runs, only the current choice
/// stays open (the move's Cancel sits above the list); a plan's gate leaves Local open.
function MachineChoiceList({
  choices,
  modes,
  look,
  moving,
  refusals,
  label,
  choiceLabel,
  hint,
}: {
  choices: MachineChoices;
  modes: readonly HybridPin[];
  look: MachineChooserLook;
  moving: boolean;
  /// Why the app would refuse a choice's move now (the old Move to Cloud and Bring Back rows' reasons): greyed, with
  /// the reason as its line, never a click that fails with what the menu knew.
  refusals: Partial<Record<HybridPin, string>>;
  label: string;
  choiceLabel(mode: HybridPin): string;
  hint(mode: HybridPin): string;
}) {
  return (
    <div role="group" aria-label={label} className="acpmux-machine-choices" data-look={look}>
      <MenuRadioGroup
        value={choices.pin}
        onValueChange={(next) => next !== choices.pin && choices.setPin(next as HybridPin)}
      >
        {modes.map((mode) => {
          const refusal = mode === choices.pin ? undefined : refusals[mode];
          const line = refusal?.trim() ? refusal : look !== "compact" ? hint(mode) : undefined;
          return (
            <MenuRadioItem
              key={mode}
              value={mode}
              closeOnClick
              disabled={
                !machinePlaceOpen(mode, choices.blocked) || (moving && mode !== choices.pin) || refusal !== undefined
              }
              data-value={`place-${mode}`}
            >
              <span className="ui-menu-text">
                <span className="ui-menu-label">{choiceLabel(mode)}</span>
                {line && (
                  <span className="ui-menu-subtitle" data-popup-detail="">
                    {line}
                  </span>
                )}
              </span>
            </MenuRadioItem>
          );
        })}
      </MenuRadioGroup>
    </div>
  );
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
  chooser = "list",
}: MachineChipProps) {
  const t = useT();
  const failedId = useId();
  const retrying = useRef(false);
  const rowButton = useRef<HTMLButtonElement | null>(null);
  const where = machineWhere(place, machine);
  // The name on screen: never a raw id (useMachineName); the id stays for the lookup and the tooltip.
  const shown = useMachineName(where.kind, where.name);
  const name = machineName({ ...where, ...(shown.name ? { name: shown.name } : {}) }, t);
  const id = shown.raw && shown.raw !== name ? shown.raw : undefined;
  const onCloud = where.kind === "cloud";
  // The account's record of the chat's Cloud machine, found by the name the app gave (an id still
  // finds its record; only what is shown is made friendly).
  const record = peerCloudMachine(useCloudMachines(), onCloud ? where.name : undefined);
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
  // The person's devices by name: this Mac (Bring Back) first, then each other non-local device.
  const devices = otherMoveTargets(targets, where, name);
  const modes = choices ? machinePlaceModes(choices.modes) : [];
  const row = trigger === "row";
  // Session Info's chooser: the choices are the moves. Cloud is Move to Cloud and Local is Bring Back, so neither
  // is offered twice; other devices by name keep their submenu.
  const chooserOn = row && choices !== undefined && modes.length > 0;
  const choiceMoves = {
    toCloud: chooserOn && modes.includes("cloud"),
    bringBack: chooserOn && modes.includes("local"),
  };
  const rows = machineMenuRows({
    onCloud,
    move,
    status: place?.status,
    canMoveToCloud: offloads.includes("move") && !choiceMoves.toCloud,
    canBringBack: offloads.includes("bringBack") && !choiceMoves.bringBack,
    devices: devices.length,
  });
  const showBringBack = offloads.includes("bringBack") && !choiceMoves.bringBack;
  // On Cloud with Local among the choices, "no device to move to" is not true: Local is one.
  if (chooserOn && choiceMoves.bringBack) rows.nowhere = false;
  const moving = move?.state === "moving" || place?.status?.phase === "moving";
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
  const failed = move && failedLines(move, { thisMac, cloud: t("place.cloud") });
  const failedLine = failed ? t(failed.headline.key, failed.headline.params) : t("machineChip.lastFailedPlain");
  const failedDetail = failed?.detail ? t(failed.detail.key, failed.detail.params) : undefined;
  const title = id ? `${label}\n${id}` : label;
  const gate = choices ? machinePlaceGate(choices.blocked) : undefined;
  // The chooser draws a head only when it carries more than the row does: a Cloud machine's card (size, Awake, Wake).
  // A card that knows only the name would repeat the row, so it draws only with a size, a state or Wake.
  const cardSaysMore =
    card !== undefined &&
    (cardModel?.specs !== undefined || cardModel?.status !== undefined || card.actions.length > 0);
  const showHead = !chooserOn || cardSaysMore;
  const choiceLabel = (mode: HybridPin) =>
    chooser === "thisMac" && mode === "local" ? t("place.thisMac") : t(MACHINE_PLACE_KEYS[mode]);
  // The row's end word: a move's state, else the chat's place when it offers the choices, else the machine's kind.
  const end = word ?? (choices && modes.length > 0 ? choiceLabel(choices.pin) : t(MACHINE_KIND_LABELS[where.kind]));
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
          buttonRef={rowButton}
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
        side={row ? "bottom" : "top"}
        align={row ? "end" : "center"}
        // Session Info's row: the menu hangs under the whole panel, at its trailing edge, so it covers none of the
        // rows behind it (Share screen, the folder, the branch) the way a menu under the row did. Leo, 2026-12-05,
        // on the one-list chooser: "i think those are actually kind of fine? we can fix forwrd".
        {...(row ? { anchor: () => rowButton.current?.closest(SESSION_INFO) ?? rowButton.current } : {})}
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
        {showHead && anyMachineMenuRow(rows) && <MenuSeparator />}
        {rows.cancel && cancelMove && (
          <MenuItem data-value="machine-cancel-move" onSelect={actions.cancel}>
            {t("machineChip.cancelMove", { to: moveDestinationName(cancelMove, thisMac, t("place.cloud")) })}
          </MenuItem>
        )}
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
                {...refused(offloadReasons.bringBack)}
                onSelect={() => actions.move("bringBack")}
              >
                <MenuName className="acpmux-machine-menu-row-name">{thisMac}</MenuName>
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
            {(!chooserOn || showHead || anyMachineMenuRow(rows)) && <MenuSeparator />}
            {chooserOn ? (
              <MachineChoiceList
                choices={choices}
                modes={modes}
                look={chooser}
                moving={moving}
                refusals={{
                  ...(!onCloud && offloadReasons.move !== undefined ? { cloud: offloadReasons.move } : {}),
                  ...(onCloud && offloadReasons.bringBack !== undefined ? { local: offloadReasons.bringBack } : {}),
                }}
                label={t("place.label")}
                choiceLabel={choiceLabel}
                hint={(mode) => t(MACHINE_PLACE_HINT_KEYS[mode])}
              />
            ) : (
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
            )}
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
      </MenuPopup>
    </Menu>
  );
}

/// The chip in the composer's foot: nothing until the chat has started.
function MachineChipMount({
  session,
  kind,
  name,
  localName,
  ramFreeGB,
  ramTotalGB,
  diskFreeGB,
  diskTotalGB,
  load1,
  cores,
  connected,
  summaryKnown = true,
  onRefresh,
  offloads,
  offloadReasons,
  onOffload,
  onMoveTo,
  say,
  claims,
}: {
  session: string | undefined;
  /// Where the chat's agent runs (chatMachine.ts), as primitives so a token's render keeps the memo.
  kind: MachineChipWhere["kind"];
  name?: string | undefined;
  localName?: string | undefined;
  /// The machine's last reading (acpmux peer health), as primitives for the same reason.
  ramFreeGB?: number | undefined;
  ramTotalGB?: number | undefined;
  diskFreeGB?: number | undefined;
  diskTotalGB?: number | undefined;
  load1?: number | undefined;
  cores?: number | undefined;
  /// Whether acpmux holds a live link to the peer (false when disconnected/asleep).
  connected?: boolean | undefined;
  /// False while a reopened chat's summary has not arrived yet, avoiding a brief "This Mac" flash.
  summaryKnown?: boolean | undefined;
  /// Refreshes peer health and tab state when the menu opens.
  onRefresh?: (() => void) | undefined;
  offloads?: readonly OffloadKind[] | undefined;
  offloadReasons?: OffloadReasons | undefined;
  onOffload?: ((kind: OffloadKind) => void) | undefined;
  onMoveTo?: ((id: string) => void) | undefined;
  say?: (text: string) => void;
  claims?: () => PlaceClaims;
}) {
  const { place, moveTargets } = useHeaderState();
  const machine = useMemo<MachineChipWhere>(() => ({ kind, ...(name ? { name } : {}) }), [kind, name]);
  const resources = useMemo<MachineResources | undefined>(
    () =>
      ramFreeGB !== undefined && cores !== undefined
        ? {
            ramFreeGB,
            ...(ramTotalGB !== undefined ? { ramTotalGB } : {}),
            ...(diskFreeGB !== undefined ? { diskFreeGB } : {}),
            ...(diskTotalGB !== undefined ? { diskTotalGB } : {}),
            // Omit the load meter (cores: 0) when load1 is missing rather than fabricating 0/N cores busy.
            cores: load1 !== undefined ? cores : 0,
            coresBusy: load1 !== undefined ? Math.round(load1) : 0,
            ...(load1 !== undefined ? { load1 } : {}),
            busy: false,
            lowMemory: false,
          }
        : undefined,
    [ramFreeGB, ramTotalGB, diskFreeGB, diskTotalGB, load1, cores],
  );
  const actions = useMemo(
    () =>
      session
        ? machineChipActions(
            session,
            (move) => onOffload?.(move),
            (id) => onMoveTo?.(id),
            say,
            claims,
          )
        : undefined,
    [session, onOffload, onMoveTo, say, claims],
  );
  if (!actions) return null;
  const activePlace = place && (!place.move?.session || place.move.session === session) ? place : undefined;
  if (!summaryKnown && !activePlace) return null;
  return (
    <MachineChipView
      machine={machine}
      localName={localName}
      place={activePlace}
      resources={resources}
      connected={connected}
      onRefresh={onRefresh}
      offloads={offloads}
      offloadReasons={offloadReasons}
      targets={onMoveTo ? moveTargets : []}
      actions={actions}
    />
  );
}

/// Drawn again only when its props change: the composer renders on every streamed token.
export const MachineChip = memo(MachineChipMount);
