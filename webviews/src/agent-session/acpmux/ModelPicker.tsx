import { createSharedResizeObserver, observeElementResize } from "../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { loginFor as terminalLoginFor } from "./localAccountSignIn";
import {
  isAlternateLaunchTab,
  isConnectProviderEntry,
  launchSuffix,
  readableLaunchId,
  resolveEntryLogin,
} from "./modelPickerState";
import { acpmuxPerf } from "./perf";
import { useRefreshOnPickerOpen } from "./catalog";
import { useSameRows, useStableProps } from "./stableProps";
import { authBlocksSend, authChipText, authLoginText, authParty, authText, canSessionLogin } from "./sessionAuth";
import { isHarnessUnsigned, useSignIn } from "./signIn";
import { installedFirst } from "./railOrder";
import {
  useCallback,
  useContext,
  useEffect,
  useId,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type KeyboardEvent as ReactKeyboardEvent,
  memo,
  type ComponentProps,
  type CSSProperties,
  type ReactNode,
} from "react";
import { virtualRowStyle } from "../../ui/VirtualList";
import { AgentMark, agentBrand, hasAgentMark } from "../shared/AgentMark";
import { chipFace as faceFor, harnessFace } from "./chipFace";
import { agentDisplayName, picksOwnModel } from "./agents";
import { agentKey } from "../shared/agentKey";
import { isDefaultChoice, modelIdName } from "./defaultChoice";
import { CheckIcon, ChevronIcon, SearchIcon } from "./ComposerPickers";
import { PICKER_LABELS, carriedEffortForModel, readableShortName } from "./composerPickerModel";
import { WaitSpinner } from "./conversation/WaitSpinner";
import { FORK_ICON } from "./icons/forkIcon";
import { Icon } from "./icons/Icon";
import { usePromptFocus } from "./promptFocus";
import { currentLanguage, translate, usePaneLanguage, useT } from "./i18n";
import { BoltIcon } from "./BoltIcon";
import { setModelChipIcon, useModelChipIcon } from "./modelChipIcon";
import { useModelPickerStyle } from "./chatDisplay";
import { ContextMenu } from "../../ui/ContextMenu";
import { fastModeIsOn, nextFastModeValue } from "./fastModeState";
import { useUpdateOffer } from "./harnessHealthNoticeModel";
import { useHarnessUpdates } from "./harnessUpdateList";
import { HarnessUpdatesSection, HarnessUpdateButton } from "./HarnessUpdates";
import {
  CHAT_COLUMN,
  MODEL_PICKER_MIN_HEIGHT,
  type ModelPickerProps,
  CATALOG_REFRESH_BOUND_MS,
} from "./modelPickerLayout";
import { curatedSections, modelSections } from "./modelSections";
import { FUZZY_TIER, ModelSearchIndex, type SearchOptions } from "./modelSearch";
import { SHORTCUT_ACTIONS, useShortcut } from "./shortcuts";
import {
  effortWords,
  landedEffort,
  landedFast,
  modelWordTable,
  modelWords,
  parseQuery,
  queryWords,
  settledWords,
  type ParsedQuery,
} from "./modelQuery";
import { matchStrength, newestFirst, newestFirstBySection, newestFirstInPlaces } from "./modelRank";
import { groupVariants } from "./modelVariants";
import { registerPicker, ChatViewParked, registerModelCommand } from "./pickerOpeners";
import { OnNewTab } from "./newTabComposer";
import { relevantModelSections } from "./relevantModels";
import { type QuickFamily, type QuickModel, familyTabs, isAntigravityRoute, leadRoute } from "./quickModelMenuModel";
import { QuickModelColumns } from "./QuickModelColumns";
import { EffortPicker } from "./EffortPicker";
import { PickerChoiceGroup } from "./PickerChoiceGroup";
import { UsedMark } from "./QuickModelMenu";
import type { PickerProfile } from "./pickerProfiles";
import { useUiAnchor } from "../../ui/anchor";
import { graphemePrefix } from "../../ui/initials";
import { usePopupSettle } from "../../ui/popupSettle";
import { useEscapeCloses } from "../../ui/escapeDismiss";
import { asPlainKey, useKeyStyleSettings, useListKeys } from "../../ui/useListKeys";
import type { ListCommand } from "../../ui/keyStyle";
import { usePopoverTrigger } from "../../ui/popoverTrigger";
import {
  PickerButton,
  PickerComboboxInput,
  PickerDialog,
  PickerOption,
  PickerOptionList,
} from "../../ui/PickerPrimitives";
import { ScrollArea } from "../../ui/ScrollArea";
import { flushSync } from "react-dom";
import { planQuantizePickerRail } from "./pickerRailGeometry";
import { CLAUDE_STDIO_KIND, type HarnessChoice, uniqueHarnesses, withoutVendor } from "./modelPickerModel";
import { ClaudeConnectRow } from "./ClaudeConnectRow";
import type { ClaudeConnectRowProps } from "./claudeConnect";
import { CloudServedContext, cloudPickerState, cloudPickerFamily, cloudPickerReason } from "./cloudServed";
import { includedFirst } from "./cloudV2Inference";
import { pickerHeightBounds, cloudPickerFloor, rememberLocalPickerHeight } from "./modelPickerLayout";
import { focusRoute } from "../../ui/focusRoute";
import { columnStatusNote, harnessStatus, railStatusNote } from "./harnessStatus";
import { intl } from "../../ui/intl";
import { Button } from "../../ui/Button";
import { tooltipProps } from "./shortcuts";
type ModelChoice = {
  id: string;
  name: string;
  family?: string;
  unavailable?: string;
  codexUpdateVersion?: string;
  efforts?: string[];
  effortsDeclared?: boolean;
  /** The catalog's recommended level; a pick with no effort lands it. */
  defaultEffort?: string;
  fast?: boolean;
  /** The catalog release an alias row stands for, named by the curated list. */
  release?: string;
  /** The plan's included model on Cloud: its note ("Included with your plan · zero data retention"); it leads. */
  included?: string;
  /** That note in full, its tooltip. */
  includedTitle?: string;
  /** Compact menu's one row for a model several providers serve: each provider's row. */
  offers?: (ModelChoice & { provider: string })[];
  /** The provider the row lands ("OpenRouter"), for a harness routing to several. */
  provider?: string;
  /** A bracketed note the model's name carried ("New"). */
  tag?: string;
  /** The tag in full, its tooltip (a short note's long form). */
  tagTitle?: string;
  /** Prime Agent has no ACP model API; its default entry is informational only. */
  defaultChoice?: boolean;
};

/// `choices` as one row per model (modelVariants.ts). A model several providers serve lands the
/// running provider's row (`model`) if available, else the first available; `offers` holds all.
/// Lists with no Provider row (search, Starred) need this, or an unavailable running provider
/// would be the only way in. The name drops the provider; a bracketed note becomes `tag`.
function groupChoices(choices: readonly ModelChoice[], model: string | undefined): ModelChoice[] {
  return groupVariants(choices, model).map(({ model: grouped, name, tag, offers }): ModelChoice => {
    const choice = grouped.unavailable ? (offers.find((offer) => !offer.model.unavailable)?.model ?? grouped) : grouped;
    const provider = offers.find((offer) => offer.model === choice)?.provider;
    return {
      ...choice,
      name,
      ...(tag ? { tag } : {}),
      ...(provider ? { provider } : {}),
      ...(offers.length > 1 ? { offers: offers.map((offer) => ({ ...offer.model, provider: offer.provider })) } : {}),
    };
  });
}

function quickSections(
  entry: HarnessChoice | undefined,
  model: string | undefined,
  usable: (choice: ModelChoice) => boolean = () => true,
  lang?: string,
): { shown: ModelChoice[]; more: ModelChoice[] } {
  const { latest, older } = sectionsFor(entry, lang);
  const all = groupChoices([...latest, ...older], model).filter(usable);
  // The harness's lines in its order, each line's bigger version first (relevantModels.ts).
  const sections = relevantModelSections(all, entry?.top, model);
  const led = includedFirst(sections.shown, sections.more);
  // The compact row has one line: the note rides as the row's tag.
  return {
    shown: led.shown.map((choice) =>
      choice.included && !choice.tag
        ? { ...choice, tag: choice.included, ...(choice.includedTitle ? { tagTitle: choice.includedTitle } : {}) }
        : choice,
    ),
    more: led.more,
  };
}

const choiceName = (choice: { name: string }) => choice.name;
/// Whether `entry` lists no model the picker can show (acpmux's "default" placeholder is none).
const listsNoModels = (entry: HarnessChoice) => {
  const sections = sectionsFor(entry);
  return sections.latest.length === 0 && sections.older.length === 0;
};
/// Rows the picker's order never moves: the agent's Default and models the person can't pick.
const fixedChoice = (choice: ModelChoice) =>
  !!choice.unavailable || !!choice.defaultChoice || !!choice.included || isDefaultChoice(choice);

/// A harness's models, each once: curated top models, else each family's newest (`latest`), then
/// the rest (`older`, under More models). The agent-owned default sentinel is not selectable.
/// Catalog models use their short name ("Opus 5.5"). Memoized per harness entry so owner-map keys
/// stay stable; the cache also keeps the pane language of the Default row's name, so a language
/// change renames it.
const choiceCache = new WeakMap<
  HarnessChoice,
  { lang: string; sections: { latest: ModelChoice[]; older: ModelChoice[] } }
>();
function sectionsFor(
  entry: HarnessChoice | undefined,
  lang: string = currentLanguage(),
): { latest: ModelChoice[]; older: ModelChoice[] } {
  if (!entry) return { latest: [], older: [] };
  const cached = choiceCache.get(entry);
  if (cached?.lang === lang) return cached.sections;
  // Counted for tests: a parent render with the same catalog rebuilds no harness's sections.
  acpmuxPerf.render("modelPicker:sections");
  const seen = new Set<string>();
  const choices: ModelChoice[] = [];
  for (let i = 0; i < entry.models.length; i += 1) {
    const model = entry.models[i]!;
    const defaultChoice = entry.family === "prime" && isDefaultChoice(model);
    if (isDefaultChoice(model) && !defaultChoice) continue;
    if (seen.has(model.id)) continue;
    seen.add(model.id);
    const rawName = readableShortName(model.shortName) || model.name || model.id;
    const name = defaultChoice
      ? translate("picker.default", {}, lang)
      : rawName === model.id
        ? modelIdName(model.id, (key, vars) => translate(key, vars, lang))
        : rawName;
    choices.push({
      id: model.id,
      name,
      ...(defaultChoice ? { defaultChoice: true } : {}),
      ...(model.family ? { family: model.family } : {}),
      ...(model.unavailable ? { unavailable: model.unavailable, codexUpdateVersion: model.codexUpdateVersion } : {}),
      // Catalog normalization turns omitted capabilities into [] marked false; direct entries without
      // provenance keep their explicit empty declaration.
      ...((model.efforts?.length ?? 0) > 0 || (model.effortsDeclared !== false && model.efforts !== undefined)
        ? { efforts: model.efforts }
        : {}),
      ...(model.effortsDeclared !== undefined ? { effortsDeclared: model.effortsDeclared } : {}),
      ...(model.defaultEffort ? { defaultEffort: model.defaultEffort } : {}),
      ...(model.fast !== undefined ? { fast: model.fast } : {}),
      ...(model.release ? { release: model.release } : {}),
      ...(model.included ? { included: model.included } : {}),
      ...(model.includedTitle ? { includedTitle: model.includedTitle } : {}),
    });
  }
  const curated = curatedSections(modelSections(choices, entry.name), entry.top);
  // Each line's bigger version first, in the place the list gave the line (modelRank.ts).
  const placed = newestFirstInPlaces(curated.latest, curated.older, choiceName, {
    fixed: fixedChoice,
  });
  const { shown: latest, more: older } = includedFirst(placed.shown, placed.more);
  const sections = { latest, older };
  choiceCache.set(entry, { lang, sections });
  return sections;
}

/// `sectionsFor`, plus the chat's model after the top ones when it is folded
/// (Leo 2026-10-12: a New Tab chip on Claude's default, Sonnet 5, opened the whole fold).
function shownSections(
  entry: HarnessChoice | undefined,
  model: string | undefined,
  lang?: string,
): { latest: ModelChoice[]; older: ModelChoice[] } {
  const sections = sectionsFor(entry, lang);
  const runs = sections.older.find((choice) => choice.id === model);
  if (!runs) return sections;
  return {
    // The running older model joins its line's places, newest first (modelRank.ts).
    latest: [...newestFirst([...sections.latest, runs], choiceName, undefined, fixedChoice)],
    older: sections.older.filter((choice) => choice !== runs),
  };
}

/// Every model of a harness, newest first, older versions included.
function choicesFor(entry: HarnessChoice | undefined, lang?: string): ModelChoice[] {
  const { latest, older } = sectionsFor(entry, lang);
  return [...latest, ...older];
}

/// The search index of `entries`' models, each with its harness, in rail order: the compact menu's
/// before its kept index is made (a `/model` command before the picker opened). An index made here
/// reuses the last one's prepared fields.
function modelIndex(
  entries: readonly HarnessChoice[],
  lang: string | undefined,
  options: SearchOptions<ModelChoice, HarnessChoice>,
): ModelSearchIndex<ModelChoice, HarnessChoice> {
  return new ModelSearchIndex(
    entries,
    (entry) => choicesFor(entry, lang),
    (entry) => entry.name,
    options,
  );
}

/// The modes a harness offers that a query can name: acpmux's own Claude Code backend offers Ultracode
/// (modelPickerModel.ts CLAUDE_STDIO_KIND).
const ULTRACODE: readonly string[] = ["ultracode"];
const NO_MODES: readonly string[] = [];
const harnessModes = (entry: HarnessChoice) => (entry.kind === CLAUDE_STDIO_KIND ? ULTRACODE : NO_MODES);

/// A model as a row of compact-menu tab `family`, with its providers' rows if several.
function quickRow(family: string, model: ModelChoice): QuickModel {
  return {
    id: model.id,
    name: model.name,
    family,
    ...((model.efforts?.length ?? 0) > 0 || (model.effortsDeclared !== false && model.efforts !== undefined)
      ? { efforts: model.efforts }
      : {}),
    ...(model.unavailable || model.defaultChoice ? { disabled: true } : {}),
    ...(model.defaultEffort ? { defaultEffort: model.defaultEffort } : {}),
    ...(model.fast ? { canFast: true } : {}),
    ...(model.tag ? { tag: model.tag } : {}),
    ...(model.tagTitle ? { tagTitle: model.tagTitle } : {}),
    ...(model.provider ? { provider: model.provider } : {}),
    ...(model.offers
      ? {
          offers: model.offers.map((offer) => ({
            ...quickRow(family, offer),
            provider: offer.provider,
          })),
        }
      : {}),
  };
}

/// The rail's Starred tab (never a harness id).
const STARRED = "\u0000starred";

/// Global launch configurations are distinct harness entries, never a Profile submenu. One whose
/// own catalog entry lists models shows them; one with none launches from its tab. Never borrow
/// another account's models.
function railByHarness(
  list: QuickFamily[],
  running: string | undefined,
  profiles: Readonly<Record<string, readonly PickerProfile[]>> = {},
  setupRoute: (route: QuickFamily) => QuickFamily = (route) => route,
): QuickFamily[] {
  const seen = new Set<string>();
  const byId = new Map<string, QuickFamily>();
  for (let i = 0; i < list.length; i += 1) {
    const family = list[i]!;
    byId.set(family.id, family);
  }
  // Only a pickable row starts the entry; a failed probe (unavailable, or all rows disabled)
  // keeps its launch tab.
  const hasModels = (family: QuickFamily | undefined) => {
    if (!family || family.unavailable) return false;
    for (let i = 0; i < family.models.length; i += 1) {
      if (!family.models[i]!.disabled) return true;
    }
    for (let i = 0; i < family.more.length; i += 1) {
      if (!family.more[i]!.disabled) return true;
    }
    return false;
  };
  const out: QuickFamily[] = [];
  for (let f = 0; f < list.length; f += 1) {
    const family = list[f]!;
    if (seen.has(family.id)) continue;
    seen.add(family.id);
    const folded = profiles[family.id] ?? [];
    const named = folded.map((profile) => ({
      ...profile,
      name: launchName(family.name, profile.name, profile.id),
    }));
    // Resolve branded suffixes first: `claude-work` becomes Work (work), leaving a profile whose ID
    // is `work` free to keep Work. Raw IDs distinguish remaining repeats.
    const names = ensureDistinctLaunchNames(
      distinguishLaunchNames(distinguishLaunchNames(named, launchSuffix), readableLaunchId),
    );
    let currentName: string | undefined;
    const nameToFirstId = new Map<string, string>();
    const ambiguousNames = new Set<string>();
    for (let i = 0; i < names.length; i += 1) {
      const profile = names[i]!;
      if (currentName === undefined && profile.id === family.id) currentName = profile.name;
      if (profile.name) {
        const firstId = nameToFirstId.get(profile.name);
        if (firstId === undefined) nameToFirstId.set(profile.name, profile.id);
        else if (firstId !== profile.id) ambiguousNames.add(profile.name);
      }
    }
    const resolvedName = currentName ?? launchName(family.name, family.name, family.id);
    // Only a launch setup of another harness's family (`claude-work`, `codex-acp`) is one: an agent of
    // its own family whose id merely reads as a brand and a word (the ACP Registry's `factory-droid`,
    // `qwen-code`, `muse-code`) is a harness, and its tab shows its sign-in or models, never closing
    // the menu on a click.
    const alternate = isAlternateLaunchTab(family, running, hasModels(family));
    // A launch tab starts its harness and lists no rows (stale failed-probe ones included), so arrow
    // keys never reach a row that can't start a model.
    const own = {
      ...family,
      name: resolvedName,
      ...(alternate ? { launch: true, models: [], more: [] } : {}),
    };
    out.push(own);
    for (let i = 0; i < names.length; i += 1) {
      const profile = names[i]!;
      if (
        seen.has(profile.id) ||
        profile.unavailable ||
        !profile.name ||
        profile.name === own.name ||
        ambiguousNames.has(profile.name)
      )
        continue;
      seen.add(profile.id);
      const entry = byId.get(profile.id);
      if (hasModels(entry)) {
        out.push({ ...entry!, name: profile.name, mark: entry!.mark ?? family.mark });
      } else {
        out.push(
          setupRoute({
            id: profile.id,
            name: profile.name,
            mark: entry?.mark ?? family.mark,
            accountFamily: entry?.accountFamily ?? family.accountFamily,
            models: [],
            more: [],
            launch: true,
          }),
        );
      }
    }
  }
  return out;
}

function distinguishLaunchNames(
  profiles: readonly PickerProfile[],
  suffixFor: (id: string) => string | undefined,
): PickerProfile[] {
  return profiles.map((profile) => {
    const suffix = suffixFor(profile.id);
    return suffix && profiles.some((other) => other.id !== profile.id && other.name === profile.name)
      ? { ...profile, name: `${profile.name} (${suffix})` }
      : profile;
  });
}

/// Keep every launch entry readable when a configured name contains another's suffix: the first
/// keeps its name, later collisions get their readable id.
function ensureDistinctLaunchNames(profiles: readonly PickerProfile[]): PickerProfile[] {
  const used = new Set<string>();
  return profiles.map((profile) => {
    if (!used.has(profile.name)) {
      used.add(profile.name);
      return profile;
    }
    const suffix = readableLaunchId(profile.id) ?? profile.id;
    let name = `${profile.name} (${suffix})`;
    let index = 2;
    while (used.has(name)) name = `${profile.name} (${suffix} ${index++})`;
    used.add(name);
    return { ...profile, name };
  });
}

/// Prefer a configured readable name; distinguish generic brand names by an id suffix.
function launchName(brand: string, configured: string, id: string): string {
  const base = agentKey(id);
  const canonical = agentDisplayName(id);
  if (configured !== canonical && configured !== id) return configured;
  const suffix = launchSuffix(id);
  if (suffix && !brand.toLowerCase().endsWith(` ${suffix.toLowerCase()}`)) return `${brand} (${suffix})`;
  return configured === id && base ? brand : configured;
}

/// A folder profile row that can't start yet: awaiting the folder's Trust answer, or broken.
const blockedProfile = (entry: HarnessChoice | undefined) =>
  entry?.folder?.state === "needs-trust" || entry?.folder?.state === "error";

/// A rail tab: a plain icon on a round wash, filled while its models show (no square tile; Leo
/// 2026-10-18).
const railTab =
  "acpmux-mp-rail-tab grid size-8 flex-none cursor-default place-items-center rounded-full border-0 bg-transparent p-0 text-muted hover:bg-hover hover:text-fg aria-selected:bg-hover aria-selected:text-fg disabled:opacity-50 aria-disabled:opacity-50";
/// A model row: one line, theme text. Fill is separate (`rowFill`): two background utilities on
/// one element resolve by Tailwind's output order, not class order.
const modelRow =
  "flex h-[var(--ui-row-height,28px)] w-full cursor-default items-center gap-2 rounded-[var(--ui-row-radius,5px)] border-0 px-2 text-left font-[inherit] text-control text-fg disabled:opacity-50";
/// The active row (pointer or arrows) gets the hover wash; others on hover.
const rowFill = (active: boolean) => (active ? "bg-hover" : "bg-transparent hover:bg-hover");
const emptyNote = "px-2.5 py-2 text-body text-muted";
/// Whether the Claude Connect row (ClaudeConnectRow.tsx) leads `entry`'s section, by its mark.
const claudeConnectHere = (connect: ClaudeConnectRowProps | undefined, entry: Pick<HarnessChoice, "id" | "mark">) => {
  const brand = agentBrand(entry.mark ?? entry.id);
  return !!connect && brand !== undefined && connect.brands.includes(brand);
};
/// The update row's Update and Skip This Version: row-height text buttons sized to their words.
const updateButton =
  "flex h-[var(--ui-row-height,28px)] flex-none cursor-default items-center rounded-[var(--ui-row-radius,5px)] border-0 px-2 font-[inherit] text-control text-fg";

function StarGlyph({ filled, size }: { filled: boolean; size: number }) {
  return (
    <svg width={size} height={size} viewBox="0 0 16 16" aria-hidden="true" className="block">
      <path
        d="M8 1.6l1.95 4.02 4.4.6-3.2 3.08.78 4.38L8 11.6l-3.93 2.08.78-4.38-3.2-3.08 4.4-.6z"
        fill={filled ? "currentColor" : "none"}
        stroke="currentColor"
        strokeWidth="1.3"
        strokeLinejoin="round"
      />
    </svg>
  );
}

/// The model list's scroller: the ScrollArea viewport.
const MODELS_VIEWPORT = "acpmux-mp-models-viewport";

type ModelRowProps = {
  rowId: string;
  modelId: string;
  index: number;
  /** The list's model rows, for aria-setsize: only the rows near the viewport are in the DOM. */
  setsize: number;
  name: string;
  active: boolean;
  checked: boolean;
  /** The "used here" mark, on the row the chat ran while another harness's pick is held. */
  used?: ComponentProps<typeof UsedMark>["look"];
  /** The row's harness mark (Starred and search list several harnesses). */
  showMark: boolean;
  mark?: string;
  /** Searched effort and fast mode the pick lands with ("High · Fast"). */
  combo?: string;
  /** The plan's included model: what it costs and its data tier, beside the name. */
  note?: string;
  unavailable?: string;
  /** Why the row is disabled, its tooltip. */
  reason?: string;
  /** The update for a release-only model (Update Codex), replacing the unavailable note. */
  update?: ReactNode;
  disabled: boolean;
  favorite: boolean;
  starLabel: string;
  starTitle: string;
  style: CSSProperties;
  onHover(index: number): void;
  onPick(index: number): void;
  onStar(modelId: string): void;
};

/// One model row. Props are values and stable callbacks, and `style` is stable while the row
/// keeps its place (virtualRowStyle), so hover re-renders only the two rows whose highlight moves,
/// and scroll only newly shown rows.
const ModelRow = memo(function ModelRow({
  rowId,
  modelId,
  index,
  setsize,
  name,
  active,
  checked,
  used,
  showMark,
  mark,
  combo,
  note,
  unavailable,
  reason,
  update,
  disabled,
  favorite,
  starLabel,
  starTitle,
  style,
  onHover,
  onPick,
  onStar,
}: ModelRowProps) {
  return (
    <div className="group relative flex items-center" style={style}>
      <PickerOption
        type="button"
        id={rowId}
        data-key={`model:${modelId}`}
        selected={active}
        aria-checked={checked}
        aria-posinset={index + 1}
        aria-setsize={setsize}
        className={`acpmux-mp-row ${modelRow} ${rowFill(active)} ${checked ? "pr-14" : "pr-8"}${active ? " acpmux-mp-active" : ""}`}
        onPointerEnter={() => onHover(index)}
        title={reason}
        disabled={disabled}
        onClick={() => onPick(index)}
        active={active}
      >
        {showMark && <AgentMark agent={mark} size={14} reserve />}
        <span className="acpmux-menu-label min-w-0 truncate">{name}</span>
        {used && <UsedMark look={used} />}
        <span className="flex-1" />
        {note && (
          <span className="min-w-0 shrink truncate text-detail text-dim" data-included-note="">
            {note}
          </span>
        )}
        {combo !== undefined && <span className="acpmux-mp-combo flex-none text-detail text-dim">{combo}</span>}
        {unavailable && !update && <span className="flex-none text-detail text-dim">{unavailable}</span>}
      </PickerOption>
      {update}
      <span className="pointer-events-none absolute right-1.5 flex items-center">
        <Button
          bare
          type="button"
          className={`acpmux-mp-favorite pointer-events-auto grid size-6 cursor-default place-items-center rounded-control border-0 bg-transparent p-0 text-muted hover:text-fg ${favorite ? "" : "invisible group-hover:visible focus-visible:visible"}`}
          aria-label={starLabel}
          aria-pressed={favorite}
          title={starTitle}
          onClick={() => onStar(modelId)}
        >
          <StarGlyph filled={favorite} size={14} />
        </Button>
        {checked && (
          <span className="grid size-6 place-items-center acpmux-mp-check">
            <CheckIcon />
          </span>
        )}
      </span>
    </div>
  );
});

/// A scroller's height, or the window's when unlaid out (JSDOM), so the list still draws rows.
const laidOutHeight = (scroller: Element, height: number) =>
  height || (scroller.ownerDocument.defaultView?.innerHeight ?? 0);

/// Where model rows sit in their scroller: the spacer's offset (folder profiles and the Connect
/// row come first), the row height (--ui-row-height), and the scroller's height.
type RowsView = { margin: number; row: number; height: number };

/// Draws only the model rows in view plus one viewport each side, and the active row (so
/// aria-activedescendant names a DOM row), in a spacer as tall as all rows: long catalogs (router
/// hundreds, cross-harness search) stay cheap. Rows share one height, so the range is arithmetic
/// on scroll position. Rows scroll with the rest of the list in its ScrollArea. The active row
/// scrolls into view (nearest edge) when it changes, on open and arrow moves, in the same commit.
function ModelRows({
  count,
  active,
  activeKey,
  renderRow,
}: {
  count: number;
  active: number;
  /** Changes when the active row does (its element id). */
  activeKey: string | undefined;
  renderRow(index: number, style: CSSProperties): ReactNode;
}) {
  const space = useRef<HTMLDivElement>(null);
  const scroller = () => space.current?.closest<HTMLElement>(`.${MODELS_VIEWPORT}`) ?? null;
  const measure = (): RowsView | undefined => {
    const node = space.current;
    const viewport = scroller();
    if (!node || !viewport) return undefined;
    const row = node.querySelector<HTMLElement>('[role="option"]')?.offsetHeight || 28;
    return {
      margin: node.getBoundingClientRect().top - viewport.getBoundingClientRect().top + viewport.scrollTop,
      row,
      height: laidOutHeight(viewport, viewport.clientHeight),
    };
  };
  const [view, setView] = useState<RowsView>();
  const [top, setTop] = useState(0);
  // The active row last brought into view, and the scroll position that took.
  const [followed, setFollowed] = useState<string>();
  const [scrollTo, setScrollTo] = useState<number>();
  if (view && followed !== activeKey) {
    setFollowed(activeKey);
    if (activeKey !== undefined && active >= 0 && active < count) {
      const rowTop = view.margin + active * view.row;
      const next =
        rowTop < top ? rowTop : rowTop + view.row > top + view.height ? rowTop + view.row - view.height : top;
      if (next !== top) {
        setTop(next);
        setScrollTo(next);
      }
    }
  }
  const pendingCommitMeasure = useRef(false);
  const pendingScrollTo = useRef<number | undefined>(undefined);
  useLayoutEffect(() => {
    const viewport = scroller();
    if (!viewport) return;
    const doc = viewport.ownerDocument;
    let lastView: RowsView | undefined;
    let observing = false;
    let pendingScroll = false;
    let pendingMeasure = false;
    const scrolled = () => {
      if (isPageHidden(doc)) {
        pendingScroll = true;
        return;
      }
      pendingScroll = false;
      setTop(viewport.scrollTop);
    };
    scrolled();
    viewport.addEventListener("scroll", scrolled, { passive: true });
    const stopResize = observeElementResize(viewport, () => {
      if (isPageHidden(doc)) {
        pendingMeasure = true;
        return;
      }
      if (viewport.clientHeight <= 0 && viewport.clientWidth <= 0) return;
      const next = measure();
      if (!next || (lastView && sameView(lastView, next))) return;
      const commit = () => {
        lastView = next;
        setView((previous) => (previous && sameView(previous, next) ? previous : next));
      };
      return observing ? () => flushSync(commit) : commit;
    });
    observing = true;
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) return;
      const targetScroll = pendingScrollTo.current;
      if (targetScroll !== undefined) {
        pendingScrollTo.current = undefined;
        viewport.scrollTop = targetScroll;
        setScrollTo(undefined);
        setTop(viewport.scrollTop);
        pendingScroll = false;
      } else if (pendingScroll) {
        pendingScroll = false;
        setTop(viewport.scrollTop);
      }
      if (pendingMeasure || pendingCommitMeasure.current) {
        pendingMeasure = false;
        pendingCommitMeasure.current = false;
        if (viewport.clientHeight > 0 || viewport.clientWidth > 0) {
          const next = measure();
          if (next) {
            lastView = next;
            setView((previous) => (previous && sameView(previous, next) ? previous : next));
          }
        }
      }
    }, doc);
    return () => {
      stopVisibility();
      viewport.removeEventListener("scroll", scrolled);
      stopResize();
    };
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- subscribes once; `scroller` and `measure` read refs.
  }, []);
  // After each render: the rows' start may move (a folder row above loads), and a jump's scroll
  // lands; the write is read back since the scroller clamps. Each state set keeps its value when
  // nothing moved, so renders settle.
  // oxlint-disable-next-line react-hooks/exhaustive-deps -- reads the layout each commit; settles as above.
  useLayoutEffect(() => {
    const viewport = scroller();
    const doc = viewport?.ownerDocument;
    if (isPageHidden(doc)) {
      pendingCommitMeasure.current = true;
      if (scrollTo !== undefined) pendingScrollTo.current = scrollTo;
      return;
    }
    pendingCommitMeasure.current = false;
    if (viewport && scrollTo !== undefined) {
      pendingScrollTo.current = undefined;
      viewport.scrollTop = scrollTo;
      setScrollTo(undefined);
      setTop(viewport.scrollTop);
    }
    const next = measure();
    if (next) setView((previous) => (previous && sameView(previous, next) ? previous : next));
  });
  const indexes: number[] = [];
  const hasActive = active >= 0 && active < count;
  if (view) {
    const span = Math.max(1, Math.ceil(view.height / view.row));
    const first = Math.max(0, Math.floor((top - view.margin) / view.row) - span);
    const last = Math.min(count - 1, Math.floor((top - view.margin + view.height) / view.row) + span);
    if (hasActive && active < first) indexes.push(active);
    for (let index = first; index <= last; index++) indexes.push(index);
    if (hasActive && active > last) indexes.push(active);
  } else if (hasActive) indexes.push(active);
  const row = view?.row ?? 28;
  return (
    <div ref={space} className="acpmux-mp-model-rows" style={{ position: "relative", height: count * row }}>
      {indexes.map((index) => renderRow(index, virtualRowStyle(index * row, row)))}
    </div>
  );
}

const sameView = (a: RowsView, b: RowsView) =>
  Math.abs(a.margin - b.margin) < 0.5 && a.row === b.row && a.height === b.height;

/// The composer model picker: one harness-and-model button opens a stable two-column picker. The
/// search field focuses immediately, and the selected harness's fixed model order keeps keyboard
/// muscle memory.
/// Bounded LRU cache for quick-model search text, kept outside ModelPicker so React Compiler
/// optimizes the component without mutating a render-scoped variable.
function loadFavoriteModels(): Set<string> {
  try {
    const stored = globalThis.localStorage?.getItem("cmux.model-picker.favorites");
    return stored ? new Set(JSON.parse(stored) as string[]) : new Set<string>();
  } catch {
    return new Set<string>();
  }
}

function saveFavoriteModels(next: ReadonlySet<string>): void {
  try {
    globalThis.localStorage?.setItem("cmux.model-picker.favorites", JSON.stringify([...next]));
  } catch {
    // Storage is optional in gallery and private browsing contexts.
  }
}

function withQuickSearchCache(
  search: (typed: ParsedQuery) => QuickModel[],
  parse: (text: string) => ParsedQuery,
): (text: string, typed?: ParsedQuery) => QuickModel[] {
  const kept = new Map<string, QuickModel[]>();
  return (text: string, typed?: ParsedQuery): QuickModel[] => {
    if (typed) return search(typed);
    let rows = kept.get(text);
    if (rows) kept.delete(text);
    else {
      acpmuxPerf.render("modelPicker:quickSearch"); // One search per typed text, not per menu render.
      rows = search(parse(text));
      if (kept.size >= 64) kept.delete(kept.keys().next().value!);
    }
    kept.set(text, rows);
    return rows;
  };
}

function useStabilizedModelPickerProps(given: ModelPickerProps): ModelPickerProps {
  const sameCatalog = useSameRows(given.catalog);
  const { catalog: _given, ...rest } = given;
  const stableRest = useStableProps(rest);
  return { ...stableRest, catalog: sameCatalog as ModelPickerProps["catalog"] };
}

export function ModelPicker(given: ModelPickerProps) {
  // ComposerPickers builds `catalog`, `fork`, `signedOut` and its handlers again on every render (a
  // typed key in the prompt is one). New arrays and functions with the same content made every memo
  // below run again: a new catalog made new HarnessChoice objects, so `sectionsFor`'s cache missed and
  // the search index, Starred and the compact menu's rows were all rebuilt for every key once the
  // picker had opened (`hasOpened`), about 45 ms a key (CMUX-2092). Same content is now the same
  // value, and each handler calls the newest one (stableProps.ts). Every function prop but
  // `measureRoom` is an event handler; `measureRoom` is read at layout time, through the newest one.
  // The catalog is compared row by row without reading its rows' getters (`models` is lazy).
  const props = useStabilizedModelPickerProps(given);
  const {
    catalog,
    harness,
    label,
    chip,
    switching,
    onLand,
    onHarness,
    onHarnessHint,
    onHarnessEnable,
    onCombo,
    fastMode,
    catalogRefresh,
    signedOut,
    onLogIn,
    claudeConnect,
    usage,
    reasoningMenu,
    fork,
    onSetUpPick,
    onAddAgent: addAgent,
  } = props;
  const quick = reasoningMenu ? undefined : props.quick;
  const layoutEffort = reasoningMenu ? props.quick?.effort : undefined;
  acpmuxPerf.render("composer:model");
  const signInCtx = useSignIn();
  const signInHarnessAuth = signInCtx?.harnessAuth;
  const signInActiveFamilyRoutes = signInCtx?.activeFamilyRoutes;
  const cloudSetup = useContext(CloudServedContext);
  const cloudServed = cloudSetup?.served;
  const linkedClaude = cloudSetup?.linkedClaude;
  const openConnectionSettings = cloudSetup?.openSettings;
  const pickerState = useCallback(
    (entry: Pick<HarnessChoice, "id" | "folder">) => {
      if (entry.folder) return cloudServed ? "unsupported" : undefined;
      if (cloudServed) return cloudPickerState(cloudServed, entry.id);
      return undefined;
    },
    [cloudServed],
  );
  // A linked guest can use credentials the Settings sign-in probe can't see.
  const offersLinkedClaudeConnect = useCallback(
    (entry: Pick<HarnessChoice, "id">) => entry.id === "claude" && linkedClaude?.families.claude === false,
    [linkedClaude],
  );
  const cloudNeedsConnection = useCallback(
    (entry: Pick<HarnessChoice, "id" | "folder">) => {
      const state = pickerState(entry);
      return state === "disconnected" || state === "unsupported";
    },
    [pickerState],
  );
  // A gateway is configured in Models. It has no local executable.
  const connectProvider = useCallback(
    (entry: HarnessChoice) => {
      const cloudState = pickerState(entry);
      return isConnectProviderEntry(entry, {
        ...(cloudState !== undefined ? { cloudState } : {}),
        ...(signedOut !== undefined ? { signedOut } : {}),
        ...(signInHarnessAuth !== undefined ? { harnessAuth: signInHarnessAuth } : {}),
      });
    },
    [pickerState, signedOut, signInHarnessAuth],
  );
  const missingHere = useCallback(
    (entry: HarnessChoice) =>
      pickerState(entry) === undefined && entry.notInstalled === true && !connectProvider(entry),
    [pickerState, connectProvider],
  );
  const staleHere = useCallback(
    (entry: HarnessChoice) => pickerState(entry) === undefined && !!entry.unavailable,
    [pickerState],
  );
  const sessionAuth = props.sessionAuth;
  /// The local login command; Cloud readiness replaces local install and sign-in when known.
  const loginFor = useCallback(
    (entry: HarnessChoice) => {
      const cloudState = pickerState(entry);
      return resolveEntryLogin(
        entry,
        {
          ...(cloudState !== undefined ? { cloudState } : {}),
          ...(signedOut !== undefined ? { signedOut } : {}),
          ...(signInHarnessAuth !== undefined ? { harnessAuth: signInHarnessAuth } : {}),
          ...(signInActiveFamilyRoutes !== undefined ? { activeFamilyRoutes: signInActiveFamilyRoutes } : {}),
          ...(harness !== undefined ? { harness } : {}),
          ...(props.harnessFixed !== undefined ? { harnessFixed: props.harnessFixed } : {}),
          ...(sessionAuth !== undefined ? { sessionAuth } : {}),
          catalog,
        },
        listsNoModels,
      );
    },
    [
      pickerState,
      signedOut,
      signInHarnessAuth,
      signInActiveFamilyRoutes,
      catalog,
      props.harnessFixed,
      harness,
      sessionAuth,
    ],
  );
  const needsSetup = useCallback(
    (entry: HarnessChoice) =>
      connectProvider(entry) || missingHere(entry) || cloudNeedsConnection(entry) || loginFor(entry) !== undefined,
    [cloudNeedsConnection, loginFor, missingHere, connectProvider],
  );
  const blockedProbe = useCallback(
    (entry: HarnessChoice) =>
      staleHere(entry) && !launchSuffix(entry.id) && !(props.harnessFixed && entry.ids.includes(harness ?? "")),
    [staleHere, props.harnessFixed, harness],
  );
  /// A family Cloud can run with no connection yet. It lists models, levels and Fast as locally,
  /// with saved picks, plus a Connect row, matching the local picker.
  const cloudDisconnected = useCallback(
    (entry: Pick<HarnessChoice, "id" | "folder">) => pickerState(entry) === "disconnected",
    [pickerState],
  );
  /// Whether `entry`'s models list: set up here, or a Cloud family awaiting connection.
  const listsModels = useCallback(
    (entry: HarnessChoice) => (!needsSetup(entry) && !blockedProbe(entry)) || cloudDisconnected(entry),
    [cloudDisconnected, needsSetup, blockedProbe],
  );
  /// A harness the search and rail offer: set up here, or one a pick sets up (onSetUpPick).
  const offered = useCallback(
    (entry: HarnessChoice) =>
      !connectProvider(entry) &&
      !blockedProbe(entry) &&
      (!needsSetup(entry) || (pickerState(entry) === undefined && onSetUpPick !== undefined)),
    [needsSetup, onSetUpPick, pickerState, blockedProbe, connectProvider],
  );
  /// A pick of `model` on a harness needing setup goes to the composer, which installs, signs in
  /// and starts the chat on it. False when the harness is set up.
  const setUpPick = (owner: HarnessChoice, model: string, effort?: string, fast?: boolean) => {
    if (pickerState(owner) !== undefined || !needsSetup(owner) || !onSetUpPick) return false;
    const login = loginFor(owner);
    onSetUpPick({
      harness: owner.acpmuxHarness ?? owner.id,
      name: owner.name,
      model,
      ...(effort ? { effort } : {}),
      ...(fast ? { fast: true } : {}),
      notInstalled: owner.notInstalled === true,
      ...(login ? { login } : {}),
    });
    return true;
  };
  /// Install for a missing harness: the composer's in-place setup with no model (a pick of none).
  const installHere = useCallback(
    (owner: HarnessChoice) =>
      pickerState(owner) === undefined && onSetUpPick
        ? () =>
            onSetUpPick({
              harness: owner.acpmuxHarness ?? owner.id,
              name: owner.name,
              model: "",
              notInstalled: owner.notInstalled === true,
            })
        : undefined,
    [pickerState, onSetUpPick],
  );
  const t = useT();
  const showChipIcon = useModelChipIcon();
  // The Default row's name follows the pane language (`sectionsFor`), so model rows do too.
  const lang = usePaneLanguage();
  const newTab = useContext(OnNewTab);
  /// The chat's agent CLI has an update (hq#2569 #12): a row in the menu and the picker and a line
  /// in the chip's tooltip, never a banner over the chat. Never a dot on the chip: drawn between the
  /// model and its effort it read "Opus 5.5 • Medium" (Leo 2026-10-21: "We hate the dot").
  const update = useUpdateOffer();
  /// Every agent CLI with an update (Leo 2026-11-12, ask-3fdf0982ec): drawn where `update` was.
  const updates = useHarnessUpdates();
  const updateText = update
    ? t("harness.outdated", { agent: update.agent, version: update.version, latest: update.latest })
    : undefined;
  const modelText = t(PICKER_LABELS.model);
  const searchText = t("picker.search");
  const harnessText = t("picker.harness");
  const noMatchesText = t("picker.noMatches");
  const starredText = t("picker.starred");
  const addHarnessText = props.addAgentLabel ?? t("modelPicker.addHarness");
  const fastText = t("picker.fastOn");
  const unavailableText = t("picker.unavailable");
  const notInstalledText = t("harnesses.notInstalled");
  const statusTexts = useMemo(
    () => ({
      notInstalled: notInstalledText,
      unavailable: unavailableText,
      checking: t("harnesses.checking"),
    }),
    [notInstalledText, unavailableText, t],
  );
  const signInNoteFor = useCallback(
    (entry: HarnessChoice) =>
      cloudNeedsConnection(entry)
        ? t(cloudPickerReason(cloudServed, entry.id))
        : connectProvider(entry) || loginFor(entry) !== undefined
          ? t("harnesses.signedOut")
          : undefined,
    [cloudNeedsConnection, cloudServed, loginFor, t, connectProvider],
  );
  const signInActionFor = useCallback(
    (entry: HarnessChoice) => {
      const id = entry.acpmuxHarness ?? entry.id;
      if (connectProvider(entry) && addAgent) {
        return { label: t("picker.cloud.connectFamily", { name: entry.name }), run: addAgent };
      }
      if (!cloudNeedsConnection(entry) && !offersLinkedClaudeConnect(entry)) {
        const login = loginFor(entry);
        return login && onLogIn ? { run: () => onLogIn(id, login) } : undefined;
      }
      if (!openConnectionSettings) return undefined;
      const family = cloudPickerFamily(cloudServed, id) ?? entry.family ?? id;
      return {
        label: t("picker.cloud.connectFamily", { name: entry.name }),
        run: () => openConnectionSettings(family),
      };
    },
    [
      cloudNeedsConnection,
      cloudServed,
      loginFor,
      offersLinkedClaudeConnect,
      onLogIn,
      openConnectionSettings,
      t,
      addAgent,
      connectProvider,
    ],
  );
  const modelRowId = (id: string) => `${menuId}-model-${encodeURIComponent(id)}`;
  const [open, setOpen] = useState(false);
  // The compact menu (QuickModelMenu) a click opens when `quick` is set; More models opens the full one.
  const [quickOpen, setQuickOpen] = useState(false);
  // Once opened, keep the lists through Base UI's close fade; only a never-opened picker skips
  // catalog work.
  const [hasOpened, setHasOpened] = useState(false);
  const modelsNeeded = hasOpened || open || quickOpen;
  // With Cloud picked, each opening rereads what serves Cloud (cloudServed.ts) so Connect rows
  // match Settings; the picker opens several ways, so this is their one sign.
  const refreshCloudServed = cloudSetup?.refresh;
  const refreshCloudServedRef = useRef(refreshCloudServed);
  useLayoutEffect(() => {
    refreshCloudServedRef.current = refreshCloudServed;
  });
  const shown = open || quickOpen;
  useRefreshOnPickerOpen(shown);
  useEffect(() => {
    if (shown) refreshCloudServedRef.current?.();
  }, [shown]);
  if (modelsNeeded && !hasOpened) setHasOpened(true);
  const [openHeight, setOpenHeight] = useState<number>();
  const [selectedHarness, setSelectedHarness] = useState(harness);
  const [activeHarness, setActiveHarness] = useState(0);
  const [query, setQuery] = useState("");
  const [active, setActive] = useState(0);
  const [olderOpen, setOlderOpen] = useState(false);
  const [favorites, setFavorites] = useState<Set<string>>(loadFavoriteModels);
  const [localRefreshStatus, setLocalRefreshStatus] = useState<"fetching" | "updated" | "error">();
  const root = useRef<HTMLSpanElement>(null);
  const trigger = useRef<HTMLButtonElement>(null);
  const menu = useRef<HTMLDivElement | null>(null);
  const settleMenu = usePopupSettle<HTMLDivElement>((node) => {
    menu.current = node;
  });
  const search = useRef<HTMLInputElement>(null);
  const restoreFocus = useRef(false);
  // A pick hands the keyboard to the composer's prompt, not the model button (promptFocus.ts).
  const toPrompt = useRef(false);
  const focusPrompt = usePromptFocus();
  // The compact menu's pick does the same once it has closed: while open it keeps the keyboard on
  // its rows, and its close leaves focus where the pick put it (ui/Menu.tsx).
  const quickPicked = useRef(false);
  // Inline effort picks use the compact menu's close path, so the prompt gets focus after the
  // harness option update, like a model pick.
  const quickEffort = quick?.effort;
  const menuId = useId();
  const allHarnesses = useMemo(
    () => uniqueHarnesses(catalog.filter((entry) => entry.id !== "unii" || harness === "unii")),
    [catalog, harness],
  );
  // A started chat lists its own harness alone. One acpmux hasn't listed yet (first open after
  // launch) keeps the whole rail. One that can fork lists its own and every `fork.targets` harness
  // with models, as a New Tab does; another's pick is held for the next message (Leo 2026-11-06:
  // "it should only need to necessarily fork when you enter a message on that new model").
  const ownHarness = useMemo(
    () => allHarnesses.filter((entry) => entry.ids.includes(harness ?? "")),
    [allHarnesses, harness],
  );
  const forkTargets = fork?.targets;
  const forkHarnesses = useMemo(
    () =>
      props.harnessFixed === true && forkTargets
        ? allHarnesses.filter(
            (entry) =>
              entry.ids.includes(harness ?? "") ||
              entry.ids.some((id) => forkTargets.has(id)) ||
              forkTargets.has(entry.acpmuxHarness ?? entry.id) ||
              entry.notInstalled === true ||
              !!entry.unavailable,
          )
        : undefined,
    [allHarnesses, forkTargets, harness, props.harnessFixed],
  );
  const harnessFixed = !cloudServed && props.harnessFixed === true && ownHarness.length > 0 && !forkHarnesses;
  const harnesses = cloudServed ? allHarnesses : harnessFixed ? ownHarness : (forkHarnesses ?? allHarnesses);
  // A started chat that can fork holds the pick its next message forks to, and while held marks
  // what it ran (UsedMark). With nothing held the running row's check says it; a second mark read
  // as an unexplained clock (Leo 2026-11-09, relaying Lucas: "What's this new clock icon?").
  const held = forkHarnesses ? fork?.held : undefined;
  const used = held ? (fork?.used ?? "glyph") : undefined;
  // A launch profile folded into its family's tab (pickerProfiles.ts) is no entry of its own.
  const heldEntry = held
    ? (harnesses.find((entry) => entry.ids.includes(held.harness)) ??
      harnesses.find((entry) => props.profiles?.[entry.id]?.some((profile) => profile.id === held.harness)))
    : undefined;
  // Folder profiles supply models and trust/enable state but are never harness choices or rail tabs.
  const railHarnesses = useMemo(() => harnesses.filter((entry) => !entry.folder), [harnesses]);
  // A started chat offers no Add harness… row: it adds none to the chat.
  const onAddAgent = props.harnessFixed || cloudServed ? undefined : addAgent;
  const navigableHarnesses = useMemo(
    () =>
      railHarnesses
        .map((entry, index) => ({ entry, index }))
        .filter(({ entry }) => entry.pickable && !blockedProfile(entry)),
    [railHarnesses],
  );
  const currentEntry = harnesses.find((entry) => entry.ids.includes(harness ?? ""));
  const current = currentEntry ?? harnesses[0];
  // The chip draws one harness: the one being switched to (or held for the next prompt), else the
  // running one. The menu opens on it and checks no row of the harness being left, so chip, rail and
  // list agree (cmux#66540: a switch from OpenCode drew "Claude Code" over OpenCode's tab). A
  // switch the summary already runs (harnessSwitch.ts) draws its picked model: a launch profile
  // folded into a family tab ("Claude Code SR2 internal") is in no tab's ids and drew its harness
  // name until the session answered (#65875). A switch not yet named draws its target harness.
  const switchingTo =
    switching && switching.harness !== harness && !current?.ids.includes(switching.harness) ? switching : undefined;
  const switchEntry = switchingTo ? harnesses.find((entry) => entry.ids.includes(switchingTo.harness)) : undefined;
  const chipEntry = switchingTo ? switchEntry : current;
  const currentCloudUnavailable =
    !!cloudServed && (!currentEntry || (cloudNeedsConnection(currentEntry) && !cloudDisconnected(currentEntry)));
  // The rail's first tab lists every harness's starred models; each row keeps its harness.
  const starredView = selectedHarness === STARRED;
  const selected = starredView
    ? undefined
    : (harnesses.find((entry) => entry.ids.includes(selectedHarness ?? "")) ?? current);
  const selectedSetup = selected && !cloudServed ? props.setups?.[selected.acpmuxHarness ?? selected.id] : undefined;
  const fastLocked = Boolean(
    (selected && cloudDisconnected(selected)) || (currentEntry && cloudDisconnected(currentEntry)),
  );
  const showFullFast = !currentCloudUnavailable && (!selected || pickerState(selected) !== "unsupported");
  // A typed query searches every harness; without one, the rail's tab picks the list.
  const vocabulary = useMemo(
    () => (modelsNeeded ? effortWords(harnesses.flatMap((entry) => entry.models)) : new Set<string>()),
    [harnesses, modelsNeeded],
  );
  // The words besides model names, and each model's other names: built in, plus the delivered catalog's.
  const searchWords = props.searchWords;
  const spellings = useMemo(() => queryWords(searchWords), [searchWords]);
  const searchOptions = useMemo((): SearchOptions<ModelChoice, HarnessChoice> => {
    const table = modelWordTable(searchWords);
    return {
      words: (model) => modelWords(table, model),
      modes: harnessModes,
      own: (entry) => entry.ids.includes(harness ?? ""),
    };
  }, [searchWords, harness]);
  const parsed = useMemo(() => parseQuery(query, vocabulary, spellings), [query, vocabulary, spellings]);
  // Switch Model's keys (Ctrl-Cmd-M by default) after the chip's tooltip.
  const switchModelShortcut = useShortcut(SHORTCUT_ACTIONS.switchModel);
  const searching = query.trim() !== "";
  // The chat's model, on its own harness's tab only.
  const runsHere = selected?.ids.includes(harness ?? "") ? props.model : undefined;
  // The search's keys, made once per catalog (and pane language) while open: a key filters with
  // them, typing on filters the last matches (modelSearch.ts).
  const searchIndex = useMemo(() => {
    if (!modelsNeeded) return undefined;
    // Counted for tests: a parent render with the same catalog builds no new index.
    acpmuxPerf.render("modelPicker:index");
    return new ModelSearchIndex(
      // A harness that isn't installed lists no models, in search too (Lucas 2026-11-25).
      harnesses.filter((entry) => entry.pickable && !blockedProfile(entry) && !missingHere(entry) && offered(entry)),
      (entry) => choicesFor(entry, lang),
      (entry) => entry.name,
      searchOptions,
    );
  }, [modelsNeeded, harnesses, missingHere, offered, lang, searchOptions]);
  const owners = useMemo(() => {
    const owner = new Map<ModelChoice, HarnessChoice>();
    if (!modelsNeeded) return owner;
    if (searching && searchIndex) {
      // searchModels' matches, in its order, from the index's keys (nothing per model per key).
      for (const row of searchIndex.find(parsed)) owner.set(row.model, row.entry);
    } else if (starredView) {
      const picked: { model: ModelChoice; entry: HarnessChoice; running: boolean }[] = [];
      const seen = new Map<string, number>();
      for (const entry of harnesses) {
        if (entry.folder || needsSetup(entry) || blockedProbe(entry)) continue;
        const running = entry.ids.includes(harness ?? "");
        for (const model of choicesFor(entry, lang)) {
          if (!favorites.has(model.id)) continue;
          const at = seen.get(model.id);
          if (at === undefined) {
            seen.set(model.id, picked.length);
            picked.push({ model, entry, running });
          } else if (running && !picked[at]!.running) {
            picked[at] = { model, entry, running };
          }
        }
      }
      for (const { model, entry } of picked) owner.set(model, entry);
    } else if (selected && listsModels(selected)) {
      // Every model past the top ones folds under More models until opened (cx-jqkx, cx-espus).
      const { latest, older } = shownSections(selected, runsHere, lang);
      const shown = olderOpen ? [...latest, ...older] : latest;
      // Another folder profile with only the informational Default row keeps its New chat row.
      const launchOnly =
        Boolean(selected.folder) &&
        !selected.ids.includes(harness ?? "") &&
        shown.every((model) => model.defaultChoice);
      if (!launchOnly) for (const model of shown) owner.set(model, selected);
    }
    return owner;
  }, [
    modelsNeeded,
    favorites,
    blockedProbe,
    harnesses,
    olderOpen,
    parsed,
    searchIndex,
    searching,
    selected,
    starredView,
    runsHere,
    needsSetup,
    listsModels,
    harness,
    lang,
  ]);
  const visible = useMemo(() => [...owners.keys()], [owners]);
  const rowCount = visible.length;
  // Memoized: shownSections scans the harness's models, and hover re-renders the picker.
  const olderCount = useMemo(
    () =>
      !modelsNeeded || searching || starredView || (selected && !listsModels(selected))
        ? 0
        : shownSections(selected, runsHere, lang).older.length,
    [modelsNeeded, searching, starredView, selected, listsModels, runsHere, lang],
  );
  // The host's own "fetching" ends as failed after the same bound as a press (Cursor, 2026-12-14:
  // a daemon answer that never came read "Refreshing models" for good, and each catalog update
  // cleared the press's own bounded failure). Only a change of the host's status starts it again.
  const hostStatus = catalogRefresh?.status;
  const hostBoundMs = catalogRefresh?.boundMs ?? CATALOG_REFRESH_BOUND_MS;
  const [hostOverdue, setHostOverdue] = useState(false);
  useEffect(() => {
    setHostOverdue(false);
    if (hostStatus !== "fetching") return;
    const bound = setTimeout(() => setHostOverdue(true), hostBoundMs);
    return () => clearTimeout(bound);
  }, [hostStatus, hostBoundMs]);
  const refreshStatus =
    localRefreshStatus ?? (hostStatus === "fetching" && hostOverdue ? "error" : (hostStatus ?? "idle"));
  const refreshCatalog = useCallback(() => {
    if (!catalogRefresh || refreshStatus === "fetching") return;
    setLocalRefreshStatus("fetching");
    // A refresh that never answers ends as failed, so the button can be pressed again.
    let settled = false;
    const settle = (status: "updated" | "error") => {
      if (settled) return;
      settled = true;
      clearTimeout(bound);
      setLocalRefreshStatus(status);
    };
    const bound = setTimeout(() => settle("error"), catalogRefresh.boundMs ?? CATALOG_REFRESH_BOUND_MS);
    try {
      Promise.resolve(catalogRefresh.refresh()).then(
        () => settle("updated"),
        () => settle("error"),
      );
    } catch {
      settle("error");
    }
  }, [catalogRefresh, refreshStatus, setLocalRefreshStatus]);
  const refreshDate = catalogRefresh?.date;
  const formattedRefreshDate = refreshDate
    ? intl
        .DateTimeFormat(currentLanguage(), {
          dateStyle: "medium",
          timeStyle: "short",
        })
        .format(new Date(refreshDate))
    : undefined;
  const refreshTitle = (() => {
    const label =
      refreshStatus === "fetching"
        ? t("picker.catalogRefreshing")
        : refreshStatus === "error"
          ? t("picker.catalogRefreshError")
          : formattedRefreshDate
            ? t("picker.catalogUpdated", { date: formattedRefreshDate })
            : t("picker.refreshCatalog");
    return formattedRefreshDate && (refreshStatus === "fetching" || refreshStatus === "error")
      ? `${label} · ${formattedRefreshDate}`
      : label;
  })();
  useEffect(() => {
    // A host event is authoritative: its fetching, updated or error state replaces the previous
    // click's local promise state.
    if (catalogRefresh?.status && catalogRefresh.status !== "idle") setLocalRefreshStatus(undefined);
  }, [catalogRefresh?.date, catalogRefresh?.status]);
  // Opens on the side with room for the picker's floor, not just its pre-load size: above the chip,
  // else below (Leo: the menu stays inside the page). New Tab goes below first (newTabComposer.ts).
  const menuStyle = useUiAnchor(trigger, menu, open, {
    side: newTab ? "below" : "above",
    align: "start",
    minHeight: MODEL_PICKER_MIN_HEIGHT,
    // Inside the chat column, never over the session rail or sidebar.
    boundary: CHAT_COLUMN,
  });
  useLayoutEffect(() => {
    if (!open) {
      setOpenHeight(undefined);
      return;
    }
    if (menuStyle.visibility !== "visible" || openHeight != null) return;
    const node = menu.current;
    if (!node) return;
    const height = Math.ceil(node.getBoundingClientRect().height);
    setOpenHeight(height);
    if (!cloudServed) rememberLocalPickerHeight(height);
  }, [cloudServed, menuStyle.visibility, open, openHeight]);
  // Quantize the narrow horizontal harness rail to whole cells: a fractional viewport leaves the max
  // scroll between snap points, clipping a mark at the far edge. Measure the stable menu container,
  // not the width we set; leave fitting rails alone.
  useLayoutEffect(() => {
    if (!open || menuStyle.visibility !== "visible") return;
    const rail = menu.current?.querySelector<HTMLElement>(".acpmux-mp-rail-scroll");
    const container = rail?.parentElement;
    const viewport = rail?.querySelector<HTMLElement>(".acpmux-mp-rail-viewport");
    const list = rail?.querySelector<HTMLElement>(".acpmux-mp-rail-list");
    if (!rail || !container || !viewport || !list) return;
    const matchMedia = globalThis.matchMedia;
    if (typeof matchMedia !== "function" || typeof globalThis.ResizeObserver !== "function") return;
    const media = matchMedia.call(globalThis, "(max-width: 407px)");
    const doc = rail.ownerDocument;
    let lastWidth: string | null | undefined;
    let pendingQuantize = false;
    const prepareQuantize = (): (() => void) | undefined => {
      if (isPageHidden(doc)) {
        pendingQuantize = true;
        return;
      }
      pendingQuantize = false;
      const next = planQuantizePickerRail(container, viewport, media.matches);
      if (next === undefined || next === lastWidth) return;
      return () => {
        lastWidth = next;
        if (next === null) rail.style.removeProperty("width");
        else rail.style.setProperty("width", next, "important");
      };
    };
    const quantize = () => prepareQuantize()?.();
    quantize();
    const observer = createSharedResizeObserver(prepareQuantize);
    observer.observe(container);
    observer.observe(list);
    media.addEventListener?.("change", quantize);
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!hidden && pendingQuantize) quantize();
    }, doc);
    return () => {
      stopVisibility();
      observer.disconnect();
      media.removeEventListener?.("change", quantize);
      rail.style.removeProperty("width");
    };
  }, [menuStyle.visibility, open, harnessFixed, railHarnesses.length]);
  const close = useCallback(
    (focus = true) => {
      restoreFocus.current = focus;
      setOpen(false);
      onHarnessHint?.(undefined);
    },
    [onHarnessHint, setOpen],
  );
  useEffect(() => {
    if (open) return;
    // A pick's prompt focus belongs to its own close: a reopen before the frames run cancels them;
    // the next close (Escape) returns to the model button.
    const picked = toPrompt.current;
    toPrompt.current = false;
    if (!restoreFocus.current) return;
    restoreFocus.current = false;
    // A pointerup can apply its default focus after React closes the popup, so defer restoring focus.
    // The second frame covers the narrow drill's late focus handoff (press-drag-release selection).
    const doc = trigger.current?.ownerDocument;
    let first = 0;
    let second = 0;
    let done = false;
    let stopVisibility: (() => void) | undefined;
    const cancel = () => {
      if (first) {
        cancelAnimationFrame(first);
        first = 0;
      }
      if (second) {
        cancelAnimationFrame(second);
        second = 0;
      }
    };
    const schedule = () => {
      if (done || first || second || isPageHidden(doc)) return;
      first = requestAnimationFrame(() => {
        first = 0;
        if (done || isPageHidden(doc)) return;
        second = requestAnimationFrame(() => {
          second = 0;
          if (done || isPageHidden(doc)) return;
          done = true;
          stopVisibility?.();
          stopVisibility = undefined;
          if (!(picked && focusPrompt())) trigger.current?.focus({ preventScroll: true });
        });
      });
    };
    stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) cancel();
      else schedule();
    }, doc);
    schedule();
    return () => {
      done = true;
      stopVisibility?.();
      cancel();
    };
  }, [open, focusPrompt]);
  // The compact menu stays open after a pick (#50998) and closes later (Escape, chip, outside press).
  // The prompt takes focus only when the close left it nowhere, never from a field the outside press
  // focused. Two frames, like the columns menu's return to the chip: a pointerup's focus lands first.
  useEffect(() => {
    if (quickOpen || !quickPicked.current) return;
    quickPicked.current = false;
    const doc = trigger.current?.ownerDocument;
    const view = doc?.defaultView;
    if (!doc || !view) {
      focusPrompt();
      return;
    }
    const hasRaf = typeof view.requestAnimationFrame === "function";
    let first: number | ReturnType<typeof view.setTimeout> | undefined;
    let second: number | ReturnType<typeof view.setTimeout> | undefined;
    let done = false;
    let stopVisibility: (() => void) | undefined;
    const cancelHandle = (handle: number | ReturnType<typeof view.setTimeout> | undefined) => {
      if (handle === undefined) return;
      if (hasRaf) view.cancelAnimationFrame(handle as number);
      else view.clearTimeout(handle as ReturnType<typeof view.setTimeout>);
    };
    const cancel = () => {
      cancelHandle(first);
      first = undefined;
      cancelHandle(second);
      second = undefined;
    };
    const frame = (run: () => void) => (hasRaf ? view.requestAnimationFrame(run) : view.setTimeout(run, 0));
    const schedule = () => {
      if (done || first !== undefined || second !== undefined || isPageHidden(doc)) return;
      first = frame(() => {
        first = undefined;
        if (done || isPageHidden(doc)) return;
        second = frame(() => {
          second = undefined;
          if (done || isPageHidden(doc)) return;
          done = true;
          stopVisibility?.();
          stopVisibility = undefined;
          const active = doc.activeElement;
          if (!active || active === doc.body || active === trigger.current || active.closest(".acpmux-cols"))
            focusPrompt();
        });
      });
    };
    stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) cancel();
      else schedule();
    }, doc);
    schedule();
    return () => {
      done = true;
      stopVisibility?.();
      cancel();
    };
  }, [quickOpen, focusPrompt]);
  const show = useCallback(() => {
    // A held pick of another harness opens on its tab (the next message runs it); a switch under way
    // opens on its target, the harness the chip names.
    const opensOn = heldEntry ?? switchEntry;
    setSelectedHarness(opensOn?.id ?? harness ?? current?.id);
    setActiveHarness(
      Math.max(
        0,
        railHarnesses.findIndex((entry) => (opensOn ? entry === opensOn : entry.ids.includes(harness ?? ""))),
      ),
    );
    setQuery("");
    // Cmd-Ctrl-M or automation over the compact menu: the full picker replaces it.
    setQuickOpen(false);
    // The fold opens closed; a session on a folded model has its row with the top ones, highlighted.
    setOlderOpen(false);
    setActive(
      Math.max(
        0,
        shownSections(current, current?.ids.includes(harness ?? "") ? props.model : undefined, lang).latest.findIndex(
          (model) => model.id === props.model,
        ),
      ),
    );
    setOpen(true);
    if (open) search.current?.focus();
    else trigger.current?.focus();
  }, [
    current,
    harness,
    heldEntry,
    switchEntry,
    lang,
    open,
    props.model,
    railHarnesses,
    setActive,
    setActiveHarness,
    setOlderOpen,
    setOpen,
    setQuery,
    setQuickOpen,
    setSelectedHarness,
  ]);
  const showRef = useRef(show);
  useLayoutEffect(() => {
    showRef.current = show;
  }, [show]);
  const toggle = open ? (_next: boolean) => close() : setOpen;
  const press = usePopoverTrigger(open, toggle, show, { popupId: menuId });
  const more = (typed?: string) => {
    setQuickOpen(false);
    show();
    if (typed) {
      setQuery(typed);
      setActive(0);
    }
  };
  useEscapeCloses(open, close);

  useLayoutEffect(() => {
    // The anchor's first render is hidden while measuring. Browsers can't focus search until the menu
    // is visible, though JSDOM accepts early focus.
    if (open && menuStyle.visibility === "visible") {
      search.current?.focus({ preventScroll: true });
    }
  }, [open, menuStyle.visibility]);
  // Keep the highlighted row in view (Lawrence 2026-10-09 recording: ArrowDown moved the highlight below
  // the visible rows). Nearest scroll moves only when the row is outside the viewport, so hover never
  // scrolls. The list draws only nearby rows, so ModelRows scrolls to the active row by index.
  const activeRowId = visible[active] ? modelRowId(visible[active].id) : undefined;
  useEffect(() => {
    if (!open) return;
    const away = (event: PointerEvent) => {
      if (!root.current?.contains(event.target as Node)) close(false);
    };
    const blur = () => close(false);
    // Capture phase, like Base UI's menus: a press outside only closes the picker and nothing under it
    // sees the press (menuPressGuard.ts).
    document.addEventListener("pointerdown", away, true);
    window.addEventListener("blur", blur);
    return () => {
      document.removeEventListener("pointerdown", away, true);
      window.removeEventListener("blur", blur);
    };
  }, [close, open]);
  // Parked under a New Tab page (unseen, inert): the page's own picker has the palette and key.
  const parked = useContext(ChatViewParked);
  useEffect(
    () =>
      parked
        ? undefined
        : registerPicker(modelText, () => {
            // A picker parked under a New Tab page (inert) is not the one to open.
            if (root.current?.closest("[inert]")) return;
            if (quick === undefined) showRef.current();
            else if (open) close();
            else setQuickOpen(true);
          }),
    [modelText, quick, open, close, parked],
  );
  useEffect(() => {
    if (parked) return;
    const key = (event: KeyboardEvent) => {
      // Cmd-Ctrl-M opens the picker (Lawrence 2026-10-08); typing then searches every harness.
      if (
        !event.defaultPrevented &&
        !event.isComposing &&
        event.keyCode !== 229 &&
        event.metaKey &&
        event.ctrlKey &&
        !event.altKey &&
        !event.shiftKey &&
        event.key.toLowerCase() === "m"
      ) {
        event.preventDefault();
        if (quick !== undefined) {
          // While the compact menu is visible, the full picker replaces it.
          // `open` stays false until `show` runs.
          if (open || quickOpen) showRef.current();
          else setQuickOpen(true);
        } else showRef.current();
      }
    };
    window.addEventListener("keydown", key);
    return () => window.removeEventListener("keydown", key);
  }, [quick, open, quickOpen, parked]);
  useEffect(() => {
    if (!open) setSelectedHarness(switchEntry?.id ?? harness);
  }, [harness, switchEntry?.id, open]);
  useEffect(() => {
    if (active >= rowCount) setActive(Math.max(rowCount - 1, 0));
  }, [active, rowCount]);

  /// The chat's level as `model` takes it: the same level, else the nearest listed, else the
  /// model's default; none if the model's levels are unknown.
  const carriedEffort = (model: ModelChoice) => carriedEffortForModel(props.effort, model);
  const selectModel = (model: ModelChoice) => {
    const owner = owners.get(model);
    if (model.unavailable || model.defaultChoice || !owner?.pickable || cloudDisconnected(owner) || blockedProbe(owner))
      return;
    // A typed effort/fast mode, or a model of another harness, lands as one combo. A plain pick of another
    // model keeps the chat's nearest level and its Fast where supported (#48444: model, reasoning and Fast
    // are independent; Codex resets its level on a switch).
    const carries = !searching && !(model.id === props.model && owner.ids.includes(harness ?? ""));
    const effort = searching
      ? landedEffort(model, parsed, harnessModes(owner).includes(parsed.mode ?? ""))
      : carries
        ? carriedEffort(model)
        : undefined;
    // Catalog capability data can lag the live session. Preserve an active Fast tier across a
    // plain model pick unless the target explicitly says it cannot use Fast.
    const fast = searching
      ? landedFast(model, parsed)
      : carries && model.fast !== false && fastMode !== undefined && fastModeIsOn(fastMode)
        ? true
        : undefined;
    if (needsSetup(owner)) {
      if (setUpPick(owner, model.id, effort, fast)) close();
      return;
    }
    toPrompt.current = true;
    const harnessId = owner.acpmuxHarness ?? owner.id;
    if (onCombo && (effort || fast || !owner.ids.includes(harness ?? ""))) {
      onCombo({ harness: harnessId, model: model.id, effort, fast });
      close();
      return;
    }
    if (!owner.ids.includes(harness ?? "")) {
      // A started chat that can fork holds the harness for its next message; it never switches.
      if (forkHarnesses) fork?.hold(harnessId);
      else if (owner.acpmuxHarness) onHarness?.(owner.acpmuxHarness);
      close();
      return;
    }
    onLand(model.id);
    close();
  };
  /// The compact menu's search: the full picker's search over the menu's harnesses. Rows name their
  /// harness when the menu has a rail, and carry the typed effort and fast mode ("gpt high fast") into the pick.
  // The compact menu searches these harnesses, through one index made once per catalog while the
  // picker is open (CMUX-2092: `searchModels` made every model's keys again on every key, and the menu
  // counted its rows with `find("")` on every render).
  const quickSearchable = useMemo(
    () =>
      harnesses.filter(
        (entry) =>
          entry.pickable &&
          !blockedProfile(entry) &&
          entry.folder?.state !== "needs-enable" &&
          // An uninstalled harness lists no models, also in search (Lucas 2026-11-25: "we
          // should not display their models if they are not installed"). Its tab offers Install.
          !missingHere(entry) &&
          offered(entry) &&
          // A harness whose probe failed has stale rows: search skips them unless it runs the chat.
          (!staleHere(entry) || entry.ids.includes(harness ?? "")),
      ),
    [harnesses, missingHere, offered, staleHere, harness],
  );
  // Only for the compact menu: the full picker searches `searchIndex`.
  const hasQuickMenu = quick !== undefined;
  const quickIndex = useMemo(() => {
    if (!modelsNeeded || !hasQuickMenu) return undefined;
    // Counted for tests, as `modelPicker:index`.
    acpmuxPerf.render("modelPicker:quickIndex");
    return new ModelSearchIndex(
      quickSearchable,
      (entry) => choicesFor(entry, lang),
      (entry) => entry.name,
      searchOptions,
    );
  }, [modelsNeeded, hasQuickMenu, quickSearchable, lang, searchOptions]);
  // One answer per typed text while what it reads stays the same: the menu asks again on each of its
  // renders (its row count reads `find("")`), and the same text is the same rows. A query handed in
  // already parsed (a typed /model command) is searched as given.
  const quickSearch = useMemo(() => {
    // Legacy Gemini CLI beside a working Antigravity (the Antigravity tab's preferred route, `leadRoute`)
    // lists after the ready harnesses, as one a pick signs in first: its sign-in reads unknown until its
    // own probe fails, and a start on it then fails (2026-12-06, a new profile: "neon xhigh" started a
    // signed-out Gemini CLI chat while Antigravity still listed only "default"). A chat that runs on
    // Gemini CLI keeps its place, as `leadRoute` keeps it.
    const antigravityWorks = quickSearchable.some((entry) => isAntigravityRoute(entry.id) && !needsSetup(entry));
    const behindAntigravity = (entry: HarnessChoice) =>
      antigravityWorks && entry.id === "gemini" && !entry.ids.includes(harness ?? "");
    const search = (typed: ParsedQuery): QuickModel[] => {
      // Harnesses set up here first, then those a pick signs in first, then legacy Gemini CLI beside a
      // working Antigravity (`behindAntigravity`).
      const rank = (entry: HarnessChoice) => (needsSetup(entry) || behindAntigravity(entry) ? 1 : 0);
      // A search before the picker ever opened (a typed /model command) has no kept index and makes one.
      const index = quickIndex ?? modelIndex(quickSearchable, lang, searchOptions);
      const found = index.findInOrder(typed);
      // The words the matches were found by: all of them, unless none fit and an effort still being
      // typed waited.
      const words = index.waited(typed) ? settledWords(typed) : typed.words;
      // A model several providers serve is one match, at its best-ranked provider's row.
      // One pass buckets the matches by harness (not one filter of every match per harness).
      const groupOf = new Map<ModelChoice, ModelChoice>();
      const byEntry = new Map<HarnessChoice, ModelChoice[]>();
      for (const match of found) {
        const list = byEntry.get(match.entry);
        if (list) list.push(match.model);
        else byEntry.set(match.entry, [match.model]);
      }
      for (const [entry, matches] of byEntry) {
        // The first match per id, as `matches.find` gave it.
        const byId = new Map<string, ModelChoice>();
        for (const match of matches) if (!byId.has(match.id)) byId.set(match.id, match);
        for (const group of groupChoices(matches, entry.ids.includes(harness ?? "") ? props.model : undefined))
          for (const member of group.offers ?? [group]) groupOf.set(byId.get(member.id)!, group);
      }
      const seen = new Set<ModelChoice>();
      const text = words.join(" ");
      const rows = found.flatMap(({ model: match, entry, at }) => {
        const model = groupOf.get(match) ?? match;
        if (seen.has(model)) return [];
        seen.add(model);
        const effort = landedEffort(model, typed, index.offersMode(at, typed));
        const fast = landedFast(model, typed);
        // Placed as the index places the harness (ModelSearchIndex.find), by the words the matches were found by.
        const tier =
          index.tier(at, words === typed.words ? typed : { ...typed, words }) +
          (index.holdsWords(at, text) ? 0 : FUZZY_TIER);
        // The menu heads each harness's matches with its name; one a pick signs in first says so.
        const setup = signInNoteFor(entry);
        const hint = [model.provider, effort, fast ? fastText : undefined, setup].filter(Boolean).join(" · ");
        const row = quickRow(entry.id, model);
        return [
          {
            ...row,
            ...(!harnessFixed ? { harness: entry.name } : {}),
            ...(hint ? { hint } : {}),
            ...(rank(entry) > 0 ? { rank: rank(entry) } : {}),
            ...(setup ? { setupNote: setup } : {}),
            ...(effort ? { effort } : {}),
            ...(fast ? { fast } : {}),
            ...(tier > 0 ? { tier } : {}),
            // As the full picker ranks (ModelSearchIndex.find): a match only by letters in order or
            // a typo comes after every match that holds the typed words.
            match: index.holdsWords(at, text) ? matchStrength(model.name, words) : 4,
          },
        ];
      });
      // Each harness's stronger matches first, then a line's higher versions (modelRank.ts).
      return [
        ...newestFirstBySection(
          rows,
          (row) => row.family,
          choiceName,
          (row) => row.match,
        ),
      ];
    };
    return withQuickSearchCache(search, (text) => parseQuery(text, vocabulary, spellings));
  }, [
    vocabulary,
    spellings,
    searchOptions,
    needsSetup,
    quickIndex,
    quickSearchable,
    lang,
    harness,
    props.model,
    signInNoteFor,
    fastText,
    harnessFixed,
  ]);
  // The compact menu's rail (Leo 2026-10-18): Starred if any model is starred, then each startable
  // harness with numbered top models and the rest under More models.
  const pickerStyle = useModelPickerStyle();
  const quickFamilies = useMemo(() => {
    // A started chat's compact menu lists its own harness's models with no rail; More models opens the
    // full picker, also railless. A folder profile is a machine choice, so it keeps the plain list.
    // Model Picker Style "menu" (chatDisplay.ts MODEL_PICKER_STYLE_KEY) makes every chip, a New Tab's
    // too, open the compact menu; More models still opens the full picker.
    if (!quick || (!cloudServed && (harnessFixed || current?.folder)) || pickerStyle === "menu") return undefined;
    // Keep the columns trigger mounted before its first press: replacing the list trigger as it opens
    // loses that click, so another popover never gets its outside dismissal. Rows stay lazy until open.
    if (!modelsNeeded) return [];
    const row = (entry: HarnessChoice, model: ModelChoice) => quickRow(entry.id, model);
    // A started chat that forks lists every harness, like a New Tab; its own stays the chat's.
    // Installed harnesses lead the rail, those to install follow (railOrder.ts).
    const startable = installedFirst(
      (!cloudServed && forkHarnesses ? allHarnesses : harnesses).filter(
        (entry) => !entry.folder && entry.pickable && !blockedProfile(entry),
      ),
    );
    const list: QuickFamily[] = [];
    for (const entry of startable) {
      const signInNote = signInNoteFor(entry);
      const signInAction = signInActionFor(entry);
      const missing = missingHere(entry);
      const locked = cloudDisconnected(entry);
      const { shown, more } = listsModels(entry)
        ? quickSections(entry, entry.ids.includes(harness ?? "") ? props.model : undefined, undefined, lang)
        : { shown: [], more: [] };
      const ownModelless = !missing && !signInNote && picksOwnModel(entry.family);
      // A failed local probe means stale models. A started chat keeps its working route; a named
      // launch setup can still start from its tab.
      const unavailable = blockedProbe(entry) && !signInNote && !(forkHarnesses && entry.ids.includes(harness ?? ""));
      // The status both pickers show (harnessStatus.ts): Not installed, Unavailable or Checking….
      const status = harnessStatus({
        ...(entry.checking ? { checking: true } : {}),
        missing,
        ...(signInNote ? { signInNote } : {}),
        unavailable,
        launchSetup: launchSuffix(entry.id) !== undefined,
      });
      const statusNote = columnStatusNote(status, statusTexts);
      const tabRow = (model: ModelChoice) => (locked ? { ...row(entry, model), disabled: true } : row(entry, model));
      // The level a new chat of this harness starts on: the one picked last on it (acpmux's saved
      // default, start_defaults.rs), else the catalog's.
      const startEffort = cloudServed
        ? undefined
        : catalog.find((candidate) => candidate.id === entry.id)?.start?.effort;
      // No model yet while its check is pending or never answered (an answer of no model reads the same).
      const awaitsModels =
        (status === "checking" || (status === undefined && !cloudServed && !ownModelless && !launchSuffix(entry.id))) &&
        !shown.length &&
        !more.length;
      const offersRefresh = !signInAction && (status === "unavailable" || awaitsModels) && !!catalogRefresh;
      const loginCommand =
        !cloudServed && !missing && !entry.accountName
          ? (entry.login ?? terminalLoginFor([], catalog, entry.acpmuxHarness ?? entry.id))
          : undefined;
      list.push({
        id: entry.id,
        name: entry.name,
        ...(startEffort ? { startEffort } : {}),
        ...(loginCommand ? { loginCommand } : {}),
        accountFamily: entry.family ?? entry.acpmuxHarness ?? entry.id,
        ...(entry.kind === CLAUDE_STDIO_KIND ? { ultracode: true } : {}),
        ...(hasAgentMark(entry.mark ?? entry.id) ? { mark: entry.mark ?? entry.id } : {}),
        ...(entry.accountName ? { accountName: entry.accountName } : {}),
        models: shown.map(tabRow),
        more: more.map(tabRow),
        ...(unavailable ? { unavailable: true } : {}),
        ...(ownModelless ? { note: t("picker.chiefOwnModel") } : {}),
        ...(statusNote ? { note: statusNote } : {}),
        // Refresh models also follows a check that answered with no model at all: Antigravity's
        // `agy` answers an empty list while its keychain read waits on macOS (2026-12-16: the tab
        // read "No models yet" with nothing to press), and a new check lists them.
        ...(offersRefresh
          ? {
              logIn: refreshCatalog,
              logInLabel: t(refreshStatus === "fetching" ? "picker.catalogRefreshing" : "picker.refreshCatalog"),
              // Refresh shows its result in this tab: the menu stays open (it closed on every press).
              logInKeepsOpen: true as const,
              // Its tab shown runs that check at once, as a person's ask (no background queue slot;
              // Antigravity's waited 7 min there, 2026-12-16). Never a Cloud harness or launch setup.
              ...(awaitsModels && !cloudServed && !launchSuffix(entry.id) ? { checksOnShow: true as const } : {}),
            }
          : {}),
        ...(missing ? { notInstalled: true } : {}),
        ...(!cloudServed && props.setups?.[entry.acpmuxHarness ?? entry.id]
          ? { setup: props.setups[entry.acpmuxHarness ?? entry.id] }
          : {}),
        ...(missing && entry.id === "vercel-ai-gateway" ? { setUpLabel: t("permission.external.openSettings") } : {}),
        // Install runs the CLI's installer in place when the composer can (harnessSetup.ts: install,
        // look again, sign in), with no model picked yet: the tab then lists its models
        // (cmux#68911: a started chat had no Install at all, only "Not installed").
        ...(missing && (installHere(entry) ?? onAddAgent)
          ? { setUp: (installHere(entry) ?? onAddAgent)!, ...(installHere(entry) ? { setUpInPlace: true } : {}) }
          : {}),
        ...(signInNote ? { note: signInNote } : {}),
        ...(pickerState(entry) === "unsupported" ? { cloudSoon: true } : {}),
        ...(locked ? { locked: true, cloudReason: signInNote } : {}),
        ...(signInAction ? { logIn: signInAction.run, logInLabel: signInAction.label } : {}),
        ...(!cloudServed && claudeConnect && claudeConnectHere(claudeConnect, entry)
          ? {
              connect: {
                ...claudeConnect,
                onConnect: () => claudeConnect.onConnect(agentBrand(entry.mark ?? entry.id)),
              },
            }
          : {}),
      });
    }
    // One tab per model family (QuickModelMenu's familyTabs): entries running one brand's models are
    // routes of its tab, chosen in the menu's Account row.
    const running = harness ?? current?.id;
    const rail = railByHarness(list, running, props.profiles, (route) => {
      if (cloudServed) {
        const state = cloudPickerState(cloudServed, route.id);
        if (state !== "unsupported" && state !== "disconnected") return route;
        const entry = {
          id: route.id,
          ids: [route.id],
          name: route.name,
          family: route.accountFamily,
          models: [],
          pickable: true,
        };
        const action = signInActionFor(entry);
        return {
          ...route,
          note: signInNoteFor(entry),
          logIn: action?.run,
          logInLabel: action?.label,
          cloudSoon: state === "unsupported",
          ...(state === "disconnected" ? { locked: true, cloudReason: signInNoteFor(entry) } : {}),
        };
      }
      if (signedOut?.[route.id] === undefined) return route;
      const entry = {
        id: route.id,
        ids: [route.id],
        name: route.name,
        family: route.accountFamily,
        models: [],
        pickable: true,
      };
      const action = signInActionFor(entry);
      return {
        ...route,
        note: signInNoteFor(entry),
        logIn: action?.run,
        logInLabel: action?.label,
      };
    });
    // A started chat lists models of its own harness and each profile Continue In… can take (Leo
    // 2026-11-06: "Everybody wants to see the models"), including launch profiles expanded from a folded
    // catalog family; a pick of another's is held for the next message, never a fork now. Uninstalled
    // and probe-failed harnesses stay on the rail (grayed out) so the person can install or check them.
    const filterFork = !cloudServed && !!forkTargets && !!forkHarnesses;
    const takes = (id: string) => id === current?.id || !!forkTargets?.has(id);
    const visibleRail = filterFork
      ? rail.filter((family) => takes(family.id) || family.notInstalled === true || family.unavailable === true)
      : rail;
    // Deduplicate Starred across routes of the same family (and harnesses sharing a model id),
    // preferring the chat's running harness, then each family tab's lead route, while keeping rail order.
    const tabs = familyTabs(visibleRail);
    const leadIds = new Set(tabs.map((tab) => leadRoute(tab, running).id));
    const tabOf = new Map(tabs.flatMap((tab) => tab.routes.map((route) => [route.id, tab.key] as const)));
    // A harness whose probe failed lends no stale rows to Starred, unless it runs the chat.
    const stale = (entry: HarnessChoice) => staleHere(entry) && !entry.ids.includes(harness ?? "");
    const starred: QuickModel[] = [];
    const seenStarred = new Map<string, { index: number; rank: number }>();
    for (const entry of startable) {
      if (needsSetup(entry) || stale(entry) || (filterFork && !takes(entry.id))) continue;
      const isRunning = entry.ids.includes(harness ?? "");
      const rank = isRunning ? 2 : leadIds.has(entry.id) ? 1 : 0;
      const tabKey = tabOf.get(entry.id);
      const grouped = groupChoices(
        choicesFor(entry, lang).filter((model) => favorites.has(model.id)),
        isRunning ? props.model : undefined,
      ).map((model) => row(entry, model));
      for (const model of grouped) {
        const keys = [model.id];
        if (tabKey && !model.provider) keys.push(`${tabKey}\u0000${model.name}`);
        const existing = keys.map((key) => seenStarred.get(key)).find((hit) => hit !== undefined);
        if (!existing) {
          const slot = { index: starred.length, rank };
          starred.push(model);
          for (const key of keys) seenStarred.set(key, slot);
        } else if (rank > existing.rank) {
          starred[existing.index] = model;
          existing.rank = rank;
          for (const key of keys) seenStarred.set(key, existing);
        }
      }
    }
    return starred.length
      ? [{ id: STARRED, name: starredText, starred: true, models: starred, more: [] }, ...visibleRail]
      : visibleRail;
  }, [
    modelsNeeded,
    quick,
    cloudServed,
    pickerStyle,
    harnessFixed,
    forkTargets,
    forkHarnesses,
    allHarnesses,
    harnesses,
    current?.id,
    current?.folder,
    signInNoteFor,
    signInActionFor,
    listsModels,
    needsSetup,
    cloudDisconnected,
    missingHere,
    staleHere,
    pickerState,
    onAddAgent,
    installHere,
    favorites,
    starredText,
    harness,
    lang,
    props.model,
    t,
    props.profiles,
    signedOut,
    claudeConnect,
    statusTexts,
    catalog,
    catalogRefresh,
    refreshCatalog,
    refreshStatus,
    props.setups,
    blockedProbe,
  ]);
  /// A compact-menu pick: this harness's model lands in place; another harness's starts a chat there.
  /// A searched row with effort or fast mode lands as one combo. Returns true when the pick sets its
  /// harness up first (install, sign-in), which the menu shows.
  const pickQuick = (model: QuickModel): boolean => {
    const owner = harnesses.find((entry) => entry.id === model.family);
    if (!owner || model.disabled || !owner.pickable) return false;
    const here = owner.ids.includes(harness ?? "");
    if (blockedProbe(owner)) return false;
    if (needsSetup(owner)) return setUpPick(owner, model.id, model.effort, model.fast);
    const harnessId = owner.acpmuxHarness ?? owner.id;
    if (onCombo && (model.effort || model.fast || !here)) {
      onCombo({ harness: harnessId, model: model.id, effort: model.effort, fast: model.fast });
      return false;
    }
    if (here) {
      onLand(model.id);
      return false;
    }
    // A started chat that can fork holds the harness for its next message; it never switches.
    if (forkHarnesses) fork?.hold(harnessId);
    else if (owner.acpmuxHarness) onHarness?.(owner.acpmuxHarness);
    return false;
  };
  useEffect(() =>
    registerModelCommand((text) => {
      const typed = parseQuery(text, effortWords(harnesses.flatMap((entry) => entry.models)), spellings);
      if (!typed.effort && !typed.mode && !typed.fast) return undefined;
      // A submitted command must match every word, including the last.
      // A command lands exactly what it names: the search lists a model that lacks the level at its
      // nearest one, which a command does not take.
      const named = typed.mode ?? typed.effort;
      const candidates = quickSearch(text, { ...typed, typing: undefined }).filter(
        (row) =>
          !row.disabled &&
          !row.setupNote &&
          (!named || row.effort?.toLowerCase() === named) &&
          (!typed.fast || row.fast === true),
      );
      const currentRoute = candidates.filter((row) => row.family === current?.id);
      const matches = currentRoute.length ? currentRoute : candidates;
      if (matches.length !== 1 || !typed.words.length) {
        return matches.length ? matches.map((row) => row.id).join(", ") : t("picker.noMatchesFor", { query: text });
      }
      pickQuick(matches[0]!);
      return true;
    }),
  );
  /// A compact-menu pick from the rail or search: the prompt takes the keyboard once it closes.
  const pickQuickToPrompt = (model: QuickModel) => {
    quickPicked.current = true;
    return pickQuick(model);
  };
  /// An Account pick: the harness's other profile starts a chat there, or in a started chat is held
  /// as the next message's fork target. `id` is an acpmux profile; one a tab folded
  /// (pickerProfiles.ts) is no harness entry.
  /// False when the pick is refused (nothing launched or held), so the menu stays open on that route's tab.
  const pickProfile = (id: string): boolean => {
    const state = cloudPickerState(cloudServed, id);
    if (id === harness) return true;
    if (state === undefined && signedOut?.[id] !== undefined) return false;
    if (state === "unsupported" || state === "disconnected") return false;
    const owner = allHarnesses.find((entry) => entry.id === id);
    if (owner && (needsSetup(owner) || staleHere(owner))) return false;
    const target = owner?.acpmuxHarness ?? id;
    if (forkTargets && props.harnessFixed) {
      // The route's label as the menu shows it ("Claude (work)"), for the chip and tooltip.
      const name = quickFamilies?.find((family) => family.id === id)?.name ?? owner?.name;
      if (!forkTargets.has(target)) return false;
      fork?.hold(target, name);
    } else if (!harnessFixed) onHarness?.(target);
    return true;
  };
  const addHarness = () => {
    close();
    onAddAgent?.();
  };
  const toggleFavorite = useCallback(
    (modelId: string) => {
      setFavorites((current) => {
        const next = new Set(current);
        if (next.has(modelId)) next.delete(modelId);
        else next.add(modelId);
        saveFavoriteModels(next);
        return next;
      });
    },
    [setFavorites],
  );
  // Row handlers take the row's index and keep stable identity, so a memoized row re-renders only when
  // its own values change; a pick reads the list as last drawn.
  const hoverRow = useCallback((index: number) => setActive(index), [setActive]);
  const pickLatest = useRef<(index: number) => void>(() => {});
  useLayoutEffect(() => {
    pickLatest.current = (index) => {
      const model = visible[index];
      if (model) selectModel(model);
    };
  });
  const pickRow = useCallback((index: number) => pickLatest.current(index), []);
  /// Shows a rail tab's models (click or arrow key); `clear` drops the typed query.
  const showTab = (id: string | undefined, index: number, clear = false) => {
    setActiveHarness(index);
    if (clear && query) setQuery("");
    else if (searching) return;
    if (id === undefined || id === selectedHarness) return;
    setSelectedHarness(id);
    setOlderOpen(false);
    setActive(0);
  };
  // Add is an action after the pickable harnesses, not a harness selection.
  const addRailIndex = railHarnesses.length;
  const nextRailIndex = (from: number, step: number) => {
    const stops = [-1, ...navigableHarnesses.map(({ index }) => index), ...(onAddAgent ? [addRailIndex] : [])];
    const position = stops.indexOf(from);
    if (position < 0) {
      return (
        (step > 0 ? stops.find((index) => index > from) : [...stops].reverse().find((index) => index < from)) ?? -1
      );
    }
    return stops[(position + step + stops.length) % stops.length]!;
  };
  const focusRail = (index: number) => {
    setActiveHarness(index);
    if (index === addRailIndex && onAddAgent) {
      menu.current?.querySelector<HTMLButtonElement>(".acpmux-mp-add-harness")?.focus();
      return;
    }
    if (index < 0) {
      menu.current?.querySelector<HTMLButtonElement>(".acpmux-mp-rail-tab[aria-label]")?.focus();
      return;
    }
    menu.current?.querySelector<HTMLElement>(`[data-harness-index="${index}"]`)?.focus();
  };
  const moveRail = (from: number, step: number) => {
    const next = nextRailIndex(from, step);
    if (next === addRailIndex && onAddAgent) {
      focusRail(next);
    } else if (next < 0) {
      showTab(STARRED, -1);
      focusRail(-1);
    } else {
      showTab(railHarnesses[next]?.id, next);
      focusRail(next);
    }
  };
  const move = (step: number) => {
    // An empty search still has a rail action: ArrowDown reaches Add harness instead of trapping focus
    // in the search field.
    if (step > 0 && rowCount === 0 && onAddAgent) {
      focusRail(addRailIndex);
      return;
    }
    // Moving down past the last row opens the More models fold, so keys reach every model.
    if (step > 0 && !olderOpen && olderCount > 0 && active >= visible.length - 1) {
      setOlderOpen(true);
      setActive(visible.length);
      return;
    }
    setActive((index) => (rowCount ? (index + step + rowCount) % rowCount : 0));
  };
  const keyDown = (event: ReactKeyboardEvent<HTMLInputElement>) => {
    // Candidate acceptance belongs to the IME. WebKit can report only keyCode 229 on commit.
    if (event.nativeEvent.isComposing || event.keyCode === 229) return;
    if (event.target === search.current) {
      fieldStyleKeys(event);
      if (event.defaultPrevented) return;
    }
    const shortcut = event.ctrlKey && ["n", "p", "j", "k"].includes(event.key.toLowerCase());
    if (shortcut) {
      event.preventDefault();
      move(["n", "j"].includes(event.key.toLowerCase()) ? 1 : -1);
    } else if (event.key === "ArrowDown") {
      event.preventDefault();
      move(1);
    } else if (event.key === "ArrowUp") {
      event.preventDefault();
      move(-1);
    } else if (event.key === "ArrowLeft" && !query && !harnessFixed) {
      event.preventDefault();
      if (starredView) focusRail(-1);
      else if (cloudServed) focusRail(railHarnesses.findIndex((entry) => entry === selected));
      else focusRail(activeHarness);
    } else if (event.key === "Enter") {
      event.preventDefault();
      if (activeHarness === addRailIndex && onAddAgent) {
        addHarness();
        return;
      }
      const model = visible[active];
      if (model) selectModel(model);
      else return;
    } else if (
      /^[1-9]$/.test(event.key) &&
      !event.ctrlKey &&
      !event.altKey &&
      !query &&
      (!event.metaKey || Number(event.key) <= 4)
    ) {
      const model = visible[Number(event.key) - 1];
      if (model) {
        event.preventDefault();
        selectModel(model);
      }
    } else if (event.key === "Escape") {
      event.preventDefault();
      close();
      trigger.current?.focus();
    }
  };
  // `app.keyStyle`. The search field keeps its typing (Emacs' Ctrl-N/P already are its own); Vim's Esc
  // (Emacs' Ctrl-G) hands the keyboard to the model list, where j/k, gg/G, l, h, Esc act as the
  // field's arrows, Return, Left, Escape, and / returns to the field.
  const modelListTakesKeys = useKeyStyleSettings().keyStyle !== "standard";
  const modelsListElement = () => menu.current?.ownerDocument.getElementById(`${menuId}-models`) ?? null;
  const fieldStyleKeys = useListKeys({
    onCommand: (command) => {
      if (command === "list.next" || command === "list.previous") return move(command === "list.next" ? 1 : -1);
      const list = modelsListElement();
      if (command !== "list.leave" || !list || rowCount === 0) return false;
      focusRoute(list, "person", "key style list key", { preventScroll: true });
    },
  });
  const listStyleKeys = useListKeys({
    onCommand: (command, _native, pressed) => {
      const event = pressed as unknown as ReactKeyboardEvent<HTMLInputElement>;
      if (command === "list.next" || command === "list.previous") return move(command === "list.next" ? 1 : -1);
      if (command === "list.first" || command === "list.last") {
        if (rowCount) setActive(command === "list.first" ? 0 : rowCount - 1);
        return;
      }
      if (command === "list.search")
        return void focusRoute(search.current, "person", "key style list key", { preventScroll: true });
      const keys: Partial<Record<ListCommand, string>> = {
        "list.open": "Enter",
        "list.back": "ArrowLeft",
        "list.leave": "Escape",
      };
      const key = keys[command];
      if (!key) return false;
      keyDown(asPlainKey(event, key));
    },
  });
  const modelListKeyDown = (event: ReactKeyboardEvent<HTMLDivElement>) => {
    listStyleKeys(event);
    // The list has the keyboard only after a key style's leave; the field's own keys still work there
    // (arrows, Return, Escape, a digit), except on a row a Tab reached.
    if (!event.defaultPrevented && event.target === event.currentTarget)
      keyDown(event as unknown as ReactKeyboardEvent<HTMLInputElement>);
  };
  // Browsing another harness in the open menu changes neither the chip's mark nor name.
  // A folder profile draws its own mark (icon or family), like its rail tab; a switch draws its
  // target's mark, else that harness's own.
  const switchingMark = switchingTo
    ? (switchingTo.mark ??
      harnesses.find((entry) => entry.ids.includes(switchingTo.harness))?.mark ??
      switchingTo.harness)
    : undefined;
  // The chip's logo, name and effort are one ``ChipFace`` (chipFace.ts): a switch names only its target
  // harness; else the composer's face for the model it names, else one made here from the held,
  // running or predicted model. The logo is that model's provider, never its harness.
  const face = switchingTo
    ? harnessFace(switchingMark, switchingTo.name)
    : (props.face ??
      faceFor(
        held ? held.model : (props.model ?? props.predictedModel),
        label,
        held ? (heldEntry?.mark ?? heldEntry?.id ?? held.harness) : (current?.mark ?? current?.id ?? harness),
        {
          ...(props.detail ? { detail: props.detail } : {}),
          ...(props.detailShort ? { detailShort: props.detailShort } : {}),
        },
      ));
  const chipHarness = face.mark;
  const detail = reasoningMenu === "separate" && layoutEffort ? undefined : face.detail;
  const detailShort = detail ? face.detailShort : undefined;
  // A level the start model lacks: drawn as the person's, marked, its title saying why.
  const unfit = detail ? face.detailUnfit : undefined;
  const unfitAttrs = unfit ? { "data-effort-unfit": "", title: unfit } : {};
  const forkText = held ? t("picker.forkNext", { harness: held.name }) : undefined;
  const chipLabel = face.name;
  // The controls row's chip forms (composerRowFit.ts); a switch draws its target's name whole.
  const rowChip = switchingTo ? undefined : chip;
  // The chip's name drops the vendor its mark draws ("Opus 5.5"); the title keeps it whole.
  const chipName = switchingTo ? chipLabel : withoutVendor(chipLabel, chipHarness);
  const chipShort = rowChip?.short && rowChip.short !== chipName ? rowChip.short : undefined;
  const chipFamily = rowChip?.family && rowChip.family !== (chipShort ?? chipName) ? rowChip.family : undefined;
  const chipTitle = rowChip?.title ?? chipLabel;
  const sessionAuthText = authText(props.sessionAuth, t);
  const sessionAuthChip = authChipText(props.sessionAuth, t);
  const activeChipEntry = heldEntry ?? current;
  const activeChipHarness = held?.harness ?? current?.acpmuxHarness ?? current?.id ?? harness;
  const activeChipFamily =
    heldEntry?.family ?? current?.family ?? (activeChipHarness ? agentKey(activeChipHarness) : undefined);
  const activeChipAccountName = activeChipEntry?.accountName;
  const activeChipNotInstalled = activeChipEntry?.notInstalled === true;
  const chipHasActiveRoute = Boolean(
    (activeChipFamily && signInActiveFamilyRoutes?.has(activeChipFamily)) ||
    (activeChipHarness && signInActiveFamilyRoutes?.has(activeChipHarness)),
  );
  const sessionAuthMatchesChip =
    !props.sessionAuth?.harness ||
    !activeChipHarness ||
    props.sessionAuth.harness === activeChipHarness ||
    (!!activeChipFamily && props.sessionAuth.harness === activeChipFamily);
  const chipSessionAuthBlocked = !activeChipNotInstalled && sessionAuthMatchesChip && authBlocksSend(props.sessionAuth);
  const chipSessionReady =
    sessionAuthMatchesChip && (props.sessionAuth?.state === "ready" || Boolean(props.sessionAuth?.routeId));
  const chipHealthUnsigned =
    !cloudServed &&
    !switchingTo &&
    !activeChipAccountName &&
    !activeChipNotInstalled &&
    isHarnessUnsigned(activeChipHarness, sessionAuthMatchesChip ? props.sessionAuth : undefined, signInHarnessAuth, {
      ...(activeChipFamily ? { accountFamily: activeChipFamily } : {}),
      hasSignIn: Boolean(quick?.signIn),
      hasActiveRoute: chipHasActiveRoute,
      pending: signInCtx?.authPending,
      local: true,
    });
  const chipEntrySignedOut =
    !cloudServed &&
    !switchingTo &&
    !activeChipAccountName &&
    !activeChipNotInstalled &&
    !chipHasActiveRoute &&
    !chipSessionReady &&
    !quick?.signIn &&
    Boolean(activeChipEntry && (connectProvider(activeChipEntry) || loginFor(activeChipEntry) !== undefined));
  const authBlockedChip = chipSessionAuthBlocked || chipHealthUnsigned || chipEntrySignedOut;
  const authChipLabel = (() => {
    if (chipSessionAuthBlocked && props.sessionAuth) {
      return authParty(props.sessionAuth, t).kind === "login"
        ? t("harnesses.signIn")
        : (sessionAuthChip ?? t("harnesses.signIn"));
    }
    if (chipHealthUnsigned || chipEntrySignedOut) return t("harnesses.signIn");
    return sessionAuthMatchesChip ? sessionAuthChip : undefined;
  })();
  const enableProfile = (entry: HarnessChoice) => {
    if (entry.folder?.state !== "needs-enable" || entry.ids.includes(harness ?? "")) return false;
    onHarnessEnable?.(entry.folder.folder, entry.id);
    close();
    return true;
  };
  const folderNote = (entry: HarnessChoice) =>
    entry.folder?.state === "needs-enable"
      ? t("picker.enableHarness")
      : entry.folder?.state === "needs-trust"
        ? t("picker.needsTrust")
        : entry.folder?.state === "error"
          ? unavailableText
          : undefined;
  const signInNote = selected && signInNoteFor(selected);
  const signInAction = selected ? signInActionFor(selected) : undefined;
  const selectedOther = selected !== undefined && !selected.ids.includes(harness ?? "");
  const columnEffort = reasoningMenu === "column" && !selectedOther ? layoutEffort : undefined;
  const folderProfiles = cloudServed ? [] : harnesses.filter((entry) => entry.folder);
  // Several harness profiles can draw one brand's mark (Claude Code, Claude Agent, a subrouter
  // route), so tooltips add the profile id.
  const markCounts = new Map<string, number>();
  for (const entry of harnesses) {
    const mark = entry.mark ?? agentBrand(entry.id) ?? entry.id;
    markCounts.set(mark, (markCounts.get(mark) ?? 0) + 1);
  }
  const railTitle = (entry: HarnessChoice) => {
    const mark = entry.mark ?? agentBrand(entry.id) ?? entry.id;
    const shared = (markCounts.get(mark) ?? 0) > 1 && entry.name !== entry.id;
    const signInNote = signInNoteFor(entry);
    const status = harnessStatus({
      ...(entry.checking ? { checking: true } : {}),
      missing: missingHere(entry),
      ...(signInNote ? { signInNote } : {}),
      unavailable: staleHere(entry),
      launchSetup: launchSuffix(entry.id) !== undefined,
    });
    const signIn = railStatusNote(status, signInNote, statusTexts);
    const ran = used && entry === current ? t("picker.usedHere") : undefined;
    return [shared ? `${entry.name} (${entry.id})` : entry.name, folderNote(entry), signIn, ran]
      .filter(Boolean)
      .join(" · ");
  };
  // A held pick of another harness draws its own Fast, not the chat's: the chip names what the next
  // message runs.
  const fastOn = held ? held.fast === true : fastMode !== undefined && fastModeIsOn(fastMode);
  const fastModeText = t("picker.fastMode");
  // With its logo hidden, the chip's shortest name also stands in for the row's icon step
  // (composerRowFit.ts `modelMark`), so a narrow row never shows an empty chip.
  const asIcon = showChipIcon ? "" : " icon";
  const effortFace = !authBlockedChip && detail && (
    <>
      <span
        className="acpmux-model-detail"
        data-fit-part="effort"
        data-fit-forms={detailShort ? "full" : "full short"}
        {...unfitAttrs}
      >
        {detail}
      </span>
      {detailShort && (
        <span
          className="acpmux-model-detail acpmux-fit-label"
          data-fit-part="effort"
          data-fit-forms="short"
          data-label={detailShort}
          {...unfitAttrs}
        />
      )}
    </>
  );
  const chipFace = (
    <>
      {/* One logo left of the model's name (cmux#38053), in its brand colors as the model menu draws it:
          the harness that runs the chat when another brand makes the model (OpenCode, Grok on Opus),
          else the model's provider — including pure per-model icons under Antigravity (chipFace.ts `modelFace`). The chip's right-click hides it
          (modelChipIcon.ts). */}
      {showChipIcon && <AgentMark agent={chipHarness} size={16} />}
      <span
        className="acpmux-model-name"
        {...(chipShort
          ? { "data-short": "" }
          : { "data-fit-part": "model", "data-fit-forms": chipFamily ? "full" : `full family${asIcon}` })}
      >
        {chipName}
      </span>
      {/* The row's forms are drawn, not written: the chip's text stays the model's name. */}
      {chipShort && (
        <span
          className="acpmux-model-short acpmux-fit-label"
          data-fit-part="model"
          data-fit-forms={chipFamily ? "full" : `full family${asIcon}`}
          data-label={chipShort}
        />
      )}
      {chipFamily && (
        <span
          className="acpmux-model-short acpmux-fit-label"
          data-fit-part="model"
          data-fit-forms={`family${asIcon}`}
          data-label={chipFamily}
        />
      )}
      {authChipLabel && (
        <span
          className="acpmux-model-detail"
          data-auth-warn={authBlockedChip ? "" : undefined}
          aria-label={sessionAuthText}
        >
          {authChipLabel}
        </span>
      )}
      {/* Fast mode on: a bolt right beside the model, for every harness, Claude included (Leo
          2026-10-23: "even on, I think Claude mode, you just want the lightning bolt to be right
          beside the model"). Only a mark: the toggle stays the menu's Fast mode row. */}
      {fastOn && (
        <span className="acpmux-model-bolt" data-fast-on="">
          <BoltIcon size={12} />
        </span>
      )}
    </>
  );
  // The held pick's fork mark (Leo 2026-11-06: "it should only need to necessarily fork when you
  // enter a message on that new model"): the next message forks the chat.
  const forkGlyph = forkText && (
    <span className="acpmux-model-fork">
      <Icon name={FORK_ICON} size={12} />
      <span className="sr-only">{forkText}</span>
    </span>
  );
  // The chip's right-click customizes it (Leo 2026-11-08: "make right clicking the model picker let
  // you customize"). Its menu host is display: contents so the composer row's chips keep their
  // siblings and fit (composerRowFit.ts). Right-click inside its open menu or picker keeps theirs.
  const chipMenu = [
    {
      id: "model-chip-icon",
      label: t("modelChip.menu.showIcon"),
      checked: showChipIcon,
      onSelect: () => setModelChipIcon(!showChipIcon),
    },
  ];
  const modelPicker = (
    <span
      ref={root}
      className="acpmux-picker acpmux-model"
      // Its right-click is its own customize menu, not its picker (composerChipMenu.ts).
      data-own-context-menu=""
      data-chip-icon={showChipIcon ? undefined : "off"}
      style={{ position: "relative" }}
      // The controls row's harness mark alone names the model in a tooltip (composerRowFit.ts).
      {...(rowChip ? { "data-fit-title": chipTitle, "data-fit-title-unit": "model" } : {})}
    >
      <ContextMenu className="acpmux-model-chip-menu" targets="own" ignore=".acpmux-mp" items={chipMenu}>
        {quick ? (
          // The compact menu's chip is its Base UI menu button (submenus need one); a press while the full
          // picker is open only closes it.
          <>
            <QuickModelColumns
              open={quickOpen}
              onOpenChange={(next) => {
                // A close is only the compact menu's own; a chip press while the full picker is open closes that.
                if (!next) setQuickOpen(false);
                else if (open) close();
                else setQuickOpen(true);
              }}
              trigger={trigger}
              chip={{
                "data-menu": modelText,
                label: modelText,
                /* tooltip-allow: the chip drops the vendor its mark draws; the title keeps it */
                title: [chipLabel, forkText, fastOn ? fastModeText : undefined, sessionAuthText, usage, updateText]
                  .filter(Boolean)
                  .join(" · "),
                "data-tooltip-shortcut": switchModelShortcut,
              }}
              menu={{
                ...quick,
                // The running session's Fast and levels are the harness being left's, not the switch's.
                ...(currentCloudUnavailable || switchingTo ? { fast: undefined } : {}),
                ...(quickEffort && !currentCloudUnavailable && !switchingTo
                  ? {
                      effort: {
                        ...quickEffort,
                        onPick: (value: string) => {
                          quickPicked.current = true;
                          quickEffort.onPick(value);
                        },
                      },
                    }
                  : { effort: undefined }),
                ...(!cloudServed && props.sessionAuth
                  ? {
                      auth: {
                        verdict: props.sessionAuth,
                        onLogin: props.onSessionLogin,
                        onRefresh: props.onSessionAuthRefresh,
                      },
                    }
                  : {}),
                ...(!cloudServed && update && updateText
                  ? { update: { text: updateText, run: update.update, skip: update.skip } }
                  : {}),
                ...(!cloudServed && updates ? { updates } : {}),
                // This harness's top models, including the running one; a signed-out harness lists none.
                models:
                  modelsNeeded && chipEntry && listsModels(chipEntry)
                    ? quickSections(
                        chipEntry,
                        switchingTo ? undefined : props.model,
                        (model) => !model.unavailable || !!model.codexUpdateVersion,
                        lang,
                      ).shown.map((model) => quickRow("", model))
                    : [],
                // The running model's row: an alias row ("opus") whose release the session reports
                // ("claude-opus-5-5") is the running one. Matching raw id alone found no row: the Effort column
                // showed the first row's levels and a level pick switched model.
                current:
                  currentCloudUnavailable || switchingTo
                    ? undefined
                    : (props.predictedModel ??
                      (modelsNeeded &&
                      props.model &&
                      current &&
                      !current.models.some((model) => model.id === props.model)
                        ? (current.models.find((model) => model.release === props.model)?.id ?? props.model)
                        : props.model)),
                ...(picksOwnModel(chipEntry?.family) ? { ownModel: true } : {}),
                onModel: (id) => {
                  quickPicked.current = true;
                  onLand(id);
                },
                inlineEffort: onCombo !== undefined,
                onModelEffort: (id, effort) => {
                  if (chipEntry) pickQuickToPrompt({ id, name: id, family: chipEntry.id, effort });
                },
                search: { find: quickSearch, pick: pickQuickToPrompt },
                ...(quickFamilies
                  ? {
                      families: {
                        list: quickFamilies,
                        current: switchingTo ? switchEntry?.id : cloudServed ? currentEntry?.id : current?.id,
                        onPick: pickQuickToPrompt,
                        ...(onAddAgent ? { onAddHarness: onAddAgent } : {}),
                        ...(forkHarnesses || (!harnessFixed && onHarness) ? { onLaunch: pickProfile } : {}),
                        ...(held
                          ? {
                              held: {
                                family: heldEntry?.id ?? held.harness,
                                ...(held.model ? { id: held.model } : {}),
                                ...(held.effort ? { effort: held.effort } : {}),
                                ...(held.fast ? { fast: true } : {}),
                              },
                            }
                          : {}),
                        ...(used ? { used } : {}),
                        // Each row's star, the full picker's favourites (the Starred tab lists them).
                        stars: {
                          has: (model) => favorites.has(model.id),
                          toggle: (model) => toggleFavorite(model.id),
                        },
                      },
                    }
                  : {}),
              }}
              onMore={more}
            >
              {chipFace}
              {effortFace}
              {forkGlyph}
            </QuickModelColumns>
          </>
        ) : (
          <>
            <PickerButton
              ref={trigger}
              type="button"
              className="acpmux-picker-button"
              data-menu={modelText}
              aria-label={modelText}
              /* tooltip-allow: the chip drops the vendor its mark draws; the title keeps it */
              title={[chipLabel, forkText, fastOn ? fastModeText : undefined, sessionAuthText, usage, updateText]
                .filter(Boolean)
                .join(" · ")}
              data-tooltip-shortcut={switchModelShortcut}
              keyboard={(event) => {
                if (open && event.key.length === 1 && !event.metaKey && !event.ctrlKey && !event.altKey) {
                  event.preventDefault();
                  setQuery(event.key);
                  setActive(0);
                  search.current?.focus();
                } else if (!open && (event.key === "ArrowUp" || event.key === "ArrowDown")) {
                  event.preventDefault();
                  show();
                }
              }}
              {...press}
            >
              {chipFace}
              {reasoningMenu && effortFace}
              {forkGlyph}
              {/* No chevron: the model chip is its mark and name, its press highlight the cue (Aziz, 2026-12-15:
                  match the iPhone composer's model and effort pickers), as the compact menu's chip always was. */}
            </PickerButton>
          </>
        )}
      </ContextMenu>
      {open && (
        <PickerDialog
          ref={settleMenu}
          id={menuId}
          // The App's menu glass under the page, as the quick model menus and every Menu (ui/glass/hostGlass.ts).
          data-host-glass="menu"
          data-host-glass-cover=""
          data-reasoning-column={columnEffort ? true : undefined}
          className="ui-popup ui-glass ui-picker-popup acpmux-mp z-(--layer-dropdown) flex w-[min(310px,var(--available-width,calc(100vw-24px)))] overflow-hidden rounded-[var(--ui-popup-radius,8px)] text-control text-fg"
          // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- the popover is positioned by the shared anchor helper.
          aria-label={modelText}
          // The anchor's room above or below the chip, between the picker's min and max heights; a fixed
          // height collapsed a menu opened before its models loaded.
          style={{
            ...menuStyle,
            ...pickerHeightBounds(menuStyle.maxHeight, openHeight, cloudServed ? cloudPickerFloor() : 0),
          }}
        >
          {/* The rail: Starred, then one icon per harness; a click or arrow key shows its models. A
              started chat's harness is fixed, so its menu has none. */}
          {!harnessFixed && (
            <ScrollArea
              className="acpmux-mp-rail-scroll w-11 flex-none border-r-[0.5px] border-edge"
              viewportClassName="acpmux-mp-rail-viewport"
              horizontal
            >
              <PickerOptionList
                className="acpmux-mp-rail-list flex flex-col items-center gap-1 py-1.5"
                aria-label={harnessText}
              >
                <PickerOption
                  type="button"
                  className={railTab}
                  aria-label={starredText}
                  title={starredText}
                  aria-selected={starredView}
                  selected={starredView}
                  active={starredView}
                  keyboard={(event) => {
                    if (event.key === "ArrowDown") {
                      event.preventDefault();
                      moveRail(-1, 1);
                    } else if (event.key === "ArrowUp") {
                      event.preventDefault();
                      moveRail(-1, -1);
                    } else if (event.key === "ArrowRight" || event.key === "Enter") {
                      event.preventDefault();
                      search.current?.focus();
                    }
                  }}
                  onClick={() => showTab(STARRED, -1, true)}
                >
                  <StarGlyph filled={false} size={16} />
                </PickerOption>
                {railHarnesses.map((entry, index) => [
                  <PickerOption
                    type="button"
                    key={entry.folder ? `folder:${entry.id}` : entry.name}
                    aria-selected={cloudServed ? entry === selected : entry.ids.includes(selectedHarness ?? "")}
                    aria-disabled={blockedProfile(entry) || needsSetup(entry) || undefined}
                    data-signed-out={!!signInNoteFor(entry) || undefined}
                    disabled={!entry.pickable}
                    data-harness-index={index}
                    className={`acpmux-mp-harness ${railTab}`}
                    // A started chat's own harness: the tab draws the "used here" mark (UsedMark).
                    data-used={used && entry === current ? used : undefined}
                    title={railTitle(entry)}
                    selected={cloudServed ? entry === selected : entry.ids.includes(selectedHarness ?? "")}
                    keyboard={(event) => {
                      if (event.key === "ArrowDown" || event.key === "ArrowUp") {
                        event.preventDefault();
                        const step = event.key === "ArrowDown" ? 1 : -1;
                        moveRail(index, step);
                      } else if (event.key === "Enter" && enableProfile(entry)) {
                        event.preventDefault();
                      } else if (event.key === "ArrowRight" || event.key === "Enter") {
                        event.preventDefault();
                        search.current?.focus();
                      }
                    }}
                    // Hover only warms the harness; models show on click or arrow key (Leo 2026-10-11: a list that
                    // swaps under the pointer picks the wrong row).
                    onPointerEnter={() => onHarnessHint?.(entry.acpmuxHarness ?? entry.id)}
                    onClick={() => {
                      if (enableProfile(entry)) return;
                      showTab(entry.id, index, true);
                    }}
                    active={index === activeHarness}
                  >
                    {hasAgentMark(entry.mark ?? entry.id) ? (
                      <AgentMark agent={entry.mark ?? entry.id} size={16} />
                    ) : (
                      // A harness without a mark: its initial, never an empty tab.
                      <span aria-hidden="true" className="text-control font-semibold">
                        {graphemePrefix(entry.name.trim(), 1).toUpperCase()}
                      </span>
                    )}
                    <span className="sr-only">{entry.name}</span>
                  </PickerOption>,
                ])}
                {onAddAgent && (
                  <PickerOption
                    type="button"
                    className={`acpmux-mp-add-harness ${railTab}`}
                    active={activeHarness === addRailIndex}
                    selected={activeHarness === addRailIndex}
                    aria-label={addHarnessText}
                    title={addHarnessText}
                    keyboard={(event) => {
                      if (event.key === "ArrowDown" || event.key === "ArrowUp") {
                        event.preventDefault();
                        moveRail(addRailIndex, event.key === "ArrowDown" ? 1 : -1);
                      } else if (event.key === "ArrowRight") {
                        event.preventDefault();
                        search.current?.focus();
                      }
                    }}
                    onClick={addHarness}
                  >
                    <span aria-hidden="true" className="text-control font-semibold">
                      +
                    </span>
                    <span className="sr-only">{addHarnessText}</span>
                  </PickerOption>
                )}
              </PickerOptionList>
            </ScrollArea>
          )}
          <div className="acpmux-mp-content flex min-w-0 flex-1 flex-col">
            {!cloudServed && sessionAuthText && (
              <output className="acpmux-mp-auth flex flex-none flex-wrap items-center gap-2 border-b-[0.5px] border-edge px-3 py-2 text-detail text-muted">
                <span className="min-w-[min(12em,100%)] flex-auto">{sessionAuthText}</span>
                {/* The actions move as one group: beside the words when they fit, else on their own line. */}
                {((canSessionLogin(props.sessionAuth) && props.onSessionLogin) || props.onSessionAuthRefresh) && (
                  <div className="flex max-w-full flex-none flex-wrap items-center gap-2 [&>button]:min-w-0 [&>button]:max-w-full">
                    {canSessionLogin(props.sessionAuth) && props.onSessionLogin && (
                      <Button
                        bare
                        type="button"
                        className="acpmux-mp-auth-action"
                        onClick={() => props.onSessionLogin?.()}
                      >
                        {authLoginText(props.sessionAuth, t)}
                      </Button>
                    )}
                    {props.onSessionAuthRefresh && (
                      <Button bare type="button" className="acpmux-mp-auth-action" onClick={props.onSessionAuthRefresh}>
                        {t("harnesses.checkAgain")}
                      </Button>
                    )}
                  </div>
                )}
              </output>
            )}
            <div className="acpmux-mp-search flex h-[var(--ui-row-height,28px)] flex-none items-center gap-2 border-b-[0.5px] border-edge px-2 text-muted focus-within:text-fg">
              <SearchIcon size={16} />
              <PickerComboboxInput
                ref={search}
                type="search"
                // The picker opens with focus here; the row shows the focus, not an inner ring.
                data-focus-ring="none"
                className="h-full min-w-0 flex-1 appearance-none border-0 bg-transparent p-0 font-[inherit] text-body text-fg outline-none placeholder:text-muted [&::-webkit-search-cancel-button]:appearance-none"
                aria-label={searchText}
                aria-autocomplete="list"
                aria-controls={`${menuId}-models`}
                aria-activedescendant={activeRowId}
                aria-expanded="true"
                value={query}
                placeholder={searchText}
                onFocus={() =>
                  setActiveHarness(
                    railHarnesses.findIndex((entry) =>
                      cloudServed ? entry === selected : entry.ids.includes(selectedHarness ?? ""),
                    ),
                  )
                }
                onChange={(event) => {
                  setQuery(event.target.value);
                  setActive(0);
                }}
                keyboard={keyDown}
              />
              {catalogRefresh && (
                <Button
                  bare
                  type="button"
                  className="grid size-7 flex-none cursor-default place-items-center rounded-control border-0 bg-transparent p-0 text-muted hover:bg-hover hover:text-fg"
                  data-refresh-status={refreshStatus}
                  aria-label={t("picker.refreshCatalog")}
                  title={refreshTitle}
                  disabled={refreshStatus === "fetching"}
                  onClick={refreshCatalog}
                >
                  {refreshStatus === "fetching" ? (
                    <WaitSpinner size={14} until={<Icon name="action.reload" size={14} />} />
                  ) : (
                    <Icon name="action.reload" size={14} />
                  )}
                </Button>
              )}
            </div>
            <ScrollArea fade className="min-h-0 flex-1" viewportClassName={MODELS_VIEWPORT}>
              <PickerOptionList
                id={`${menuId}-models`}
                tabIndex={modelListTakesKeys ? -1 : undefined}
                onKeyDown={modelListKeyDown}
                className="acpmux-mp-models"
                data-locked={!searching && !starredView && selected && cloudDisconnected(selected) ? "" : undefined}
                aria-label={searching ? searchText : starredView ? starredText : (selected?.name ?? modelText)}
              >
                {!searching && !starredView && folderProfiles.length > 0 && (
                  <div className="acpmux-mp-folder-profiles mb-1 border-b-[0.5px] border-edge pb-1">
                    <div className="px-2 py-1 text-detail text-muted">{t("picker.thisFolder")}</div>
                    {folderProfiles.map((entry) => (
                      <Button
                        bare
                        type="button"
                        key={`folder-profile:${entry.id}`}
                        className={`acpmux-mp-row ${modelRow} ${rowFill(selectedHarness === entry.id)}`}
                        onClick={() => {
                          setSelectedHarness(entry.id);
                          setOlderOpen(false);
                          setActive(0);
                        }}
                      >
                        <span className="acpmux-menu-label flex-1 truncate">{entry.name}</span>
                        {folderNote(entry) && <span className="acpmux-quick-value">{folderNote(entry)}</span>}
                      </Button>
                    ))}
                  </div>
                )}
                {!cloudServed &&
                  selected &&
                  !searching &&
                  !starredView &&
                  claudeConnect &&
                  claudeConnectHere(claudeConnect, selected) && (
                    <ClaudeConnectRow
                      name={selected.name}
                      mark={selected.mark ?? selected.id}
                      connected={claudeConnect.connected}
                      onConnect={() => {
                        claudeConnect.onConnect(agentBrand(selected.mark ?? selected.id));
                        close();
                      }}
                    />
                  )}
                {selected &&
                  !searching &&
                  !starredView &&
                  (cloudDisconnected(selected) || (!signInNote && offersLinkedClaudeConnect(selected))) &&
                  signInAction && (
                    <Button
                      bare
                      type="button"
                      className={`acpmux-mp-row acpmux-mp-login ${modelRow} ${rowFill(false)} !h-auto py-1`}
                      data-cloud-connect=""
                      onClick={() => {
                        close();
                        signInAction.run();
                      }}
                    >
                      <span className="flex min-w-0 flex-1 flex-col items-start">
                        <span className="acpmux-menu-label max-w-full truncate">
                          {signInAction.label ?? t("harness.logIn")}
                        </span>
                        {signInNote && <span className="text-detail text-muted">{signInNote}</span>}
                      </span>
                    </Button>
                  )}
                {selected && !searching && !starredView && selectedSetup && (
                  // The selected harness's own setup, in the background (harnessSetup.ts): another tab
                  // shows its own state, and any harness's model still picks meanwhile.
                  <output className="acpmux-cols-setup" data-busy={selectedSetup.busy ? "" : undefined}>
                    {selectedSetup.busy && <WaitSpinner size={12} className="acpmux-cols-setup-spinner" loading />}
                    <span className="acpmux-cols-setup-text">
                      <span>{selectedSetup.text}</span>
                      {selectedSetup.detail && (
                        <span className="acpmux-cols-setup-detail" {...tooltipProps(selectedSetup.detail, undefined)}>
                          {selectedSetup.detail}
                        </span>
                      )}
                    </span>
                    {selectedSetup.actions.map((action) => (
                      <Button
                        bare
                        key={action.label}
                        type="button"
                        className="acpmux-cols-update-action"
                        onClick={action.run}
                      >
                        {action.label}
                      </Button>
                    ))}
                  </output>
                )}
                {selected && !searching && !starredView && missingHere(selected) ? (
                  <>
                    <div className={emptyNote}>{t("harnesses.notInstalledNamed", { agent: selected.name })}</div>
                    {(installHere(selected) ?? onAddAgent) && (
                      <Button
                        bare
                        type="button"
                        className={`acpmux-mp-row acpmux-mp-login ${modelRow} ${rowFill(false)}`}
                        disabled={!!installHere(selected) && !!selectedSetup?.busy}
                        onClick={() => {
                          const install = installHere(selected);
                          if (!install) return addHarness();
                          // Installs in place, in the background: the picker stays open on its progress.
                          install();
                        }}
                      >
                        <span className="acpmux-menu-label flex-1 truncate">
                          {selected.id === "vercel-ai-gateway"
                            ? t("permission.external.openSettings")
                            : t("harnesses.install")}
                        </span>
                      </Button>
                    )}
                  </>
                ) : selected && !searching && !starredView && signInNote && !cloudDisconnected(selected) ? (
                  <>
                    {pickerState(selected) !== "unsupported" && (
                      <div className={emptyNote}>
                        {cloudNeedsConnection(selected) ? signInNote : t("harness.signedOut", { agent: selected.name })}
                      </div>
                    )}
                    {signInAction && pickerState(selected) === "unsupported" ? (
                      // Cloud cannot run it yet: the Connect row's second line says so, spaced as "Not connected".
                      <Button
                        bare
                        type="button"
                        className={`acpmux-mp-row acpmux-mp-login ${modelRow} ${rowFill(false)} !h-auto py-1`}
                        data-cloud-connect=""
                        aria-label={`${signInAction.label ?? t("harness.logIn")}, ${t("picker.cloud.comingSoon")}`}
                        onClick={() => {
                          close();
                          signInAction.run();
                        }}
                      >
                        <span className="flex min-w-0 flex-1 flex-col items-start">
                          <span className="acpmux-menu-label max-w-full truncate">
                            {signInAction.label ?? t("harness.logIn")}
                          </span>
                          <span className="text-detail text-muted" data-cloud-coming-soon="">
                            {t("picker.cloud.comingSoon")}
                          </span>
                        </span>
                      </Button>
                    ) : (
                      signInAction && (
                        <Button
                          bare
                          type="button"
                          className={`acpmux-mp-row acpmux-mp-login ${modelRow} ${rowFill(false)}`}
                          onClick={() => {
                            close();
                            signInAction.run();
                          }}
                        >
                          <span className="acpmux-menu-label flex-1 truncate">
                            {signInAction.label ?? t("harness.logIn")}
                          </span>
                        </Button>
                      )
                    )}
                    {pickerState(selected) === "unsupported" && !signInAction && (
                      <div className={emptyNote} data-cloud-coming-soon="">
                        {t("picker.cloud.comingSoon")}
                      </div>
                    )}
                  </>
                ) : selected &&
                  !searching &&
                  !starredView &&
                  (blockedProbe(selected) || (selected.checking && !selected.models.length)) ? (
                  <>
                    <div className={emptyNote}>{selected.checking ? statusTexts.checking : unavailableText}</div>
                    {catalogRefresh && (
                      <Button
                        bare
                        type="button"
                        className={modelRow}
                        disabled={refreshStatus === "fetching"}
                        onClick={refreshCatalog}
                      >
                        {refreshStatus === "fetching" && (
                          <WaitSpinner size={12} className="acpmux-cols-setup-spinner" loading />
                        )}
                        {refreshStatus === "fetching" ? t("picker.catalogRefreshing") : t("picker.refreshCatalog")}
                      </Button>
                    )}
                  </>
                ) : selectedOther && blockedProfile(selected) ? (
                  <div className={emptyNote}>
                    {selected.folder?.state === "needs-trust"
                      ? t("picker.trustFirst")
                      : (selected.folder?.diagnostic ?? unavailableText)}
                  </div>
                ) : selectedOther && selected.folder?.state === "needs-enable" ? (
                  <Button
                    bare
                    type="button"
                    className={`acpmux-mp-row ${modelRow} ${rowFill(false)}`}
                    onClick={() => enableProfile(selected)}
                  >
                    <span className="acpmux-menu-label flex-1 truncate">{t("harness.enable")}</span>
                  </Button>
                ) : selectedOther && selected.folder && visible.length === 0 && !query ? (
                  <Button
                    bare
                    type="button"
                    className={`acpmux-mp-row ${modelRow} ${rowFill(false)}`}
                    onClick={() => {
                      onHarness?.(selected.id);
                      close();
                    }}
                  >
                    <span className="acpmux-menu-label flex-1 truncate">{t("picker.newChat")}</span>
                  </Button>
                ) : visible.length === 0 ? (
                  <div className={emptyNote}>
                    {starredView && !query
                      ? t("picker.starredEmpty")
                      : !query && selected && selected.models.length === 0
                        ? t("picker.noModels")
                        : noMatchesText}
                  </div>
                ) : (
                  <ModelRows
                    count={rowCount}
                    active={active}
                    activeKey={activeRowId}
                    renderRow={(index, style) => {
                      const model = visible[index]!;
                      const owner = owners.get(model);
                      const releaseUpdate =
                        model.codexUpdateVersion &&
                        updates?.rows.find(
                          (row) =>
                            row.harness === (owner?.acpmuxHarness ?? owner?.id) &&
                            row.latest === model.codexUpdateVersion,
                        );
                      const ran = model.id === props.model && !!owner?.ids.includes(harness ?? "");
                      // The checked row is what the next message runs: a held pick, else the chat's model.
                      const checked = held ? model.id === held.model && !!owner?.ids.includes(held.harness) : ran;
                      const favorite = favorites.has(model.id);
                      return (
                        <ModelRow
                          key={`${owner?.id}:${model.id}`}
                          rowId={modelRowId(model.id)}
                          modelId={model.id}
                          index={index}
                          setsize={rowCount}
                          name={model.name}
                          active={index === active}
                          checked={checked}
                          used={ran ? used : undefined}
                          showMark={starredView || searching}
                          mark={owner?.mark ?? owner?.id}
                          combo={
                            searching && (parsed.effort || parsed.mode || parsed.fast)
                              ? [
                                  landedEffort(
                                    model,
                                    parsed,
                                    !!owner && harnessModes(owner).includes(parsed.mode ?? ""),
                                  ),
                                  landedFast(model, parsed) ? fastText : undefined,
                                ]
                                  .filter(Boolean)
                                  .join(" · ")
                              : undefined
                          }
                          {...(model.included ? { note: model.included } : {})}
                          unavailable={model.unavailable ? unavailableText : undefined}
                          reason={model.unavailable}
                          update={
                            releaseUpdate ? (
                              <HarnessUpdateButton
                                row={releaseUpdate}
                                showAgent
                                className="mr-8 flex-none"
                                title={model.unavailable}
                                onOwnUpdate={close}
                              />
                            ) : undefined
                          }
                          disabled={Boolean(
                            model.unavailable || model.defaultChoice || (owner && cloudDisconnected(owner)),
                          )}
                          favorite={favorite}
                          starLabel={`${starredText}: ${model.name}`}
                          starTitle={t(favorite ? "picker.unstar" : "picker.star")}
                          style={style}
                          onHover={hoverRow}
                          onPick={pickRow}
                          onStar={toggleFavorite}
                        />
                      );
                    }}
                  />
                )}
                {olderCount > 0 && !(selectedOther && selected?.folder && visible.length === 0) && (
                  <Button
                    bare
                    type="button"
                    className={`acpmux-mp-older ${modelRow} ${rowFill(false)} text-muted`}
                    aria-expanded={olderOpen}
                    onClick={() => setOlderOpen((value) => !value)}
                  >
                    <span className="acpmux-menu-label min-w-0 flex-1 truncate">{t("picker.moreModels")}</span>
                    <span className="flex-none text-detail text-dim">{olderCount}</span>
                    <span className={`flex-none ${olderOpen ? "rotate-180" : ""}`} aria-hidden="true">
                      <ChevronIcon />
                    </span>
                  </Button>
                )}
              </PickerOptionList>
            </ScrollArea>
            {!cloudServed && updates ? (
              <HarnessUpdatesSection updates={updates} onOwnUpdate={close} />
            ) : (
              !cloudServed &&
              update && (
                <div className="acpmux-mp-update flex flex-none items-center gap-1 border-t-[0.5px] border-edge p-1.5 pl-2.5">
                  <span className="min-w-0 flex-1 truncate text-detail text-muted">{updateText}</span>
                  <Button
                    bare
                    type="button"
                    className={`acpmux-mp-update-run ${updateButton} ${rowFill(false)}`}
                    onClick={() => {
                      update.update();
                      close();
                    }}
                  >
                    {t("harness.update")}
                  </Button>
                  <Button
                    bare
                    type="button"
                    className={`acpmux-mp-update-skip ${updateButton} ${rowFill(false)}`}
                    onClick={update.skip}
                  >
                    {t("harness.skipVersion")}
                  </Button>
                </div>
              )
            )}
            {showFullFast && !fastLocked && reasoningMenu && fastMode?.choices && !selectedOther ? (
              <PickerChoiceGroup
                label={fastMode.name}
                name={menuId + "-speed"}
                choices={fastMode.choices}
                current={fastMode.currentValue}
                onPick={fastMode.onPick}
                horizontal
              />
            ) : (
              showFullFast &&
              fastMode &&
              (!reasoningMenu || fastLocked) && (
                <div className="flex-none border-t-[0.5px] border-edge p-1.5">
                  <Button
                    bare
                    type="button"
                    className={`acpmux-mp-fast ${modelRow} ${rowFill(false)} justify-between`}
                    aria-pressed={fastModeIsOn(fastMode)}
                    disabled={fastLocked}
                    onClick={() => fastMode.onPick(nextFastModeValue(fastMode, fastMode.lastOnValue, fastMode.values))}
                  >
                    <span>{fastMode.name}</span>
                    <span className="text-detail text-dim">
                      {fastModeIsOn(fastMode) ? fastMode.onLabel : fastMode.offLabel}
                    </span>
                  </Button>
                </div>
              )
            )}
          </div>
          {columnEffort && (
            <PickerChoiceGroup
              label={t("picker.reasoning")}
              name={menuId + "-reasoning"}
              choices={columnEffort.levels.map((level) => ({ value: level.id, name: level.name }))}
              current={columnEffort.current}
              onPick={columnEffort.onPick}
            />
          )}
        </PickerDialog>
      )}
    </span>
  );
  if (reasoningMenu !== "separate" || !layoutEffort) return modelPicker;
  return (
    <>
      {modelPicker}
      <EffortPicker
        label={t("picker.reasoning")}
        efforts={layoutEffort.levels}
        current={layoutEffort.current}
        onPick={layoutEffort.onPick}
        slider={layoutEffort.slider}
        sliderStyle={layoutEffort.sliderStyle}
      />
    </>
  );
}
