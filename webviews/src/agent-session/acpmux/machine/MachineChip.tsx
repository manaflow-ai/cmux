// The composer's machine chip, at the foot of a started chat's composer where the status dot was:
// where the chat runs (this Mac, another device or its Cloud machine) with a state dot, and one menu
// for everything about that machine. Leo, 2026-12-01: "that sort of composer dots button that I
// asked you guys to remove. Like that area is where we can have our machine sort of drop down
// thing", and of another product's: "you couldn't seem to like resize it after the fact, which was
// awkward".
//
// The menu: the machine's card on Cloud (MachineCard.tsx: size, Awake or Asleep, its last readings,
// Wake machine); Move to Cloud, Move to This Mac or another device; a move's Cancel or Retry while it
// runs or after it stopped; Resize (the sizes the app offers, the current one checked, one Cloud
// cannot give greyed with why); and the toggles the app offers (resize automatically, pause when
// idle, the agent resident on its home machine).
//
// Drawing only. Every row is an app action the palette and `cmux` CLI also run: `cloudMove`,
// `cloudBringBack`, `pane.moveToMachine`, `chatMove.cancel`, `chatMove.retry`, and the machine's
// `chatMachine.resize` and `chatMachine.toggle`, which only draw when the app's `place.machine` offers
// them. Behind Settings > Experiments > Machine Chip (`experiments.composerMachineChip`), off by default.
import { memo, useMemo } from "react";
import { useExperimentSwitch } from "../../../experiments/switches";
import {
  Menu,
  MenuButton,
  MenuCheckboxItem,
  MenuGroup,
  MenuItem,
  MenuPopup,
  MenuRadioGroup,
  MenuRadioItem,
  MenuSeparator,
  Submenu,
} from "../../../ui/Menu";
import { callNative } from "../callNative";
import { sayActionRefusal } from "../actionRefusal";
import { ChevronIcon } from "../ComposerPickers";
import { EnvironmentIcon } from "../EnvironmentPicker";
import type { OffloadKind, OffloadReasons } from "../environments";
import { useHeaderState, type HeaderMoveTarget } from "../header/headerState";
import { translate, useT, type Translate } from "../i18n";
import type { PlaceState } from "../place/placeModel";
import { placeActions, type PlaceClaims } from "../place/usePlace";
import { useMachineCard } from "../useMachineCard";
import {
  SIZE_WORDS,
  STATE_WORDS,
  machineChipDot,
  machineChipState,
  machineToggleOn,
  machineWhere,
  type MachineChipState,
  type MachineChipWhere,
} from "./machineChipModel";
import type { MachineSize, MachineToggle } from "./machineOffer";
import "./machineChip.css";

/// The experiment switch (schemas/settings/source/experiments.json `experiments.composerMachineChip`).
export const MACHINE_CHIP_SWITCH = "composerMachineChip";

const TOGGLE_WORDS = {
  autoSize: "machineChip.toggle.autoSize",
  autoPause: "machineChip.toggle.autoPause",
  resident: "machineChip.toggle.resident",
} as const;

export type MachineChipActions = {
  move(kind: OffloadKind): void;
  moveTo(id: string): void;
  cancel(): void;
  retry(): void;
  resize(size: MachineSize["id"]): void;
  toggle(toggle: MachineToggle, on: boolean): void;
};

export type MachineChipProps = {
  /// Where the chat's agent runs as the page knows it (chatMachine.ts); the app's `place` wins.
  machine: MachineChipWhere;
  /// This Mac's name, for Move to <this Mac>.
  localName?: string | undefined;
  place?: PlaceState | undefined;
  /// The moves the app offers now (`cloudMove`, `cloudBringBack`) and why one would refuse.
  offloads?: readonly OffloadKind[] | undefined;
  offloadReasons?: OffloadReasons | undefined;
  /// Other places the chat can go (Cloud machines, this Mac).
  targets?: readonly HeaderMoveTarget[] | undefined;
  actions: MachineChipActions;
  /// Gallery seam: open on mount.
  defaultOpen?: boolean;
};

function machineName(where: MachineChipWhere, t: Translate): string {
  if (where.name) return where.name;
  return where.kind === "cloud" ? t("place.cloud") : t("place.thisMac");
}

function sizeText(size: MachineSize, t: Translate): string {
  return t("machineChip.sizeRow", { name: t(SIZE_WORDS[size.id]), cpu: size.vcpu, memory: size.memoryGib });
}

function sizeReason(size: MachineSize, t: Translate): string | undefined {
  if (size.why === "shrink") return t("machineChip.sizeShrink");
  if (size.why === "plan")
    return size.plan ? t("machineChip.sizePlan", { plan: size.plan }) : t("machineChip.sizePlanAny");
  return undefined;
}

function StateDot({ state }: { state: MachineChipState }) {
  return <span className="acpmux-machine-chip-dot" data-dot={machineChipDot(state)} aria-hidden="true" />;
}

/// The chip and its menu, from what the page holds. No state of its own beyond the menu's open state.
export function MachineChipView({
  machine,
  localName,
  place,
  offloads = [],
  offloadReasons = {},
  targets = [],
  actions,
  defaultOpen,
}: MachineChipProps) {
  const t = useT();
  const where = machineWhere(place, machine);
  const state = machineChipState(place);
  const name = machineName(where, t);
  const onCloud = where.kind === "cloud";
  const { card } = useMachineCard(onCloud ? { id: name, label: name, kind: "cloud" } : undefined, onCloud);
  const move = place?.move;
  const moving = move?.state === "moving";
  const stopped = move?.state === "failed";
  const offer = onCloud ? place?.machine : undefined;
  const sizes = offer?.sizes ?? [];
  const current = sizes.find((size) => size.current)?.id;
  const toggles = offer?.toggles ?? [];
  const word = state === "ready" ? undefined : t(STATE_WORDS[state]);
  const thisMac = localName || t("place.thisMac");
  const others = targets.filter(
    (target) => target.kind === "cloud" && target.id !== where.name && target.label !== where.name,
  );
  const label = word ? t("machineChip.labelState", { name, state: word }) : t("machineChip.label", { name });
  return (
    <Menu {...(defaultOpen ? { open: true } : {})}>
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
      <MenuPopup label={label} side="top" align="start" className="acpmux-quick-menu acpmux-machine-menu">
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
        {stopped && (
          <MenuItem
            data-value="machine-retry-move"
            disabled={!move.canRetry}
            {...(move.reason ? { subtitle: move.reason } : {})}
            onSelect={actions.retry}
          >
            {t("machineChip.retryMove", { to: move.to || t("place.cloud") })}
          </MenuItem>
        )}
        {!moving && !stopped && offloads.includes("move") && (
          <MenuItem
            data-value="machine-move-cloud"
            disabled={offloadReasons.move !== undefined}
            {...(offloadReasons.move ? { reason: offloadReasons.move } : {})}
            onSelect={() => actions.move("move")}
          >
            {t("composer.moveToCloud")}
          </MenuItem>
        )}
        {!moving && offloads.includes("bringBack") && (
          <MenuItem
            data-value="machine-move-local"
            disabled={offloadReasons.bringBack !== undefined}
            {...(offloadReasons.bringBack ? { reason: offloadReasons.bringBack } : {})}
            onSelect={() => actions.move("bringBack")}
          >
            {t("machineChip.moveTo", { name: thisMac })}
          </MenuItem>
        )}
        {!moving && others.length > 0 && (
          <Submenu label={t("machineChip.moveToDevice")} popupClassName="acpmux-quick-menu">
            {others.map((target) => (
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
        {(sizes.length > 0 || toggles.length > 0) && <MenuSeparator />}
        {sizes.length > 0 && (
          <Submenu label={t("machineChip.resize")} popupClassName="acpmux-quick-menu acpmux-machine-sizes">
            <MenuGroup label={t(offer?.resizeLive ? "machineChip.resizeLive" : "machineChip.resizePaused")}>
              <MenuRadioGroup
                value={current ?? ""}
                onValueChange={(id) => {
                  if (id !== current) actions.resize(id as MachineSize["id"]);
                }}
              >
                {sizes.map((size) => {
                  const why = sizeReason(size, t);
                  return (
                    <MenuRadioItem
                      key={size.id}
                      value={size.id}
                      closeOnClick
                      disabled={why !== undefined}
                      className="acpmux-machine-size"
                      data-value={`machine-size-${size.id}`}
                    >
                      <span className="acpmux-machine-size-text">
                        <span>{sizeText(size, t)}</span>
                        {why && <span className="acpmux-machine-size-why">{why}</span>}
                      </span>
                    </MenuRadioItem>
                  );
                })}
              </MenuRadioGroup>
            </MenuGroup>
          </Submenu>
        )}
        {toggles.map((toggle) => {
          const on = machineToggleOn(place, toggle);
          return (
            <MenuCheckboxItem
              key={toggle}
              data-value={`machine-toggle-${toggle}`}
              checked={on}
              onCheckedChange={(next) => actions.toggle(toggle, next)}
            >
              {t(TOGGLE_WORDS[toggle])}
            </MenuCheckboxItem>
          );
        })}
      </MenuPopup>
    </Menu>
  );
}

/// The calls the chip's rows make, bound to the chat. The moves are the composer's own (`onOffload`,
/// `onMoveTo`); a refusal of the rest says why in `say`.
export function machineChipActions(
  session: string,
  move: (kind: OffloadKind) => void,
  moveTo: (id: string) => void,
  say?: (text: string) => void,
  claims?: () => PlaceClaims,
): MachineChipActions {
  const place = placeActions(session, say, claims);
  const fail = say
    ? sayActionRefusal(say, () => translate("composer.offloadNotRun", { action: translate("machineChip.resize") }))
    : () => undefined;
  const run = (payload: Record<string, unknown>) => void callNative("action.run", { ...payload, session }).catch(fail);
  return {
    move,
    moveTo,
    cancel: place.cancel,
    retry: place.retry,
    resize: (size) => run({ id: "chatMachine.resize", size }),
    toggle: (toggle, on) => run({ id: "chatMachine.toggle", toggle, on }),
  };
}

/// The chip in the composer's foot: nothing while the experiment is off or the chat has not started.
function MachineChipMount({
  session,
  kind,
  name,
  localName,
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
  offloads?: readonly OffloadKind[] | undefined;
  offloadReasons?: OffloadReasons | undefined;
  onOffload?: ((kind: OffloadKind) => void) | undefined;
  onMoveTo?: ((id: string) => void) | undefined;
  say?: (text: string) => void;
  claims?: () => PlaceClaims;
}) {
  const on = useExperimentSwitch(MACHINE_CHIP_SWITCH);
  const { place, moveTargets } = useHeaderState();
  const machine = useMemo<MachineChipWhere>(() => ({ kind, ...(name ? { name } : {}) }), [kind, name]);
  const actions = useMemo(
    () =>
      session
        ? machineChipActions(
            session,
            (kind) => onOffload?.(kind),
            (id) => onMoveTo?.(id),
            say,
            claims,
          )
        : undefined,
    [session, onOffload, onMoveTo, say, claims],
  );
  if (!on || !actions) return null;
  return (
    <MachineChipView
      machine={machine}
      localName={localName}
      place={place && (!place.move?.session || place.move.session === session) ? place : undefined}
      offloads={offloads}
      offloadReasons={offloadReasons}
      targets={onMoveTo ? moveTargets : []}
      actions={actions}
    />
  );
}

/// Drawn again only when its props change: the composer renders on every streamed token.
export const MachineChip = memo(MachineChipMount);
