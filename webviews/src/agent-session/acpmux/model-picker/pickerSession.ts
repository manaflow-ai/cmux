// Pure state machine and selectors for an open 3-column model picker session (QuickModelColumns).
//
// Invariants enforced by construction:
// 1. Focus & highlight are keyed by stable ModelKey (`family\0id`) — never a numeric array index.
//    Even if rows filter or refresh (including multi-provider offer switches), the highlighted row
//    and the Reasoning column always resolve the exact same model.
// 2. `sessionEdit` (optimistic effort/Fast edit on the live running model) and `pendingPick`
//    (in-flight pick of another model) are independent explicit fields so switching back to the
//    running model or editing settings before switching never drops the other.
// 3. No React hooks or DOM reads live here: every transition and settings resolution is a pure
//    function of state + props.
import { nearestLevel, reasoningChoices, type Choice } from "../composerPickerModel";
import { isDefaultChoice } from "../defaultChoice";
import type { Translate } from "../i18n";
import {
  familyTabs,
  heldTab,
  leadRoute,
  runsOffers,
  type QuickFamily,
  type QuickMenu,
  type QuickModel,
} from "../quickModelMenuModel";

export type Column = 0 | 1 | 2;
export type ModelKey = string;

/// A settings-column row: an effort level, a provider of a model several serve, or Fast mode.
export type TuneRow =
  | { kind: "level"; choice: Choice }
  | { kind: "offer"; offer: QuickModel & { provider: string } }
  | { kind: "fast" };

/// Optimistic level/Fast edit on the currently running model, kept until the session reports back.
export type SessionEdit = { key: ModelKey; effort?: string; fast?: boolean };

/// In-flight pick of a model (with optional effort/Fast/provider) made while keeping the menu open.
export type PendingPick = { model: QuickModel; viaSearch: boolean };

export interface PickerSessionState {
  tab: string | undefined;
  query: string;
  col: Column;
  /// The rail's focus ring shows only when arrows moved there, never after a click on a tab.
  railKeys: boolean;
  /// Return runs the settings row the arrows reached; after a click on one it only closes.
  tuneKeys: boolean;
  /// Highlighted model by stable key, or `null` to fall back to held -> running -> first.
  activeModelKey: ModelKey | null;
  /// Highlighted settings row by stable tune key (`level:<id>`, `offer:<id>`, or `fast`).
  activeTuneKey: string | null;
  profileOpen: boolean;
  /// Last level explicitly picked during this opening: the next model clicked carries it.
  chosenLevel: string | undefined;
  sessionEdit: SessionEdit | undefined;
  pendingPick: PendingPick | undefined;
  /// The row and normalized query where a level or Fast was picked by hand (beats query-named level/Fast).
  handPicked: { query: string; key: ModelKey; level?: true; fast?: true } | undefined;
  /// An unpicked model whose Fast switch was turned off here before picking it (#48444).
  fastOffFor: ModelKey | undefined;
}

export type PickerAction =
  | { type: "selectTab"; tab: string; col?: Column; railKeys?: boolean; keepProfile?: boolean }
  | { type: "setQuery"; query: string }
  | { type: "clearQuery" }
  | { type: "setCol"; col: Column; railKeys?: boolean; tuneKeys?: boolean }
  | { type: "highlightModel"; key: ModelKey | null; col?: Column }
  | { type: "highlightTune"; key: string | null; col?: Column; tuneKeys?: boolean }
  | { type: "setProfileOpen"; open: boolean }
  | { type: "toggleProfile" }
  | { type: "setSessionEdit"; edit: SessionEdit | undefined; clearPending?: boolean }
  | { type: "setPendingPick"; pick: PendingPick | undefined }
  | { type: "setChosenLevel"; level: string }
  | { type: "setHandPicked"; handPicked: { query: string; key: ModelKey; level?: true; fast?: true } }
  | { type: "setFastOffFor"; key: ModelKey | undefined }
  | { type: "harnessChanged"; nextTab: string; keepCurrentTab: boolean };

export const modelKeyOf = (model: Pick<QuickModel, "family" | "id">): ModelKey =>
  `${model.family}\u0000${model.id}`;

export const tuneKeyOf = (row: TuneRow): string =>
  row.kind === "level" ? `level:${row.choice.id}` : row.kind === "offer" ? `offer:${row.offer.id}` : "fast";

/// A query as the hand-pick check compares it: spaces and case do not make another query.
export const typedKey = (text: string): string => text.trim().replace(/\s+/g, " ").toLowerCase();

/// A row without the level and Fast a search put on it.
export function withoutChoice(model: QuickModel): QuickModel {
  const { effort: _effort, fast: _fast, ...base } = model;
  return base;
}

export function initialTabFor(
  list: readonly QuickFamily[],
  families: NonNullable<QuickMenu["families"]>,
): string | undefined {
  const currentTab = familyTabs(list).find((tab) => tab.routes.some((route) => route.id === families.current));
  return (
    heldTab(families) ??
    (currentTab ? leadRoute(currentTab, families.current).id : families.current) ??
    list.find((family) => !family.starred)?.id
  );
}

export function createInitialSessionState(
  list: readonly QuickFamily[],
  families: NonNullable<QuickMenu["families"]>,
): PickerSessionState {
  return {
    tab: initialTabFor(list, families),
    query: "",
    col: 1,
    railKeys: false,
    tuneKeys: false,
    activeModelKey: null,
    activeTuneKey: null,
    profileOpen: false,
    chosenLevel: undefined,
    sessionEdit: undefined,
    pendingPick: undefined,
    handPicked: undefined,
    fastOffFor: undefined,
  };
}

export function pickerSessionReducer(state: PickerSessionState, action: PickerAction): PickerSessionState {
  switch (action.type) {
    case "selectTab":
      return {
        ...state,
        tab: action.tab,
        query: "",
        col: action.col ?? state.col,
        railKeys: action.railKeys ?? false,
        tuneKeys: false,
        activeModelKey: null,
        activeTuneKey: null,
        profileOpen: action.keepProfile ? state.profileOpen : false,
      };
    case "setQuery":
      return {
        ...state,
        query: action.query,
        col: 1,
        railKeys: false,
        tuneKeys: false,
        activeModelKey: null,
        activeTuneKey: null,
        profileOpen: false,
      };
    case "clearQuery":
      return {
        ...state,
        query: "",
        col: 1,
        railKeys: false,
        tuneKeys: false,
        activeModelKey: null,
        activeTuneKey: null,
      };
    case "setCol":
      return {
        ...state,
        col: action.col,
        railKeys: action.railKeys ?? state.railKeys,
        tuneKeys: action.tuneKeys ?? state.tuneKeys,
      };
    case "highlightModel":
      return {
        ...state,
        activeModelKey: action.key,
        activeTuneKey: null,
        col: action.col ?? state.col,
      };
    case "highlightTune":
      return {
        ...state,
        activeTuneKey: action.key,
        col: action.col ?? state.col,
        tuneKeys: action.tuneKeys ?? state.tuneKeys,
      };
    case "setProfileOpen":
      return state.profileOpen === action.open ? state : { ...state, profileOpen: action.open };
    case "toggleProfile":
      return { ...state, profileOpen: !state.profileOpen };
    case "setSessionEdit":
      return {
        ...state,
        sessionEdit: action.edit,
        ...(action.clearPending ? { pendingPick: undefined } : {}),
      };
    case "setPendingPick":
      return { ...state, pendingPick: action.pick };
    case "setChosenLevel":
      return { ...state, chosenLevel: action.level };
    case "setHandPicked":
      return { ...state, handPicked: action.handPicked };
    case "setFastOffFor":
      return state.fastOffFor === action.key ? state : { ...state, fastOffFor: action.key };
    case "harnessChanged":
      return {
        ...state,
        tab: action.keepCurrentTab ? state.tab : action.nextTab,
        col: 1,
        railKeys: false,
        tuneKeys: false,
        activeModelKey: null,
        activeTuneKey: null,
        chosenLevel: undefined,
        sessionEdit: undefined,
        pendingPick: undefined,
        handPicked: undefined,
        fastOffFor: undefined,
      };
  }
}

/// Resolves the highlighted row index in `rows` from the stable `activeModelKey`.
/// Matches both the row's primary key and any grouped multi-provider `offers` so switching provider
/// keeps highlight pinned to the same model row.
export function resolveHighlightIndex(params: {
  rows: readonly QuickModel[];
  activeModelKey: ModelKey | null;
  query: string;
  heldIndex: number;
  runningIndex: number;
  hasSessionRow: boolean;
  firstIndex: number;
}): number {
  const { rows, activeModelKey, query, heldIndex, runningIndex, hasSessionRow, firstIndex } = params;
  if (activeModelKey !== null) {
    const found = rows.findIndex(
      (model) =>
        modelKeyOf(model) === activeModelKey || !!model.offers?.some((offer) => modelKeyOf(offer) === activeModelKey),
    );
    if (found >= 0) return found;
  }
  if (query && rows.length > 0) return 0;
  if (heldIndex >= 0) return heldIndex;
  if (runningIndex >= 0) return runningIndex;
  if (hasSessionRow && !query) return -1;
  return firstIndex;
}

/// Resolves the highlighted index in `tuneRows` from the stable `activeTuneKey`.
export function resolveTuneIndex(tuneRows: readonly TuneRow[], activeTuneKey: string | null): number {
  if (tuneRows.length === 0) return 0;
  if (activeTuneKey !== null) {
    const found = tuneRows.findIndex((row) => tuneKeyOf(row) === activeTuneKey);
    if (found >= 0) return found;
  }
  return 0;
}

/// Steps a highlighted model by `delta` (+1 / -1), clamped to `rows`, returning the next stable `ModelKey`.
export function stepModelKey(rows: readonly QuickModel[], currentIndex: number, delta: 1 | -1): ModelKey | null {
  if (rows.length === 0) return null;
  const start = currentIndex < 0 ? (delta > 0 ? -1 : rows.length) : currentIndex;
  const next = Math.max(0, Math.min(rows.length - 1, start + delta));
  const row = rows[next];
  return row ? modelKeyOf(row) : null;
}

/// Steps a highlighted settings row by `delta` (+1 / -1), clamped to `tuneRows`.
export function stepTuneKey(tuneRows: readonly TuneRow[], currentIndex: number, delta: 1 | -1): string | null {
  if (tuneRows.length === 0) return null;
  const next = Math.max(0, Math.min(tuneRows.length - 1, currentIndex + delta));
  const row = tuneRows[next];
  return row ? tuneKeyOf(row) : null;
}

export function isModelRunning(
  model: QuickModel,
  currentFamily: string | undefined,
  currentModel: string | undefined,
): boolean {
  return model.family === currentFamily && (model.id === currentModel || runsOffers(model, currentModel));
}

export function isModelHeld(
  model: QuickModel,
  heldFor: NonNullable<QuickMenu["families"]>["held"],
): boolean {
  return !!heldFor && model.family === heldFor.family && heldFor.id !== undefined && model.id === heldFor.id;
}

export function isModelChosen(
  model: QuickModel,
  pendingPick: PendingPick | undefined,
  heldFor: NonNullable<QuickMenu["families"]>["held"],
  currentFamily: string | undefined,
  currentModel: string | undefined,
): boolean {
  if (pendingPick) {
    const pendingKey = modelKeyOf(pendingPick.model);
    return modelKeyOf(model) === pendingKey || !!model.offers?.some((o) => modelKeyOf(o) === pendingKey);
  }
  if (heldFor) return isModelHeld(model, heldFor);
  return isModelRunning(model, currentFamily, currentModel);
}

export function sessionLevelsOf(effort: QuickMenu["effort"]): Choice[] {
  return effort?.levels.filter((choice) => !isDefaultChoice(choice)) ?? [];
}

export function resolveLevelsForModel(params: {
  model: QuickModel;
  runsModel: boolean;
  sessionLevels: readonly Choice[];
  ultracodeFamilies: ReadonlySet<string>;
  t: Translate;
}): Choice[] {
  const { model, runsModel, sessionLevels, ultracodeFamilies, t } = params;
  if (model.efforts?.length === 0) return [];
  if (runsModel) return [...sessionLevels];
  if (!model.efforts) return [];
  const levels = reasoningChoices(
    model.efforts.map((value) => ({ value })),
    { efforts: model.efforts, ...(model.defaultEffort ? { defaultEffort: model.defaultEffort } : {}) },
    t,
  );
  return ultracodeFamilies.has(model.family) && levels.some((choice) => choice.id === "xhigh")
    ? [...levels, { id: "ultracode", name: t("effort.level.ultracode") }]
    : levels;
}

export interface ShownSettings {
  model: QuickModel;
  effort?: string;
  fast: boolean;
  chosen: boolean;
  picked?: QuickModel;
  named?: QuickModel;
}

export function resolveShownSettings(params: {
  row: QuickModel;
  runsRow: boolean;
  state: PickerSessionState;
  families: NonNullable<QuickMenu["families"]>;
  effort: QuickMenu["effort"];
  fast: QuickMenu["fast"];
  levelsOf: (model: QuickModel) => Choice[];
}): ShownSettings {
  const { row, runsRow, state, families, effort, fast, levelsOf } = params;
  const key = modelKeyOf(row);
  const heldFor = families.held;
  const pendingModel = state.pendingPick?.model;
  const sessionEdit = state.sessionEdit;

  const picked =
    pendingModel &&
    (modelKeyOf(pendingModel) === key || row.offers?.some((o) => modelKeyOf(o) === modelKeyOf(pendingModel)))
      ? pendingModel
      : !pendingModel && heldFor && isModelHeld(row, heldFor)
        ? {
            ...withoutChoice(row),
            ...(heldFor.effort ? { effort: heldFor.effort } : {}),
            ...(heldFor.fast ? { fast: true } : {}),
          }
        : undefined;

  const hand =
    state.handPicked?.key === key && state.handPicked.query === typedKey(state.query) ? state.handPicked : undefined;
  const typed = state.query
    ? { effort: hand?.level ? undefined : row.effort, fast: !hand?.fast && !!row.fast }
    : undefined;
  const named = typed && (typed.effort || typed.fast) ? { ...withoutChoice(row), ...typed } : undefined;
  const mine = runsRow && sessionEdit?.key === key ? sessionEdit : undefined;

  const carriedLevel = (): string | undefined => {
    const choices = levelsOf(row);
    if (!choices.length) return undefined;
    // Another harness's model comes back on that harness's own last level (cmux#74125),
    // unless a level was picked in this opening.
    const own =
      row.family !== families.current && heldFor?.family !== row.family
        ? families.list.find((family) => family.id === row.family)?.startEffort
        : undefined;
    const now = state.chosenLevel ?? own ?? sessionEdit?.effort ?? effort?.current;
    if (now === "ultracode" && choices.some((choice) => choice.id === "xhigh")) return "xhigh";
    return nearestLevel(now, choices) ?? row.defaultEffort ?? choices.find((choice) => choice.recommended)?.id;
  };

  const carriedFast = (): boolean =>
    state.fastOffFor !== key && (!!row.fast || (!!(sessionEdit?.fast ?? fast?.checked) && !!row.canFast));

  return {
    model: picked ?? row,
    effort:
      named?.effort ??
      picked?.effort ??
      mine?.effort ??
      (runsRow ? effort?.current : (row.effort ?? carriedLevel())),
    fast: named?.fast ? true : picked ? !!picked.fast : (mine?.fast ?? (runsRow ? !!fast?.checked : carriedFast())),
    // A level shows a check when really chosen: the session's, or picked here, or named.
    chosen: runsRow || !!picked?.effort || !!named?.effort,
    ...(picked ? { picked } : {}),
    ...(named ? { named } : {}),
  };
}
