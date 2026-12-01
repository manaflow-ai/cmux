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
import { memo, useMemo } from "react";
import { Menu, MenuButton, MenuItem, MenuPopup, MenuSeparator, Submenu } from "../../../ui/Menu";
import { Tooltip } from "../../../ui/Tooltip";
import { ChevronIcon } from "../ComposerPickers";
import { EnvironmentIcon } from "../EnvironmentPicker";
import type { OffloadKind, OffloadReasons } from "../environments";
import { useHeaderState, type HeaderMoveTarget } from "../header/headerState";
import { useT, type Translate } from "../i18n";
import type { MachineResources } from "../machineResources";
import type { PlaceState } from "../place/placeModel";
import { placeActions, type PlaceClaims } from "../place/usePlace";
import { useMachineCard } from "../useMachineCard";
import {
  STATE_WORDS,
  machineChipDot,
  machineChipState,
  machineWhere,
  type MachineChipState,
  type MachineChipWhere,
} from "./machineChipModel";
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
  /// The moves the app offers now (`cloudMove`, `cloudBringBack`) and why one would refuse.
  offloads?: readonly OffloadKind[] | undefined;
  offloadReasons?: OffloadReasons | undefined;
  /// Other places the chat can go (Cloud machines, this Mac).
  targets?: readonly HeaderMoveTarget[] | undefined;
  actions: MachineChipActions;
};

function machineName(where: MachineChipWhere, t: Translate): string {
  if (where.name) return where.name;
  return where.kind === "cloud" ? t("place.cloud") : t("place.thisMac");
}

function StateDot({ state }: { state: MachineChipState }) {
  return <span className="acpmux-machine-chip-dot" data-dot={machineChipDot(state)} aria-hidden="true" />;
}

/// The chip and its menu, from what the page holds. No state of its own beyond the menu's open state.
export function MachineChipView({
  machine,
  localName,
  place,
  resources,
  offloads = [],
  offloadReasons = {},
  targets = [],
  actions,
}: MachineChipProps) {
  const t = useT();
  const where = machineWhere(place, machine);
  const state = machineChipState(place);
  const name = machineName(where, t);
  const onCloud = where.kind === "cloud";
  const { card } = useMachineCard(
    onCloud
      ? { id: name, label: name, kind: "cloud", ...(resources ? { resources, connected: true } : {}) }
      : undefined,
    onCloud,
  );
  const move = place?.move;
  const moving = move?.state === "moving";
  const stopped = move?.state === "failed";
  const word = state === "ready" ? undefined : t(STATE_WORDS[state]);
  const thisMac = localName || t("place.thisMac");
  // The person's devices by name: this Mac (Bring Back) first, then each other Cloud machine.
  const devices = targets.filter(
    (target) => target.kind === "cloud" && target.id !== where.name && target.label !== where.name,
  );
  const bringBack = offloads.includes("bringBack");
  const label = word ? t("machineChip.labelState", { name, state: word }) : t("machineChip.label", { name });
  const failedLine = move?.reason
    ? t("machineChip.lastFailed", { reason: move.reason })
    : t("machineChip.lastFailedPlain");
  return (
    <Menu>
      <MenuButton
        className="acpmux-machine-chip"
        label={label}
        title={label}
        data-menu="Machine"
        data-state={state}
        aria-haspopup="menu"
      >
        <span className="acpmux-machine-chip-icon">
          <EnvironmentIcon kind={where.kind} name={name} />
          <StateDot state={state} />
        </span>
        <span className="acpmux-machine-chip-name">{name}</span>
        {word && <span className="acpmux-machine-chip-state">{word}</span>}
        <ChevronIcon />
      </MenuButton>
      <MenuPopup label={label} side="top" align="center" className="acpmux-quick-menu acpmux-machine-menu">
        {card ? (
          <>
            {card.header}
            {card.actions.map((action) => (
              <MenuItem key={action.id} data-value={`machine-${action.id}`} onSelect={action.run}>
                {action.text}
              </MenuItem>
            ))}
          </>
        ) : (
          <div className="acpmux-machine-menu-head">
            <EnvironmentIcon kind={where.kind} name={name} />
            <span className="acpmux-machine-menu-name">{name}</span>
            <StateDot state={state} />
            {word && <span className="acpmux-machine-menu-state">{word}</span>}
          </div>
        )}
        <MenuSeparator />
        {moving && move.canCancel && (
          <MenuItem data-value="machine-cancel-move" onSelect={actions.cancel}>
            {t("machineChip.cancelMove", { to: move.to || name })}
          </MenuItem>
        )}
        {!moving && !(stopped && move.canRetry) && !onCloud && offloads.includes("move") && (
          <MenuItem
            data-value="machine-move-cloud"
            disabled={offloadReasons.move !== undefined}
            {...(offloadReasons.move ? { reason: offloadReasons.move } : {})}
            onSelect={() => actions.move("move")}
          >
            {t("composer.moveToCloud")}
          </MenuItem>
        )}
        {!moving && onCloud && (bringBack || devices.length > 0) && (
          <Submenu label={t("machineChip.moveToDevice")} popupClassName="acpmux-quick-menu">
            {bringBack && (
              <MenuItem
                data-value="machine-move-local"
                disabled={offloadReasons.bringBack !== undefined}
                {...(offloadReasons.bringBack ? { reason: offloadReasons.bringBack } : {})}
                onSelect={() => actions.move("bringBack")}
              >
                {thisMac}
              </MenuItem>
            )}
            {devices.map((target) => (
              <MenuItem
                key={target.id}
                data-value={`machine-move-${target.id}`}
                disabled={target.reason !== undefined}
                {...(target.reason ? { reason: target.reason } : {})}
                onSelect={() => actions.moveTo(target.id)}
              >
                {target.label}
              </MenuItem>
            ))}
          </Submenu>
        )}
        {stopped && (
          <>
            {/* One line, cut with an ellipsis (machineChip.css); the whole reason is its tooltip and, for
                VoiceOver, its text. Shown only while the tab's last move is the failed one, so the next
                move that goes through clears it. */}
            <Tooltip label={failedLine} side="top">
              <p className="acpmux-machine-menu-failed">{failedLine}</p>
            </Tooltip>
            {move.canRetry && (
              <MenuItem data-value="machine-retry-move" onSelect={actions.retry}>
                {t("place.move.retry")}
              </MenuItem>
            )}
          </>
        )}
      </MenuPopup>
    </Menu>
  );
}

/// The calls the chip's rows make, bound to the chat. The moves are the composer's own (`onOffload`,
/// `onMoveTo`); a refused Cancel or Retry says its plain error in `say`.
function machineChipActions(
  session: string,
  move: (kind: OffloadKind) => void,
  moveTo: (id: string) => void,
  say?: (text: string) => void,
  claims?: () => PlaceClaims,
): MachineChipActions {
  const place = placeActions(session, say, claims);
  return { move, moveTo, cancel: place.cancel, retry: place.retry };
}

/// The chip in the composer's foot: nothing until the chat has started.
function MachineChipMount({
  session,
  kind,
  name,
  localName,
  ramFreeGB,
  load1,
  cores,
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
  load1?: number | undefined;
  cores?: number | undefined;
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
            cores,
            coresBusy: Math.round(load1 ?? 0),
            ...(load1 !== undefined ? { load1 } : {}),
            busy: false,
            lowMemory: false,
          }
        : undefined,
    [ramFreeGB, load1, cores],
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
  return (
    <MachineChipView
      machine={machine}
      localName={localName}
      place={place && (!place.move?.session || place.move.session === session) ? place : undefined}
      resources={resources}
      offloads={offloads}
      offloadReasons={offloadReasons}
      targets={onMoveTo ? moveTargets : []}
      actions={actions}
    />
  );
}

/// Drawn again only when its props change: the composer renders on every streamed token.
export const MachineChip = memo(MachineChipMount);
