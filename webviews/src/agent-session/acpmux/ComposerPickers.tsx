import { loginTerminal } from "./loginTerminal";
import { composerPickerEntries } from "./composerPickerEntries";
import { useLiveSummary, useLiveSummaryValue } from "./liveSummary";
import { acpmuxPerf } from "./perf";
import { KeyHint } from "../../ui/KeyHint";
import React, {
  useCallback,
  useContext,
  useEffect,
  useEffectEvent,
  useMemo,
  useRef,
  useState,
  memo,
  useLayoutEffect,
} from "react";
import type { SignIn } from "./signIn";
import { useChatAccounts } from "./chatAccounts";
import { canShowQuickAccount } from "./peerAccountSwitch";
import { agentKey } from "../shared/agentKey";
import { useModelMenuAccountRow, useModelMenuSearchField } from "./chatDisplay";
import { useClaudeConnectFlow } from "./useClaudeConnectFlow";
import { CloudServedContext, type CloudServed } from "./cloudServed";
import type { QuickMenuExtras } from "./QuickModelMenu";
import { sessionModels } from "./modelCatalog";

import { modelChipFallback } from "./agents";
import { chipFace as faceFor } from "./chipFace";
import {
  isDefaultChoice,
  loadResolvedAlias,
  loadResolvedDefaults,
  modelIdName,
  ownModelName,
  rememberResolvedAlias,
  rememberResolvedDefault,
  resolvedModel,
} from "./defaultChoice";
import {
  type ChipPlace,
  lastChipsKey,
  loadLastChips,
  rememberLastChips,
  levelPicked,
  noteLevelPicked,
} from "./chipMemory";
import { loadChatChips, loadChatMode, rememberChatChips, rememberChatMode } from "./chatChipMemory";
import { useCloudModePick } from "./cloudModePick";
import type { AcpmuxSnapshot, AcpmuxUsageLimits } from "./model";
import { useComposerContribution } from "./composer/extensionCommands";
import { modelPickerLayoutFrom } from "./composer/modelPickerLayoutFrom";
import { EffortPicker } from "./EffortPicker";
import { useComposerLook } from "./composerLook";
import { pendingSpeed } from "./pendingSpeed";
import { fastModeIsOn, nextFastModeValue } from "./fastModeState";
import { type StringKey, useT } from "./i18n";
import { LazyModelPicker } from "./LazyModelPicker";
import { CLAUDE_STDIO_KIND, pickerFaceHarness } from "./modelPickerModel";
import { AgentOptionsMenu } from "./AgentOptionsMenu";
import { OnNewTab } from "./newTabComposer";
import { listedNoDefault } from "./newtab/chipDefaults";
import { extraConfigOptions } from "./agentOptions";
import type { CatalogRefreshState, ModelCombo, ModelPickerProps, SetupRequest } from "./modelPickerLayout";
import type { QuickSetup } from "./quickModelMenuModel";
import {
  clearHarnessSetup,
  retryHarnessSetup,
  signInHarnessSetup,
  startHarnessSetup,
  supersedeSetupPick,
  useHarnessSetups,
  type HarnessSetup,
} from "./harnessSetup";
import { INSTALL_COMMANDS } from "./harnesses/harnessRows";
import { installProgress, plainInstallFailure } from "./harnesses/installRetry";
import { callNative } from "./callNative";
import { loginFor as terminalLoginFor } from "./localAccountSignIn";
import { postNative } from "./native";
import { rememberPick, rememberHarnessPick, useLastModelLookup } from "./lastPick";
import { chatStartPick, useChatStartPick } from "./chatStartPick";
import {
  cloudInference,
  includedEntryOf,
  includedNeedsConsent,
  includedNoteKey,
  includedOfferFor,
  includedOffers,
  includedPick,
  includedRowName,
  isLocalCmuxId,
  useCloudInference,
  withCloudSwitchEntries,
  withLocalCmuxEntry,
  withIncludedEntries,
  type IncludedOffer,
} from "./cloudV2Inference";

/// No included models: a picker that is not a new Cloud chat's.
const NO_INCLUDED: readonly IncludedOffer[] = [];
import { cloudPickerEntries, cloudServedEntries, openCloudSettings, pickerOnCloud } from "./cloudPickerEntries";
import {
  cloudV2Agent,
  cloudV2ModelId,
  cloudV2ModelName,
  cloudV2On,
  cloudV2OwnModels,
  cloudV2LastModel,
  cloudV2PendingChip,
  rememberCloudV2Model,
  cloudV2PickerCatalog,
  cloudV2PickerEntries,
  isCloudV2Chat,
  cloudV2ModelUnnamed,
} from "./cloudV2";
import { dropHandedCloudStart, handCloudStart, handoffStore } from "./commandPlace";
import { defaultModel } from "./harnessSwitch";
import { catalogRow } from "./catalogRow";
import { harnessProfiles } from "./harnessProfiles";
import {
  HELD_EFFORT_ID,
  HELD_FAST_ID,
  HELD_FAST_ON,
  heldOptionPick,
  isEffortOption,
  isFastModeOption,
  ULTRACODE,
} from "./heldOptions";
import {
  type KeptStartMode,
  type StartMode,
  useFullAccessManaged,
  useFullAccessProbe,
  useStartMode,
} from "./startMode";
import { chipProbe } from "./chipProbe";

import { rememberNewChatMode, useNewChatModes } from "./newChatMode";
import { modeBucket } from "./pane/modeBucket";
import { harnessAccess, harnessModeRows } from "./harnessAccess";
import type { PickerCatalog } from "./modelCatalogData";
import { catalogProfiles } from "./pickerProfiles";
import { switchTargets } from "./cmuxCommands";
import { clearHeldFork, holdFork, holdForkMode, useHeldFork } from "./forkHold";
import { useModelCatalogState } from "./modelCatalogHost";
import { AnchoredCard } from "../../ui/Tooltip";
import { HOVER_INTENT } from "../../ui/hoverIntent";
import { useHoverCard } from "./chips/useHoverCard";
import { ContextCardBody } from "./ContextCard";
import { PlanUsageCardBody } from "./PlanUsageCard";
import { planUsedFraction } from "./usageLimits";
import { contextBreakdown } from "./session-info/contextSectionModel";
import { ContextMenu } from "../../ui/ContextMenu";
import { useComposerSettings } from "./composerSettings";
import { compactingUsage } from "./usageStats";
import {
  Menu,
  MenuButton,
  MenuGroup,
  MenuItem,
  MenuPopup,
  MenuRadioGroup,
  MenuRadioItem,
  MenuSeparator,
} from "../../ui/Menu";
import { cx } from "../../ui/cx";
import { registerPicker, ChatViewParked } from "./pickerOpeners";
import { MENU_WINDOW_AT, sectionStarts, useMenuWindow } from "../../ui/menuWindow";
import { MenuWindowRows } from "../../ui/MenuWindowRows";
import { PLAN_TOGGLE_OPENER } from "./composerControls";
import { SHORTCUT_ACTIONS, tooltipProps, useShortcut } from "./shortcuts";
import { experimentArm } from "../../experiments/experiment";
import { useReleaseFlag } from "../../experiments/releaseFlags";
import { contextRingLook } from "./contextRingLook.experiment";
import { contextRingMotion } from "./contextRingMotion.experiment";
import "./contextRingMotion.css";
import {
  type ModeIconName,
  RECOMMENDED_BADGE,
  type ShownMode,
  cloudPickableModes,
  cloudStartAgent,
  cloudStartMode,
  harnessFamilyMenu,
  harnessModeMenu,
  highestMode,
  OPENCODE_ACCESS_ROWS,
  remoteStartMode,
  shownModes,
} from "./harnessModes";
import {
  PICKER_LABELS,
  RECENT_SETTLE_MS,
  loadRecents,
  rememberCombo,
  type Choice,
  isPlan,
  unrestricted,
  RETURN_GLYPH_PATH,
  LEVEL_KEYS,
  shortModelName,
  aliasNamedAsRelease,
  modelFamily,
  reasoningChoices,
  effortTakes,
  nearestLevel,
  carriedEffortForModel,
  sessionDroppedModel,
  hintIsKey,
} from "./composerPickerModel";
import { openCodePolicy } from "./openCodePolicy";
/// A permission mode row: a choice with the harness's own badge and icon (harnessModes.ts).
type ModeChoice = Omit<Choice, "icon"> & Pick<ShownMode, "recommended" | "icon">;

export type SettleTimer = (run: () => void, ms: number) => () => void;

const browserSettleTimer: SettleTimer = (run, ms) => {
  const timer = setTimeout(run, ms);
  return () => clearTimeout(timer);
};

/// Percent of the context window the chat has used; none before a report.
function contextPercentOf(summary: AcpmuxSnapshot["summary"]): number | undefined {
  const usage = compactingUsage(summary?.usage, summary?.usageStats, summary?.contextBreakdown);
  return usage && usage.size > 0 ? Math.round(Math.min(1, Math.max(0, usage.used / usage.size)) * 100) : undefined;
}

type Props = {
  snapshot: AcpmuxSnapshot;
  onModel(modelId: string): void;
  /** A rejected promise (or throw) means the agent refused the mode: the chip reverts. */
  /** `harness` is the agent the chip names (a New Tab's face when its snapshot names none); a pick before a session starts it. */
  onMode(modeId: string, harness?: string): void | Promise<unknown>;
  onEffort(configId: string, value: string): void;
  /// How long a combo must hold before it counts as recent.
  settleMs?: number;
  /// Schedules the settle check, returns its cancel; tests run it by hand.
  settleTimer?: SettleTimer;
  /// Poll interval for a sign-in a model pick started (harnessSetup.ts); tests shorten it.
  setupPollMs?: number;
  /// Starts a new chat in another harness (the model picker offers it), on `model` if a model row was picked, drawn at once even before it opens (a New Tab's deferred switch). `options`: a typed combo's effort and Fast, held by kind id (heldOptions.ts), applied before the first prompt.
  onHarness?(harness: string, model?: string, options?: Readonly<Record<string, string>>): void;
  /// A started chat can switch to another harness's model (see ModelPickerProps.fork): menus list every other harness's models (switchTargets), and a pick is held as the next message's target (forkHold.ts); send forks the chat in the same pane (App.tsx `chat.switchModel`).
  fork?: boolean;
  /// Folder a pick is remembered for (lastPick.ts) when the chat has none yet (a New Tab's).
  folder?: string;
  /// Pointer or keyboard rests on a harness row (undefined: left them), for a prewarm hint.
  onHarnessHint?(harness: string | undefined): void;
  onHarnessEnable?(folder: string, id: string): void;
  /// Add harness… (see ModelPickerProps.onAddAgent): the picker's last row, and the whole chip when acpmux lists no harness.
  onAddAgent?(): void;
  /// Harnesses this Mac's acpmux found signed out, and their Log In (see ModelPickerProps.signedOut).
  signIn?: SignIn;
  /// acpmux has listed its harnesses: only then does an empty catalog mean none is installed.
  harnessesListed?: boolean;
  /// The Plan/Build toggle lives in the composer's + menu in the default pane.
  showPlan?: boolean;
  /** Host-backed catalog refresh; transport stays outside the picker. */
  catalogRefresh?: CatalogRefreshState;
  /** Joined host catalog from the app root; direct tests use the daemon catalog. */
  pickerCatalog?: PickerCatalog;
  /** A pre-session mode pick is held (a New Tab's start, a harness switch running): only then is a pending chat's mode menu live, else an inert chip. */
  holdsModePick?: boolean;
  /** A pre-session mode pick is held though model/effort picks are not: a chat on another machine (cloud, remote host) starts with its first send, which takes the held mode first. Its pending mode menu is live, as with `holdsModePick`. */
  holdsStartMode?: boolean;
  /** Chips belong to a page with no chat yet (a New Tab): the harness is never fixed there, even once its deferred chat has started. */
  startsChat?: boolean;
  /** A level held outside the chips for the chat the first send starts (a Cloud start's pick, cloudAgentPick.ts): the chip names it until a pick here replaces it, also after remount (cmux#59716). */
  startLevel?: { harness: string; value: string };
};

function useTargetSet(key: string): ReadonlySet<string> {
  return useMemo(() => new Set(key ? key.split("\u0000") : []), [key]);
}

function recordChipProbe(last: Record<string, unknown>): void {
  chipProbe.last = last;
}

/// The composer bar's controls after +: one model button naming model and effort (tooltip shows context used; menu holds Effort, More models, Account, Fast mode), the permission mode (warning color when it skips approvals) and a Plan/Build toggle. Each shows only when the agent offers it.
/// No context ring (hq#1957 item 15): running state shows on Send/Stop alone.
export function ComposerPickers({
  snapshot,
  onModel,
  onMode,
  onEffort: sendOption,
  onHarness,
  fork,
  onHarnessHint,
  onHarnessEnable,
  onAddAgent,
  signIn,
  harnessesListed = false,
  folder,
  settleMs = RECENT_SETTLE_MS,
  settleTimer = browserSettleTimer,
  setupPollMs,
  showPlan = true,
  catalogRefresh,
  pickerCatalog: pickerCatalogIn,
  holdsModePick = false,
  holdsStartMode = false,
  startsChat = false,
  startLevel,
}: Props) {
  acpmuxPerf.render("composer:pickers");
  const reasoningMenu = useComposerContribution(modelPickerLayoutFrom, undefined);
  const t = useT();
  // The agent a Cloud v2 chat runs: its model's, else the one this chat last showed. Its picker is that agent's
  // (cloudV2.ts `cloudV2PickerEntries`): its name, mark and models, none of the bridge's or another agent's.
  const v2Session = snapshot.summary?.sessionId || undefined;
  // The chat's own model id, so a model listed twice keeps the row that is the chat's (cloudV2PickerCatalog).
  const v2Model = isCloudV2Chat(snapshot.summary) ? snapshot.summary?.model : undefined;
  const v2Agent = isCloudV2Chat(snapshot.summary)
    ? (cloudV2Agent(snapshot.summary?.model) ?? cloudV2Agent(loadChatChips(v2Session)?.model))
    : undefined;
  // The plan's included models, as the backend last said them (cloudV2Inference.ts): a chat on one names it as the
  // backend does ("Particle-1"), never by its id.
  const includedTiers = useCloudInference();
  const includedAll = useMemo(() => includedOffers(includedTiers), [includedTiers]);
  // A Cloud v2 chat's models (`claude/claude-opus-5-5`) are named and levelled as its agent's (cloudV2.ts).
  const pickerCatalog = useMemo(
    () =>
      pickerCatalogIn &&
      cloudV2PickerCatalog(
        pickerCatalogIn,
        (bare) => {
          const offer = includedOfferFor(includedAll, v2Agent, bare);
          return offer ? includedRowName(offer) : modelIdName(bare, t);
        },
        v2Agent,
        v2Model,
      ),
    [pickerCatalogIn, t, v2Agent, v2Model, includedAll],
  );
  const [lastFastValue, setLastFastValue] = useState<{ scope: string; value: string } | undefined>(undefined);
  const [heldPick, setHeldPick] = useState<{ harness: string; value: string }>();
  // Context usage rides on the model chip's tooltip unless hidden (composerSettings.ts).
  // The model button is the row's one model control (Leo 2026-10-20; Austin 2026-12-21, after cmux#82027 split effort out to match the iPhone: one picker on the Mac, never two): it names model and effort ("Opus 5.5  Medium") and opens the compact menu (Effort, More models, Account, and Fast mode when freely toggleable). Paid or non-toggleable Fast stays in the model menu.
  const { showContextUsage, harnessSwitch, reasoningSlider, reasoningSliderStyle } = useComposerSettings();
  const studio = useComposerLook() === "studio";
  const chatAccounts = useChatAccounts();
  // A look's compact model menu (customize-app-profiles): whether the search field and Account row show (chatDisplay.ts MODEL_MENU_SEARCH_FIELD_KEY, MODEL_MENU_ACCOUNT_ROW_KEY).
  const menuSearchField = useModelMenuSearchField();
  const menuAccountRow = useModelMenuAccountRow();
  // Without a Claude connection serving Cloud: the Claude section's Connect row and dialog.
  const claudeConnect = useClaudeConnectFlow();
  const summary = snapshot.summary;
  // Usage updates reach the chip's context note without the pane (liveSummary.ts): pickers render only when the whole percent moves.
  const contextPercent = useLiveSummaryValue(summary, contextPercentOf);
  // The rail lists harnesses set up here (Leo 2026-10-11): one whose launcher check failed stays behind the rail's + unless this chat runs it. A failed model probe alone (a timeout) keeps it.
  // Once a chat has a message (`locked`), a pick of another harness's model is held for the next message, which forks (Leo 2026-10-22: "why did you guys even remove the harness model
  // picker"; Leo 2026-11-06: "it should only need to necessarily fork when you enter a message on
  // that new model"). Debug Settings' "Allow switching harness in a started chat" (`harnessSwitch`) switches in place.
  // A message, not the start row: a New Tab's deferred chat draws its start row before any prompt (Leo 2026-10-31: "Im saying I cant
  // see any harness"), and a New Tab never fixes the harness.
  const locked =
    !startsChat &&
    !harnessSwitch &&
    !!summary?.harness &&
    ((summary.turnCount ?? 0) > 0 || snapshot.rows.some((row) => row.kind !== "sessionStart"));
  const allEntries = composerPickerEntries(
    snapshot,
    pickerCatalog,
    // A snapshot already holding acpmux's harnesses has its answer, flag or not.
    harnessesListed || snapshot.catalog.some((entry) => !entry.folder),
  );
  // Every chat's menu is the one shared picker of all harnesses and models (cmux#55750: "it should be the same picker here so i can fork to a different agent as well"). A started chat that can fork holds another harness's pick for its next message (`forks`); one that cannot (no session, no daemon forks, Quick Composer) switches in place. No menu narrows to its own harness.
  // On Cloud (cmux#51731) the picker lists the machine's agents, none of this Mac's profiles (cloudPickerEntries.ts); a started Cloud chat that cannot fork opens a new Cloud chat on the pick (`cloudSwitch`).
  const sessionId = summary?.sessionId;
  // A started Cloud v2 chat never forks in place (its thread is the machine's): a pick of another entry opens a new
  // Cloud chat on it (`cloudSwitch`).
  const v2Chat = isCloudV2Chat(summary);
  const forks = locked && fork === true && !!sessionId && !v2Chat;
  // The chat's held pick of another harness's model (forkHold.ts): its next message runs there.
  const held = useHeldFork(forks ? sessionId : undefined);
  // The harness that pick starts, when it is not this chat's own: the access chip lists and names its
  // modes, never this session's (harnessAccess.ts).
  const forkTarget = held && held.harness !== summary?.harness ? held.harness : undefined;
  // The new-chat mode memory this chat's picks write (newChatMode.ts, pane/modeBucket.ts): one bucket
  // read and written, per harness.
  const modeBucketHere = modeBucket(snapshot);
  const newChatModeFor = useNewChatModes();
  const onCloud = pickerOnCloud(snapshot);
  // Only a level the person picked (chip, menu row, model's level) writes the level a new chat draws (chipMemory.ts); session-reported levels never do (Leo 2026-11-28: "Backend option lists must not overwrite them."). Fast and other options use `sendOption` directly. `levelPlace` is this render's `chipHarness`/`chipPlace`.
  const levelPlace = useRef<{ harness?: string; place?: ChipPlace }>({});
  const onEffort = useCallback(
    (configId: string, value: string) => {
      const { harness: picked, place } = levelPlace.current;
      if (picked && place) noteLevelPicked(picked, place, value);
      sendOption(configId, value);
    },
    [sendOption],
  );
  const cloudSetup = useContext(CloudServedContext);
  const cloudOn = useReleaseFlag("cloudRelease");
  const cloudServed = cloudSetup?.served;
  // cmux Cloud off by release flag: a pick never opens a new Cloud chat.
  const cloudSwitch = cloudOn && (onCloud || v2Chat) && locked && !forks;
  const { included, pickerEntries, profiles, models, modeMenu, plan, modes } = resolvePickerEntriesAndModes({
    snapshot,
    summary,
    allEntries,
    pickerCatalog,
    onCloud,
    cloudServed,
    cloudSwitch,
    v2Chat,
    v2Agent,
    v2Model,
    includedAll,
    includedTiers,
    t,
  });
  const switchHarness = cloudSwitch
    ? (picked: string, pickedModel?: string) => {
        if (picked === summary?.harness) return;
        // An included entry (Particle) is a view: its pick is the agent that runs it with the picked model.
        const to = includedPick(includedAll, picked, pickedModel);
        // New Cloud Chat, handed the pick under a one-time token (commandPlace.ts): that tab starts on it, Cloud picked, on the person's machine. This Mac's last pick is untouched.
        const store = handoffStore();
        const handoff = handCloudStart(
          store,
          { agent: { harness: to.harness, ...(to.model ? { model: to.model } : {}) } },
          Date.now(),
        );
        void postNative("action.run", { id: "palette.newCloudChat", ...(handoff ? { handoff } : {}) }).catch(() =>
          dropHandedCloudStart(store, handoff),
        );
      }
    : forks
      ? undefined
      : onHarness;
  // Its last row opens Settings > Cloud for more ways to reach Cloud models.
  const addAgent = onCloud ? () => openCloudSettings() : onAddAgent;
  const currentId = summary?.modes?.currentModeId;
  const planning = plan !== undefined && currentId === plan.id;
  // Leaving Plan returns to this session's previous permission mode, never another session's.
  // Committed after render so chat switches and mode updates stay on Pass 1 with zero retries.
  const [lastModeHolder] = useState(
    () => new LastModeHolder(summary?.sessionId, currentId && !planning ? currentId : undefined),
  );
  const nextLastModeSessionId = summary?.sessionId;
  const nextLastModeValue =
    lastModeHolder.sessionId !== nextLastModeSessionId
      ? currentId && !planning
        ? currentId
        : undefined
      : currentId && !planning
        ? currentId
        : lastModeHolder.mode;
  useLayoutEffect(() => {
    lastModeHolder.commit(nextLastModeSessionId, nextLastModeValue);
  }, [lastModeHolder, nextLastModeSessionId, nextLastModeValue]);
  const mode = modes.find((choice) => choice.id === (planning ? nextLastModeValue : currentId));
  // With no Plan toggle drawn (the app's composer: + menu's Plan row, /plan, Toggle Plan Mode), the Mode chip is the only place saying the chat runs Plan, so it names Plan.
  const planFace = planning && !showPlan ? plan : undefined;
  const effort = summary?.configOptions?.find(isEffortOption);
  const { catalog: modelCatalog } = useModelCatalogState();
  const {
    runningModel,
    catalogModel,
    runningRelease,
    levelRow,
    defaultEffort,
    profileDeclaresNoEffort,
    efforts,
    ultracodeOption,
    ultracodeOffered,
    fastOption,
    fastMode,
    fastOffered,
  } = resolveRunningModelOptions({
    snapshot,
    summary,
    pickerCatalog,
    modelCatalog,
    effort,
    sendOption,
    t,
  });
  const fastCurrentValue = fastMode?.currentValue;
  const fastOffValue = fastMode?.offValue;
  // Fast mode is a model-menu row for every harness; the picker owns the toggle, no separate lightning button.
  const model = models.find((choice) => choice.id === summary?.model);
  const effortName = efforts.find((choice) => choice.id === effort?.currentValue)?.name;
  // Recents follow what the session actually runs, whatever changed it, once it settles: a switch passes through the new model with the old effort.
  const [recents, setRecents] = useState(loadRecents);
  const harness = summary?.harness;
  const onNewTab = useContext(OnNewTab);
  // The chip draws a pick at once; combo sequencing and recents follow what the agent reports (`confirmedModel`, set while a pick is unconfirmed).
  const shown = summary?.model;
  const rememberedModelFor = useLastModelLookup();
  const current = summary?.confirmedModel ?? shown;
  const currentEffort = effort?.currentValue;
  const offersEffort = effort !== undefined;
  // A harness still starting reports nothing: what it draws is not a combo the viewer used.
  const switching = snapshot.switching !== undefined;
  useEffect(() => {
    if (switching || !harness || !current || (offersEffort && !currentEffort)) return;
    return settleTimer(
      () =>
        setRecents((list) =>
          rememberCombo(list, { harness, model: current, effort: currentEffort, effortName: effortName }),
        ),
      settleMs,
    );
  }, [switching, harness, current, currentEffort, offersEffort, effortName, settleMs, settleTimer]);
  // A combo for another model sends the model first, then its effort once the agent reports that model offering it; anything else drops it.
  const pending = useRef<
    { sessionId?: string; from?: string; model: string; effort: string; reached?: boolean } | undefined
  >(undefined);
  const effortId = effort?.id;
  const hasUltracode = ultracodeOption !== undefined;
  // The effort the session runs, Ultracode included: Claude Code reports Ultracode as Extra High with its
  // switch on, so a pick of it is already in place there and is not sent again.
  const runningEffort = ultracodeOption?.currentValue === "on" ? ULTRACODE : currentEffort;
  const effortValues = (effort?.options ?? []).map((option) => option.value).join("\u0000");
  useEffect(() => {
    const wanted = pending.current;
    if (!wanted) return;
    // Dropped on session switch, or once the session moves off the picked model (or never reaches it). While a pick is in flight (`confirmedModel`), another model's report is an earlier pick landing, not a move away: two quick picks then a level lost the level.
    const inFlight = summary?.confirmedModel !== undefined && summary.model === wanted.model;
    const away = current !== wanted.model && !inFlight && (current !== wanted.from || wanted.reached);
    if (wanted.sessionId !== summary?.sessionId || away) {
      pending.current = undefined;
      return;
    }
    if (current === wanted.model) wanted.reached = true;
    const offered = effortValues ? effortValues.split("\u0000") : [];
    const takes = effortTakes(wanted.effort, offered, hasUltracode);
    const resolvedEffort = takes ? wanted.effort : nearestLevel(wanted.effort, efforts);
    if (current !== wanted.model || !effortId || !resolvedEffort) return;
    pending.current = undefined;
    if (resolvedEffort !== runningEffort) onEffort(effortId, resolvedEffort);
  }, [
    summary?.sessionId,
    summary?.model,
    summary?.confirmedModel,
    current,
    runningEffort,
    effortId,
    effortValues,
    efforts,
    hasUltracode,
    onEffort,
  ]);
  // One model+effort pick: model first, then effort once the agent reports that model offering it (effect above); the same model only changes effort.
  // A pick in a chat on another machine names that machine's models: this one's new chats keep theirs. A Cloud machine's pick is the machine's (cloudAgentPick.ts), never this Mac's remembered pick.
  // Only a New Tab's pick is New Tab's (lastPick.ts): a started chat's pick is that chat's, which acpmux saves as the next chat's start (Leo 2026-11-27: "it should purely just be new tab"). A New Tab's chips and its pre-start chat name no session (newTabStart).
  const picksHere = !summary?.host && summary?.hostKind !== "cloud" && !onCloud;
  const remembers = picksHere && (onNewTab || !summary?.sessionId);
  // Every pick on this Mac is its harness's own last choice (cmux#74125): a started chat's too, so
  // leaving that harness and coming back opens on its route and model. Only a New Tab's pick also
  // names the next New Tab's start (`remembers`).
  const rememberChoice = (picked: { harness: string; model?: string }) => {
    if (remembers) rememberPick(picked, folder ?? summary?.cwd);
    else if (picksHere) rememberHarnessPick(picked);
  };
  // A split from this chat (Cmd+D, Cmd+Shift+D) starts its New Tab on this chat's agent, model and place
  // (chatStartPick.ts); never this chat's remembered pick, so Cmd+N keeps the last pick.
  useChatStartPick(
    sessionId && !onNewTab && !startsChat && !switching && harness && current
      ? chatStartPick({ harness, model: current, ...(currentEffort ? { effort: currentEffort } : {}) }, snapshot)
      : undefined,
  );
  // Before the chat has a session (a New Tab's deferred chat, a harness still starting) the switch
  // holds every pick and applies it before the first prompt (harnessSwitch.ts), so a combo's effort
  // and Fast go with it. An option with no row yet is held under its kind's id; the switch maps it
  // onto the session's option once it opens (heldOptions.ts), or drops it.
  const presession = holdsModePick && !summary?.sessionId;
  // A harness picked without a model (account, profile's New chat, another harness's row) is a pick
  // too: the next New Tab, new chat and split start on it (lastPick.ts).
  const pickHarness =
    switchHarness &&
    ((picked: string, pickedModel?: string, options?: Readonly<Record<string, string>>) => {
      rememberChoice({ harness: picked, ...(pickedModel ? { model: pickedModel } : {}) });
      switchHarness(picked, pickedModel, options);
    });
  // A started chat that can fork holds another harness's model pick as its next message's target
  // (forkHold.ts; Leo 2026-11-06: "it should only need to necessarily fork when you enter a
  // message on that new model"). Leaving the chat, closing the composer, or losing the fork drops
  // the held pick (review of #37196, F2).
  const forkTargets = forks ? switchTargets(snapshot.catalog, summary?.harness) : [];
  // One set per target list, so the menus' lists are not rebuilt every render.
  const targetsKey = forkTargets.map((target) => target.id).join("\u0000");
  const targetSet = useTargetSet(targetsKey);
  useEffect(() => {
    if (!forks || !sessionId) return;
    return () => clearHeldFork(sessionId);
  }, [forks, sessionId]);
  const harnessKind = snapshot.catalog.find((entry) => entry.id === harness)?.kind;
  const droppedHere = (id: string | undefined) => sessionDroppedModel(id, summary?.configOptions, harnessKind);
  // A harness that can't run here is never held. A same-harness pick is held only when the live
  // session's model option dropped that model (e.g. `agy acp` dropping a model mid-session), so
  // the next message forks onto a fresh process that runs it.
  const hold = (picked: { harness: string; model?: string; effort?: string; fast?: boolean; name?: string }) => {
    const canHoldSameHarness = picked.harness === harness && droppedHere(picked.model);
    if (!forks || !sessionId || (!canHoldSameHarness && !forkTargets.some((target) => target.id === picked.harness)))
      return;
    rememberChoice({ harness: picked.harness, ...(picked.model ? { model: picked.model } : {}) });
    // The fork starts in the mode last picked for a new chat on that harness, as a new chat there
    // does; a pick on the access chip while it is held replaces it (`pickForkMode`). Another harness's
    // mode never carries: the pick's harness keeps one only if that harness lists it.
    const keptMode =
      picked.harness === held?.harness
        ? held.mode
        : harnessAccess(picked.harness, snapshot.catalog, harnessProfiles, {
            remembered: modeBucketHere ? newChatModeFor(modeBucketHere, picked.harness) : undefined,
          })?.current;
    holdFork({
      sessionId,
      harness: picked.harness,
      ...(keptMode && picked.harness !== harness ? { mode: keptMode } : {}),
      ...(picked.model ? { model: picked.model } : {}),
      ...(picked.effort ? { effort: picked.effort } : {}),
      ...(picked.fast ? { fast: true } : {}),
      ...(picked.name ? { name: picked.name } : {}),
    });
  };
  const resolvedEffortFor = (pickedModel: string, pickedEffort?: string) => {
    if (pickedEffort) return pickedEffort;
    const targetRow = catalogRow(
      pickerCatalog?.harnesses.find((entry) => (entry.acpmuxHarness ?? entry.id) === harness)?.models,
      pickedModel,
    );
    return carriedEffortForModel(currentEffort, targetRow);
  };
  const land = (pickedModel: string, pickedEffort?: string) => {
    const targetEffort = pickedModel !== shown ? resolvedEffortFor(pickedModel, pickedEffort) : pickedEffort;
    // If the live session dropped this model from its advertised model configOption (e.g. `agy acp`
    // dropping `gemini-4-neon` mid-session), an in-place `set_config_option` would fail with
    // `Unknown model ID`; hold a same-harness fork so the next message starts a fresh process on it.
    if (forks && harness && droppedHere(pickedModel)) {
      hold({ harness, model: pickedModel, ...(targetEffort ? { effort: targetEffort } : {}) });
      return;
    }
    // Picking the chat's own harness drops another harness's held pick.
    if (forks) clearHeldFork(sessionId);
    // A new pick replaces a combo waiting on its effort, except a second pick of the model that combo
    // waits for (its Fast or level, from an open menu).
    const waiting =
      pending.current?.model === pickedModel && pending.current.sessionId === summary?.sessionId
        ? pending.current
        : undefined;
    pending.current = undefined;
    const pickEffort = (value: string) => {
      if (presession && harness) setHeldPick({ harness, value });
      onEffort(effort?.id ?? HELD_EFFORT_ID, value);
    };
    if (harness) rememberChoice({ harness, model: pickedModel });
    // This chat's own pick names its chip again while it has not reported a model (chatChipMemory.ts).
    if (harness && summary?.sessionId && !isDefaultChoice({ id: pickedModel }))
      rememberChatChips(summary.sessionId, { harness, model: pickedModel });
    if (pickedModel !== shown) {
      pending.current =
        targetEffort && !presession
          ? { sessionId: summary?.sessionId, from: current, model: pickedModel, effort: targetEffort }
          : undefined;
      onModel(pickedModel);
      if (targetEffort && presession) pickEffort(targetEffort);
    } else if (waiting && current !== pickedModel) {
      pending.current = targetEffort ? { ...waiting, effort: targetEffort } : waiting;
    } else if (
      targetEffort &&
      targetEffort !== runningEffort &&
      (effort
        ? effortTakes(
            targetEffort,
            efforts.map((choice) => choice.id),
            hasUltracode,
          )
        : presession)
    )
      pickEffort(targetEffort);
  };
  // A typed combo ("gpt medium fast", ModelPicker): model and effort land as a pick does; fast mode
  // turns on once the agent reports the model and offers it. A combo for another harness starts it
  // with the whole combo held on the switch, then checks effort and Fast once the new session opens.
  // A failed switch, or a session other than the one the pick started, drops it.
  const crossing = useRef<(ModelCombo & { from?: string }) | undefined>(undefined);
  const fastWanted = useRef<{ sessionId?: string; model: string } | undefined>(undefined);
  // A combo's "fast" on this chat's Fast option, as the switch maps a held one (heldOptions.ts): the
  // plain fast tier, never higher; none where there is no such tier (standard/ultrafast only).
  const comboFast = fastOption ? heldOptionPick(HELD_FAST_ID, HELD_FAST_ON, [fastOption]) : undefined;
  const combo = (picked: ModelCombo) => {
    crossing.current = undefined;
    fastWanted.current = undefined;
    if (picked.harness !== harness) {
      // A started chat that can fork holds the pick for its next message: nothing forks yet.
      if (forks) {
        hold(picked);
        return;
      }
      if (!switchHarness) return;
      // A started Cloud chat's pick opens a new Cloud chat; this chat keeps its harness and level.
      if (cloudSwitch) {
        switchHarness(picked.harness, picked.model);
        return;
      }
      crossing.current = { ...picked, from: summary?.sessionId };
      rememberChoice({ harness: picked.harness, model: picked.model });
      // The chip's held level follows the pick to its harness: the combo's own, or none (an earlier
      // held level would name an effort this combo does not send).
      if (picked.effort) setHeldPick({ harness: picked.harness, value: picked.effort });
      else setHeldPick((held) => (held?.harness === picked.harness ? undefined : held));
      // Effort and Fast ride the switch, so a prompt sent right after the pick runs its first turn on
      // the whole combo; the effect below fills in only what the session still reports otherwise.
      const held: Record<string, string> = {
        ...(picked.effort ? { [HELD_EFFORT_ID]: picked.effort } : {}),
        ...(picked.fast ? { [HELD_FAST_ID]: HELD_FAST_ON } : {}),
      };
      switchHarness(picked.harness, picked.model, Object.keys(held).length > 0 ? held : undefined);
      return;
    }
    if (picked.harness === harness && forks && droppedHere(picked.model)) {
      const targetEffort = resolvedEffortFor(picked.model, picked.effort);
      hold({ ...picked, ...(targetEffort ? { effort: targetEffort } : {}) });
      return;
    }
    land(picked.model, picked.effort);
    // Before a session the switch holds the chat's Fast: the combo holds the Fast its row showed, on, or
    // off where its row showed the switch off (a menu pick names it), as the option drawn now names it
    // (a catalog's priority tier, pendingSpeed.ts), else plain on or off; the switch maps either onto the
    // session's names. On is held whatever is drawn (a typed Fast on a New Tab was lost, 2026-12-06).
    if (presession) {
      // No pick to hold: Fast not named, an option with no plain fast tier, or off where it is off.
      if (picked.fast === undefined || (picked.fast && fastOption && !comboFast)) return;
      if (!picked.fast && !(fastMode && fastModeIsOn(fastMode))) return;
      const value = picked.fast ? (comboFast?.value ?? HELD_FAST_ON) : (fastMode?.offValue ?? "off");
      sendOption(comboFast?.configId ?? fastOption?.id ?? HELD_FAST_ID, value);
      return;
    }
    if (!picked.fast) return;
    // The model already runs: change fast mode now; else once the agent reports the model.
    if (picked.model === current && fastMode) {
      if (comboFast && fastMode.currentValue !== comboFast.value) sendOption(comboFast.configId, comboFast.value);
    } else fastWanted.current = { sessionId: summary?.sessionId, model: picked.model };
  };
  // A pick whose harness this Mac cannot run yet (Lawrence 2026-11-07: "search for any
  // model ... it needs to 'just work' aka download the relevant harness"): its CLI installs in
  // place, signs in if needed, then the chat starts on the model (harnessSetup.ts).
  const setups = useHarnessSetups();
  // The setup carrying this chat's own model pick: the chip shows it. An Install row's setup (no model)
  // shows only under its harness's tab and never holds the chip or the chat.
  const setup = setups.chatPick ? setups.setups.get(setups.chatPick) : undefined;
  const setupCwd = folder ?? summary?.cwd;
  const setUpPick = (pick: SetupRequest) => {
    const { notInstalled, login, ...picked } = pick;
    const install = notInstalled ? INSTALL_COMMANDS[pick.harness] : undefined;
    // No command installs it here: the Harnesses page offers its setup.
    if (notInstalled && !install) {
      onAddAgent?.();
      return;
    }
    const entry = pickerCatalog?.harnesses.find(
      (candidate) => (candidate.acpmuxHarness ?? candidate.id) === pick.harness,
    );
    const fallbackLogin = terminalLoginFor([], snapshot.catalog, pick.harness);
    startHarnessSetup(picked, {
      native: callNative,
      ...(setupCwd ? { cwd: setupCwd } : {}),
      ...(install ? { install } : {}),
      ...(login ? { login } : {}),
      ...(fallbackLogin ? { fallbackLogin } : {}),
      ...(entry?.docsUrl ? { docsUrl: entry.docsUrl } : {}),
      ...(catalogRefresh ? { refreshCatalog: async () => await catalogRefresh.refresh() } : {}),
      // The pane's own Log In (a terminal tab running the login); a page with none opens the same tab.
      logIn: async (command) => {
        if (signIn?.openLogIn) return signIn.openLogIn(pick.harness, command);
        if (signIn) {
          signIn.logIn(pick.harness, command);
          return true;
        }
        await postNative("tab.open", loginTerminal(command, setupCwd));
        return true;
      },
      ...(setupPollMs ? { pollMs: setupPollMs } : {}),
    });
  };
  useEffect(() => {
    for (const [id, ready] of setups.setups) {
      // A "cannot run it yet" failure whose harness acpmux lists after all (a slow first start) clears
      // like a ready one: the harness runs (oh-my-pi, 2026-12-13).
      const stale = ready.phase.kind === "failed" && ready.phase.reasonKey === "harnesses.stillCannotRun";
      if (ready.phase.kind !== "ready" && !stale) continue;
      const { pick } = ready;
      // Once acpmux lists the harness (its rescan found the CLI), the pick starts there like any other
      // harness's model; until then setup waits (harnessSetup.ts bounds it).
      const entry = pickerCatalog?.harnesses.find(
        (candidate) => candidate.id === pick.harness || candidate.acpmuxHarness === pick.harness,
      );
      const target = entry
        ? entry.installed
          ? entry.acpmuxHarness
          : undefined
        : snapshot.catalog.some((candidate) => candidate.id === pick.harness)
          ? pick.harness
          : undefined;
      if (!target) continue;
      const ownPick = setups.chatPick === id;
      clearHarnessSetup(id);
      // An Install with no model picked (the picker's Install row), or a pick the person has since
      // replaced with another model: the harness is ready and its models list; nothing starts.
      if (!pick.model || !ownPick) continue;
      combo({
        harness: target,
        model: pick.model,
        ...(pick.effort ? { effort: pick.effort } : {}),
        ...(pick.fast ? { fast: true } : {}),
      });
    }
  });
  const setupStrip = setup ? setupView(setup, t) : undefined;
  // Each harness's own progress, shown only under its tab in the model menu.
  const setupStrips = useMemo(() => {
    if (!setups.setups.size) return undefined;
    const strips: Record<string, QuickSetup> = {};
    for (const [id, each] of setups.setups) strips[id] = setupView(each, t).strip;
    return strips;
  }, [setups, t]);

  const switchFailed = snapshot.switching?.phase === "failed";
  useEffect(() => {
    const wanted = crossing.current;
    if (!wanted) return;
    if (switchFailed) {
      crossing.current = undefined;
      return;
    }
    if (switching || !summary?.sessionId || summary.sessionId === wanted.from || harness !== wanted.harness) return;
    crossing.current = undefined;
    // The switch already sent the model, and the effort and Fast it could resolve against the new
    // session's options. Each is resent only where the session still reports another value (an older
    // acpmux whose attach named no options): now if the agent runs that model, else once it reports it.
    pending.current = undefined;
    if (wanted.effort && current === wanted.model) {
      // Ultracode is no level row but rides the effort option where the session offers its switch.
      const offered = efforts.map((choice) => choice.id);
      if (effort && wanted.effort !== runningEffort && effortTakes(wanted.effort, offered, hasUltracode))
        onEffort(effort.id, wanted.effort);
    } else if (wanted.effort)
      pending.current = { sessionId: summary.sessionId, from: current, model: wanted.model, effort: wanted.effort };
    if (wanted.fast) fastWanted.current = { sessionId: summary.sessionId, model: wanted.model };
  });
  const fastValue = fastMode?.currentValue;
  useEffect(() => {
    const wanted = fastWanted.current;
    if (!wanted) return;
    if (wanted.sessionId !== summary?.sessionId) {
      fastWanted.current = undefined;
      return;
    }
    if (current !== wanted.model || !fastMode) return;
    fastWanted.current = undefined;
    if (comboFast && fastValue !== comboFast.value) sendOption(comboFast.configId, comboFast.value);
  });
  const defaulted = shown !== undefined && isDefaultChoice(model ?? { id: shown });
  // A harness still starting draws its last session's options, which name no model this chat runs.
  const resolvedNow = switching ? undefined : resolvedModel(summary);
  useEffect(() => {
    if (harness && resolvedNow) rememberResolvedDefault(harness, resolvedNow);
  }, [harness, resolvedNow]);
  const opening =
    !switching &&
    snapshot.sessionId !== undefined &&
    (summary === undefined || (summary.sessionId !== "" && summary.sessionId !== snapshot.sessionId));
  const openingEntry = opening ? snapshot.sessions.find((entry) => entry.sessionId === snapshot.sessionId) : undefined;
  const keptChips = loadChatChips(opening ? snapshot.sessionId : summary?.sessionId || undefined);
  const chipHarness =
    harness ??
    openingEntry?.harness ??
    (opening ? keptChips?.harness : (pickerFaceHarness(pickerEntries) ?? pickerEntries[0]?.id));
  // Keep an on tier only for this chat and option: ComposerPickers stays mounted across chat
  // switches, so a plain/off chat must not inherit another's tier.
  const fastScope = `${summary?.sessionId ?? `new:${chipHarness ?? ""}`}\u0000${chipHarness ?? ""}\u0000${fastOption?.id ?? ""}`;
  const rememberedFastValue = lastFastValue?.scope === fastScope ? lastFastValue.value : undefined;
  useEffect(() => {
    if (fastCurrentValue === undefined || fastCurrentValue === fastOffValue) return;
    setLastFastValue((prev) =>
      prev?.scope === fastScope && prev.value === fastCurrentValue
        ? prev
        : { scope: fastScope, value: fastCurrentValue },
    );
  }, [fastScope, fastCurrentValue, fastOffValue]);
  const {
    chipEntry,
    fresh,
    opensListed,
    keptModel,
    listedModel,
    predictedId,
    includedShown,
    aliasRelease,
    predictedModel,
    v2Chip,
    named,
    modelName,
  } = resolveModelNamingState({
    snapshot,
    summary,
    pickerCatalog,
    modelCatalog,
    allEntries,
    models,
    model,
    catalogModel,
    runningModel,
    runningRelease,
    included,
    includedAll,
    harness,
    chipHarness,
    shown,
    defaulted,
    resolvedNow,
    switching,
    opening,
    openingEntry,
    keptChips,
    folder,
    onNewTab,
    rememberedModelFor,
    t,
  });
  useEffect(() => {
    if (harness && shown && aliasRelease && aliasRelease === runningRelease && !switching)
      rememberResolvedAlias(harness, shown, aliasRelease);
  }, [harness, shown, aliasRelease, runningRelease, switching]);
  // Until the session reports options (new chat, agent starting), the effort chip draws what this
  // harness's chats last showed (chipMemory.ts) and the access chip acpmux's start-mode answer
  // (startMode.ts), never grey bars; the session's values then replace them (cx-ncc.58, Leo 2026-10-13).
  const awaiting =
    chipHarness !== undefined && (!summary?.sessionId || (switching && snapshot.switching?.phase !== "failed"));
  // The agent's "default" level names the running model's default effort; never guess the first level.
  const effortDefaulted = effort?.currentValue === "default";
  const effortValue = effort && (effortDefaulted ? defaultEffort : effort.currentValue);
  const effortChoice = efforts.find((choice) => choice.id === effortValue);
  const ultracodeOn = ultracodeOffered && ultracodeOption?.currentValue === "on";
  // The owning daemon carries the resolved start effort across the attach gap; it clears once
  // options arrive.
  // A Cloud v2 chat whose open session reports no options yet waits the same way: its level is the one Cloud
  // chats last showed, never an empty chip beside the bridge's name.
  const v2Silent = v2Chip !== undefined && !awaiting && effort === undefined;
  // An attached/resumed session reports its sessionId before its configOptions arrive (parallel to
  // `modesComing` below): keep the catalog/last-session levels instead of flashing Reasoning: None.
  const effortComing =
    !!summary?.sessionId &&
    !switching &&
    !summary.configOptions &&
    !profileDeclaresNoEffort &&
    ((levelRow?.efforts.length ?? 0) > 1 ||
      (harnessProfiles.get(chipHarness)?.configOptions?.some(isEffortOption) ?? false));
  const effortAwaited = awaiting || v2Silent || effortComing || summary?.pendingEffort !== undefined;
  // Another chat's chips are no guess for an opened chat that ran before (opensListed). This Mac's
  // chats and Cloud's keep their own (chipMemory.ts): a new chat on a Cloud machine draws what Cloud
  // chats last showed, never this Mac's. A chat on another Mac keeps none.
  const chipPlace: ChipPlace | undefined = onCloud
    ? "cloud"
    : snapshot.origin === "remote" || snapshot.origin === "peer" || summary?.peer || summary?.host
      ? undefined
      : "local";
  useEffect(() => {
    levelPlace.current = { harness: chipHarness, place: chipPlace };
  }, [chipHarness, chipPlace]);
  const lastChips =
    (awaiting || v2Silent) && chipHarness && !opensListed && chipPlace
      ? loadLastChips()[lastChipsKey(chipHarness, chipPlace)]
      : undefined;
  // A harness no chat has shown here yet names the level acpmux starts it on (`_acpmux/harnesses`
  // start). An opened chat that ran before names its listed row's level, never a start level.
  const start = snapshot.catalog.find((entry) => entry.id === chipHarness)?.start;
  const tabStart = start?.newTab;
  const effortStart =
    onNewTab && tabStart?.model && tabStart.model === shown && (tabStart.effort || tabStart.effortUnfit)
      ? tabStart
      : start;
  const startEffort =
    summary?.pendingEffort ??
    (!effortAwaited
      ? undefined
      : opensListed
        ? (openingEntry?.effort ?? (keptModel && listedModel === keptModel ? keptChips?.effort : undefined))
        : effortStart?.effort);
  const startEffortKey = startEffort ? LEVEL_KEYS[startEffort] : undefined;
  const pendingEffort = lastChips?.effort ?? (startEffortKey ? t(startEffortKey) : undefined);
  // The button names a level, never the word Reasoning (Leo 2026-10-20): the listed level, else the
  // level the effort value is (one the model's row lacks), else what this harness's chats last
  // showed, else acpmux's start level. Unknown: the button names the model alone.
  const effortLabel =
    effort && efforts.length > 1
      ? ultracodeOn
        ? t("effort.level.ultracode")
        : (effortChoice?.name ?? levelName(effort.options, effortValue, t) ?? pendingEffort)
      : undefined;
  // An unresolved level is not remembered: the next chat would paint it as a pick.
  const effortShown = effortChoice || ultracodeOn ? effortLabel : undefined;
  // What this chat reports is kept for it (chatChipMemory.ts), so it names its model again before it
  // reports next time. A pick still in flight is kept by `land`, not overwritten by the model it leaves.
  const keptId = shown && !isDefaultChoice({ id: shown }) ? shown : resolvedNow;
  const keptEffort = effortValue && effortValue !== "default" ? effortValue : undefined;
  useEffect(() => {
    if (!summary?.sessionId || !harness || !keptId || switching || summary.confirmedModel !== undefined) return;
    rememberChatChips(summary.sessionId, { harness, model: keptId, ...(keptEffort ? { effort: keptEffort } : {}) });
    if (isCloudV2Chat({ harness })) rememberCloudV2Model(keptId);
  }, [summary?.sessionId, summary?.confirmedModel, harness, keptId, keptEffort, switching]);
  // Before the session reports its effort option, the menu's Effort is a live pick, never a picture
  // (P0 #8): use the last session's levels only for the same model, else the chip model's
  // catalog levels under acpmux's generic `effort` id, which it resolves to the harness's own option
  // (model_options.rs). A pick goes through `onEffort`; the pane holds it for the session it starts
  // (harnessSwitch.ts pickConfig).
  if (!effortAwaited && heldPick !== undefined) {
    setHeldPick(undefined);
  }
  const reported = effort !== undefined && efforts.length > 1;
  const { heldOption, heldLevels, cloudStartChip, heldValue, heldChoice, heldShort } = resolveHeldEffortState({
    reported,
    effortAwaited,
    chipHarness,
    shown,
    listedModel,
    predictedId,
    includedShown,
    catalogModel,
    pickerCatalog,
    pickerEntries,
    snapshot,
    summary,
    heldPick,
    startLevel,
    startEffort,
    lastChips,
    opensListed,
    t,
  });
  // Before a chat reports its modes, the access chip names the mode acpmux says it will start in
  // (`_acpmux/start_mode`: kept answer first, then the asked one), never the harness's last chat's
  // mode; nothing when none is set. An existing chat can name the mode in its own list row.
  // A new chat here sent to a Cloud machine (`startsOnCloud`) starts at the person's start
  // level there (cloudStartMode): this Mac's answer for the machine's agent tells the level, never
  // the mode itself (cloud-ergo-start-chat).
  const local = fresh && snapshot.origin !== "remote" && snapshot.origin !== "peer" && !snapshot.startsOnCloud;
  // The access chip waits on the chat's modes, not on its session id: a session acpmux attached
  // reports its id before its modes (`summary.modes` absent), and dropping the start mode in that
  // gap blanked the chip between "Bypass permissions" and the reported mode (Leo 2026-11-26: "the
  // bypass permissions appears then disappears after it loaded in").
  // Only a harness known to report modes waits: one that reports none never fills the gap.
  const chipCatalogEntry = snapshot.catalog.find((entry) => entry.id === chipHarness);
  const chipFamily = summary?.family ?? chipCatalogEntry?.family;
  const modesComing =
    !!summary?.sessionId &&
    !switching &&
    !summary.modes &&
    chipCatalogEntry?.modeless !== true &&
    (chipCatalogEntry?.reportsModes === true || harnessFamilyMenu(chipFamily, chipHarness) !== undefined);
  const modesAwaited = modes.length === 0 && (awaiting || modesComing);
  const modeMissing = modes.length > 0 && !mode && !planFace && awaiting;
  const asksStart = (modesAwaited || modeMissing) && local;
  // The agent the Cloud machine starts (cloudStartAgent): the composer's own, except UniiChat (shown
  // by a Mac with no agent CLI), which the send omits so the machine starts Claude. An agent whose
  // Cloud modes are unknown keeps the generic label: the machine decides.
  const cloudAgent = cloudStartAgent(chipFamily, chipHarness);
  const cloudKnown = cloudAgent.named;
  const cloudFamily = cloudAgent.family;
  const cloudHarness = cloudAgent.harness;
  // The chat starts on the machine, so a session this Mac's acpmux already opened for it (a real
  // app's New Agent Chat does) never decides the chip (journey run 43021965230: every cell read "Mode").
  const startsCloud = fresh && snapshot.startsOnCloud === true && snapshot.switching?.phase !== "failed";
  // A Cloud chat whose agent has not reported its modes yet (its machine still starting it): the page
  // no longer starts on Cloud (a session id ends the Cloud pick, App.tsx `cloudPicked`), so the chip
  // read a bare "Mode" until Claude started there, though the send carried the mode picked for it.
  const cloudAttached =
    !startsCloud &&
    !switching &&
    modesAwaited &&
    (summary?.hostKind === "cloud" || (opening && openingEntry?.hostKind === "cloud"));
  const levelAnswer = useStartMode(
    startsCloud || cloudAttached ? cloudHarness : chipHarness,
    folder ?? summary?.cwd,
    asksStart || startsCloud || cloudAttached,
  );
  const rememberedStartId = modeBucketHere ? newChatModeFor(modeBucketHere, chipHarness) : undefined;
  // A held fork starts on this Mac's acpmux in its start mode (or its Cloud start mode on a Cloud
  // chat) unless a mode is held with it or remembered for that harness (harnessAccess.ts).
  const forkEntry = forkTarget ? snapshot.catalog.find((entry) => entry.id === forkTarget) : undefined;
  const forkCloudAgent =
    forkTarget && modeBucketHere === "cloud" ? cloudStartAgent(forkEntry?.family, forkTarget) : undefined;
  const forkStart = useStartMode(
    forkCloudAgent ? forkCloudAgent.harness : forkTarget,
    folder ?? summary?.cwd,
    forkTarget !== undefined && (modeBucketHere === "local" || modeBucketHere === "cloud"),
  );
  const forkCloudDefault =
    forkCloudAgent && forkStart !== undefined
      ? cloudStartMode(forkCloudAgent.family, forkCloudAgent.harness, forkStart)
      : undefined;
  const forkAccess = forkTarget
    ? harnessAccess(forkTarget, snapshot.catalog, harnessProfiles, {
        picked: held?.mode,
        remembered: modeBucketHere ? newChatModeFor(modeBucketHere, forkTarget) : undefined,
        start: forkCloudAgent
          ? forkCloudDefault
            ? { modeId: forkCloudDefault.id, name: forkCloudDefault.name }
            : undefined
          : forkStart,
        fullAccessWarning: t(PICKER_LABELS.fullAccessWarning),
      })
    : undefined;
  // A pick on that chip is held with the fork, and is the harness's last pick for a new chat.
  const pickForkMode = (modeId: string) => {
    if (!sessionId || !forkTarget || !holdForkMode(sessionId, forkTarget, modeId)) return;
    if (modeBucketHere) rememberNewChatMode(modeBucketHere, forkTarget, modeId);
  };
  // This Mac's start mode names only a chat this Mac starts; for a Cloud start it is the level.
  const startAnswer = startsCloud || cloudAttached ? undefined : levelAnswer;
  // A chat this Mac's acpmux runs, not a peer's, remote host's or cloud's. A peer's chat arrives over
  // this Mac's connection; its summary or listed row names the peer (server/peer_forward.rs adds
  // `peer` to the reply, not the session, so the attach detail has none).
  const listedEntry = summary?.sessionId
    ? snapshot.sessions.find((session) => session.sessionId === summary.sessionId)
    : undefined;
  const onThisMac =
    snapshot.origin !== "remote" &&
    snapshot.origin !== "peer" &&
    !summary?.peer &&
    !listedEntry?.peer &&
    !summary?.host &&
    summary?.hostKind !== "cloud";
  // A local chat whose menu has a full-access row probes whether full access is managed off, and
  // re-probes on `_acpmux/start_mode_changed` (#23322). Options-chip choices count too: a harness
  // may offer full access only as a config option (review 48).
  const extraOptions = extraConfigOptions(summary);
  useFullAccessProbe(
    chipHarness,
    folder ?? summary?.cwd,
    !asksStart &&
      onThisMac &&
      (modes.some((choice) => unrestricted(choice.id)) ||
        (summary?.harness === "opencode" && summary.openCodeAccess === true) ||
        extraOptions.some((option) => option.options.some((choice) => unrestricted(choice.value)))),
  );
  // Full access managed off bounds only chats this Mac's daemon runs (review 37).
  const fullAccessManaged = useFullAccessManaged() && onThisMac;
  const cloudSentPick = useCloudModePick(cloudHarness);
  const {
    highest,
    cloudAsking,
    cloudPick,
    modeToKeep,
    startMode,
    pendingMenu,
    shownStart,
    startModeName,
    pendingModeLabel,
    pendingModeId,
    pendingModeIcon,
    openCodeCurrent,
    accessModes,
    pendingAccessModes,
  } = resolvePendingAccessState({
    snapshot,
    summary,
    chipHarness,
    chipFamily,
    chipCatalogEntry,
    asksStart,
    startAnswer,
    startsCloud,
    cloudAttached,
    cloudKnown,
    cloudFamily,
    cloudHarness,
    cloudSentPick,
    levelAnswer,
    modesAwaited,
    rememberedStartId,
    onThisMac,
    fresh,
    switching,
    opening,
    openingEntry,
    listedEntry,
    modeMenu,
    modes,
    startsChat,
    holdsModePick,
    holdsStartMode,
    t,
  });
  useEffect(() => {
    if (summary?.sessionId && harness && modeToKeep) rememberChatMode(summary.sessionId, { harness, mode: modeToKeep });
  }, [summary?.sessionId, harness, modeToKeep]);
  // The access chip's render inputs, for the debug `chat_state` verb (chipProbe.ts).
  useEffect(() => {
    recordChipProbe({
      chipHarness: chipHarness ?? null,
      summaryHarness: harness ?? null,
      faceHarness: pickerFaceHarness(pickerEntries) ?? null,
      pickerHarnesses: pickerEntries.map((entry) => entry.id),
      catalog: snapshot.catalog.map((entry) => entry.id),
      sessionId: snapshot.sessionId ?? null,
      summarySessionId: summary?.sessionId ?? null,
      origin: snapshot.origin ?? null,
      startsOnCloud: snapshot.startsOnCloud === true,
      cloudStartMode: snapshot.cloudStartMode ?? null,
      switchingPhase: snapshot.switching?.phase ?? null,
      opening,
      fresh,
      awaiting,
      local,
      reportedModes: modes.map((choice) => choice.id),
      currentModeId: summary?.modes?.currentModeId ?? null,
      cloudAgent,
      cloudAsking: cloudAsking ?? null,
      cloudPick: cloudPick ?? null,
      startAnswer: startAnswer ?? null,
      highest: highest ?? null,
      startMode: startMode ?? null,
      startModeName: startModeName ?? null,
      accessModes: accessModes.map((choice) => choice.id),
      pendingAccessModes: pendingAccessModes.map((choice) => choice.id),
    });
  });
  // Each side keeps its own (chipMemory.ts `ChipPlace`, cmux#63719): a Cloud chat's level is Cloud's,
  // never the one this Mac's next chat draws. A Cloud start's chips draw Cloud's pick (cloudStartChip
  // below), never this memory.
  useEffect(() => {
    // Keep only a level the person picked here, not one the session reports.
    const picked = chipHarness && chipPlace ? levelPicked(chipHarness, chipPlace) : undefined;
    if (!awaiting && chipHarness && chipPlace && summary?.sessionId && effortShown && picked !== undefined)
      if (picked === (ultracodeOn ? "ultracode" : effortValue))
        rememberLastChips(chipHarness, { effort: effortShown }, chipPlace);
  }, [awaiting, chipHarness, chipPlace, summary?.sessionId, effortShown, effortValue, ultracodeOn]);
  const {
    modelChip,
    effortShort,
    quickEffortKind,
    quickEffortLevels,
    quickEffortCurrent,
    quickAccount,
    quickFast,
    hasStudioEffort,
    quickDetail,
    quickShort,
    usageNote,
    heldName,
    heldDetail,
    chipFace,
    picksModel,
    pickerHarness,
    pickerForkHeld,
  } = resolveChipDisplayState({
    snapshot,
    summary,
    modelName,
    named,
    catalogModel,
    chipEntry,
    chipHarness,
    chipFamily,
    v2Chip,
    shown,
    predictedModel,
    ultracodeOn,
    ultracodeOffered,
    effort,
    efforts,
    effortChoice,
    effortLabel,
    effortValue,
    heldLevels,
    heldValue,
    heldChoice,
    heldShort,
    heldPick,
    startLevel,
    effortStart,
    startEffort,
    pendingEffort,
    effortAwaited,
    awaiting,
    opensListed,
    cloudStartChip,
    profileDeclaresNoEffort,
    studio,
    held,
    menuAccountRow,
    chatAccounts,
    onCloud,
    fastMode,
    fastOffered,
    rememberedFastValue,
    showContextUsage,
    contextPercent,
    allEntries,
    pickerCatalog,
    onNewTab,
    harness,
    cloudServed,
    harnessesListed,
    included,
    t,
  });
  const onPickQuickEffort = (value: string) => {
    pending.current = undefined;
    if (quickEffortKind === "reported" && effort) {
      onEffort(effort.id, value);
    } else if (quickEffortKind === "held" && chipHarness) {
      setHeldPick({ harness: chipHarness, value });
      onEffort(heldOption?.id ?? "effort", value);
    }
  };
  const quick: QuickMenuExtras = {
    ...(quickEffortLevels
      ? {
          effort: {
            levels: quickEffortLevels,
            current: quickEffortCurrent,
            onPick: onPickQuickEffort,
            ...(reasoningSlider ? { slider: true, sliderStyle: reasoningSliderStyle } : {}),
          },
        }
      : {}),
    ...(quickAccount ? { account: quickAccount } : {}),
    // The sign-in the chat's agent runs on, this Mac or Cloud (cmux#63167).
    ...(summary?.authSource ? { signIn: summary.authSource } : {}),
    ...(quickFast ? { fast: quickFast } : {}),
    // "always" is the menu's own default, so it adds nothing.
    ...(menuSearchField !== "always" ? { searchField: menuSearchField } : {}),
  };
  const pickerFork: ModelPickerProps["fork"] = forks
    ? {
        targets: targetSet,
        hold: (target, name) => hold({ harness: target, ...(name ? { name } : {}) }),
        ...(pickerForkHeld ? { held: pickerForkHeld } : {}),
      }
    : undefined;
  const pickIncludedCombo = (picked: ModelCombo) => {
    // A model that runs here replaces any pick still waiting on a setup (that setup goes on).
    supersedeSetupPick();
    const to = includedPick(included, picked.harness, picked.model);
    if (to.offer && to.offer !== included[0] && includedNeedsConsent(cloudInference.get(), to.offer))
      void cloudInference.askConsent();
    combo(to.offer ? { ...picked, harness: to.harness, model: to.offer.model } : picked);
  };
  const pickIncludedHarness =
    pickHarness &&
    ((picked: string, pickedModel?: string, options?: Readonly<Record<string, string>>) => {
      supersedeSetupPick();
      const to = includedPick(included, picked, pickedModel);
      pickHarness(to.harness, to.model, options);
    });
  const hintIncludedHarness =
    onHarnessHint &&
    ((hinted: string | undefined) => onHarnessHint(hinted ? includedPick(included, hinted).harness : hinted));
  return (
    <ComposerPickersChips
      t={t}
      snapshot={snapshot}
      summary={summary}
      claudeConnect={claudeConnect}
      picksModel={picksModel}
      pickerEntries={pickerEntries}
      searchWords={pickerCatalog?.searchWords}
      pickerHarness={pickerHarness}
      shown={shown}
      predictedModel={predictedModel}
      held={held}
      heldName={heldName}
      heldDetail={heldDetail}
      modelName={modelName}
      chipFace={chipFace}
      signIn={signIn}
      modelChip={modelChip}
      setup={setup}
      setupStrip={setupStrip}
      setupStrips={setupStrips}
      efforts={efforts}
      currentEffort={currentEffort}
      recents={recents}
      onLand={(pickedModel) => {
        supersedeSetupPick();
        land(pickedModel);
      }}
      onEffort={(value) => {
        pending.current = undefined;
        if (effort) onEffort(effort.id, value);
      }}
      pickIncludedHarness={pickIncludedHarness}
      pickerFork={pickerFork}
      profiles={profiles}
      pickIncludedCombo={pickIncludedCombo}
      hintIncludedHarness={hintIncludedHarness}
      onHarnessEnable={onHarnessEnable}
      addAgent={addAgent}
      onCloud={onCloud}
      setUpPick={setUpPick}
      forks={forks}
      fastMode={fastMode}
      fastOffered={fastOffered}
      switching={switching}
      rememberedFastValue={rememberedFastValue}
      catalogRefresh={catalogRefresh}
      usageNote={usageNote}
      quick={quick}
      reasoningMenu={reasoningMenu}
      hasStudioEffort={hasStudioEffort}
      quickDetail={quickDetail}
      quickShort={quickShort}
      harnessesListed={harnessesListed}
      onAddAgent={onAddAgent}
      quickEffortLevels={quickEffortLevels}
      quickEffortCurrent={quickEffortCurrent}
      onPickQuickEffort={onPickQuickEffort}
      effortDefaulted={effortDefaulted}
      effortShort={effortShort}
      reasoningSlider={reasoningSlider}
      reasoningSliderStyle={reasoningSliderStyle}
      forkTarget={forkTarget}
      forkAccess={forkAccess}
      sessionId={sessionId}
      fullAccessManaged={fullAccessManaged}
      pickForkMode={pickForkMode}
      accessModes={accessModes}
      pendingModeLabel={pendingModeLabel}
      pendingModeId={pendingModeId}
      pendingModeIcon={pendingModeIcon}
      pendingAccessModes={pendingAccessModes}
      openCodeCurrent={openCodeCurrent}
      cloudAsking={cloudAsking}
      planFace={planFace}
      mode={mode}
      modeMissing={modeMissing}
      shownStart={shownStart}
      chipHarness={chipHarness}
      onMode={onMode}
      pendingMenu={pendingMenu}
      showPlan={showPlan}
      plan={plan}
      planning={planning}
      nextLastModeValue={nextLastModeValue}
      modes={modes}
      opening={opening}
      extraOptions={extraOptions}
      sendOption={sendOption}
    />
  );
}

type PickerEntriesAndModesInput = {
  snapshot: AcpmuxSnapshot;
  summary: AcpmuxSnapshot["summary"];
  allEntries: ReturnType<typeof composerPickerEntries>;
  pickerCatalog: PickerCatalog | undefined;
  onCloud: boolean;
  cloudServed: CloudServed | undefined;
  cloudSwitch: boolean;
  v2Chat: boolean;
  v2Agent: string | undefined;
  v2Model: string | undefined;
  includedAll: readonly IncludedOffer[];
  includedTiers: ReturnType<typeof useCloudInference>;
  t: ReturnType<typeof useT>;
};

function resolvePickerEntriesAndModes({
  snapshot,
  summary,
  allEntries,
  pickerCatalog,
  onCloud,
  cloudServed,
  cloudSwitch,
  v2Chat,
  v2Agent,
  v2Model,
  includedAll,
  includedTiers,
  t,
}: PickerEntriesAndModesInput) {
  const v2 = cloudV2On(snapshot.catalog);
  const v2Entries = v2
    ? cloudV2PickerEntries(
        allEntries,
        summary,
        (agent) => (agent ? allEntries.find((entry) => entry.id === agent)?.name : t("composer.cloud")),
        v2Agent ?? cloudV2Agent(cloudV2LastModel()),
      )
    : allEntries;
  const legacyCloud = onCloud && !cloudServed && !v2;
  const included = v2 && onCloud && !v2Chat ? includedAll : NO_INCLUDED;
  const includedAccount = t(includedTiers?.retention?.free ? "cloudIncluded.accountFree" : "cloudIncluded.account");
  const includedNote = (tier: "zdr" | "retained", more?: number) =>
    more
      ? {
          text: t("cloudIncluded.noteSharedMore", { times: more }),
          title: t("cloudIncluded.noteSharedMoreLong", { times: more }),
        }
      : {
          text: t(includedNoteKey(tier)),
          title: t(tier === "retained" ? "cloudIncluded.noteSharedLong" : "cloudIncluded.noteZdrLong"),
        };
  // What a new Cloud chat's picker lists: the plan's included models first, then the machine's agents.
  const cloudNewEntries = (offers: readonly IncludedOffer[]) =>
    withIncludedEntries(
      cloudPickerEntries(cloudV2PickerEntries(allEntries, undefined, () => undefined)),
      offers,
      includedNote,
      includedAccount,
    );
  // A started Cloud v2 chat lists them too, around its own entry (Austin 2026-12-06: "we should be able to fork to
  // other models and stuff for the cloud stuff"): a pick of another entry opens a new Cloud chat on it.
  // On This Mac (whether or not Cloud v2 is enabled), the cmux models endpoint reads as the cmux entry under Antigravity, over OpenCode.
  const localCmuxEntries = (entries: typeof allEntries) =>
    withLocalCmuxEntry(entries, includedAccount, includedAll, includedNote);
  const pickerEntries = v2
    ? onCloud && !v2Chat
      ? cloudNewEntries(included)
      : v2Chat && cloudSwitch
        ? withCloudSwitchEntries(
            v2Entries,
            cloudNewEntries(includedAll),
            includedAll,
            v2Agent,
            v2Model ? cloudV2ModelId(v2Model) : undefined,
            includedNote,
          )
        : localCmuxEntries(v2Entries)
    : legacyCloud
      ? cloudPickerEntries(allEntries)
      : onCloud && cloudServed
        ? cloudServedEntries(allEntries, cloudServed)
        : localCmuxEntries(allEntries);
  const profiles =
    pickerCatalog && !onCloud && !isCloudV2Chat(summary)
      ? catalogProfiles(snapshot.catalog, pickerCatalog.harnesses)
      : undefined;
  const models: Choice[] = cloudV2OwnModels(sessionModels(snapshot.catalog, summary), v2Agent);
  const modeMenu = harnessModeMenu(
    summary?.family,
    summary?.harness,
    (summary?.modes?.availableModes ?? []).map((mode) => mode.id),
  );
  const allModes: ModeChoice[] = shownModes(
    modeMenu,
    (summary?.modes?.availableModes ?? []).map((mode) => ({
      id: mode.id,
      name: mode.name || mode.id,
      ...(mode.description ? { description: mode.description } : {}),
    })),
    summary?.modes?.currentModeId,
  );
  const plan = modeMenu?.rows.some((row) => isPlan(row.id)) ? undefined : allModes.find((choice) => isPlan(choice.id));
  const modes = allModes.filter((choice) => choice !== plan);
  return { included, pickerEntries, profiles, models, modeMenu, plan, modes };
}

function lookupKinRows(pickerCatalog: PickerCatalog | undefined, family: string | undefined, id: string | undefined) {
  return [
    ...(pickerCatalog?.harnesses.filter((entry) => entry.id === family) ?? []),
    ...(pickerCatalog?.harnesses ?? []),
  ].map((entry) => catalogRow(entry.models, id));
}

function isKnownModelRelease(
  modelCatalog: ReturnType<typeof useModelCatalogState>["catalog"],
  id: string | undefined,
): id is string {
  const bare = id?.replace(/\[[^\]]*\]$/, "");
  return (
    !!bare &&
    !isDefaultChoice({ id: bare }) &&
    (bare in modelCatalog.models ||
      modelCatalog.harnesses.some((harness) => harness.models.some((model) => model.id === bare)))
  );
}

type RunningModelOptionsInput = {
  snapshot: AcpmuxSnapshot;
  summary: AcpmuxSnapshot["summary"];
  pickerCatalog: PickerCatalog | undefined;
  modelCatalog: ReturnType<typeof useModelCatalogState>["catalog"];
  effort: NonNullable<AcpmuxSnapshot["summary"]>["configOptions"] extends readonly (infer O)[] | undefined
    ? O | undefined
    : undefined;
  sendOption: Props["onEffort"];
  t: ReturnType<typeof useT>;
};

function resolveRunningModelOptions({
  snapshot,
  summary,
  pickerCatalog,
  modelCatalog,
  effort,
  sendOption,
  t,
}: RunningModelOptionsInput) {
  const runningModel =
    summary?.model && isDefaultChoice({ id: summary.model })
      ? (resolvedModel(summary) ?? (summary.harness ? loadResolvedDefaults()[summary.harness] : undefined))
      : summary?.model;
  const kinRows = (id = runningModel) => lookupKinRows(pickerCatalog, summary?.family, id);
  const ownRow = catalogRow(
    pickerCatalog?.harnesses.find((entry) => entry.acpmuxHarness === summary?.harness || entry.id === summary?.harness)
      ?.models,
    runningModel,
  );
  const catalogModel = ownRow ?? kinRows().find((row) => row !== undefined);
  // Levels and the agent's "default" come from this chat's own model row, else its release's row (Leo 2026-10-22: "this should just show the effort
  // too right? and then the effort tells you what you're already currrently on?"). A profile's probed row (a claude-sr2 chat's Opus 5.5) names the model but no level; the release's row does.
  // An alias ("opus") is not a release: it depends on the installed harness, so another profile's row never lends levels. Its release is what its own row names, else acpmux's row, else what the session's model option reports (Claude Code's `opus` running claude-opus-5-5), once no switch or pick is in flight. A release is an id the catalog lists as a model; unknown, the button names no level.
  const modelOption = summary?.configOptions?.find((option) => option.category === "model" || option.id === "model");
  const settled =
    snapshot.switching === undefined && (!summary?.confirmedModel || summary.confirmedModel === summary.model);
  const runningRelease = [
    runningModel,
    ownRow?.release,
    snapshot.catalog.find((entry) => entry.id === summary?.harness)?.models.find((row) => row.id === runningModel)
      ?.release,
    settled && typeof modelOption?.currentValue === "string" ? modelOption.currentValue : undefined,
  ].find((id): id is string => isKnownModelRelease(modelCatalog, id));
  const releaseRows = runningRelease
    ? [
        ...kinRows(runningRelease).filter((row) => row?.id === runningRelease && !row.release),
        ...kinRows(runningRelease),
      ].filter((row) => row !== undefined)
    : [];
  const levelRow = ownRow?.efforts.length ? ownRow : (releaseRows.find((row) => row.efforts.length > 0) ?? ownRow);
  const defaultEffort =
    ownRow?.defaultEffort ?? releaseRows.find((row) => row.defaultEffort !== undefined)?.defaultEffort;
  const profileDeclaresNoEffort = Boolean(
    (ownRow?.own?.efforts === true && ownRow.efforts.length === 0) ||
    snapshot.catalog
      .find((entry) => entry.id === summary?.harness)
      ?.models.some(
        (model) =>
          model.id === runningModel &&
          Object.hasOwn(model, "efforts") &&
          Array.isArray(model.efforts) &&
          model.efforts.length === 0,
      ),
  );
  const efforts: Choice[] = reasoningChoices(
    effort?.options ?? [],
    {
      ...(levelRow ? { efforts: levelRow.efforts } : {}),
      ...(defaultEffort ? { defaultEffort } : {}),
      ...(levelRow?.own?.efforts || profileDeclaresNoEffort ? { own: { efforts: true } } : {}),
      ...(profileDeclaresNoEffort ? { noEffort: true } : {}),
    },
    t,
  );
  const ultracodeOption = summary?.configOptions?.find((option) => option.id === ULTRACODE);
  const ultracodeOffered = ultracodeOption !== undefined && efforts.some((choice) => choice.id === "xhigh");
  const fastOption = snapshot.summary?.configOptions?.find(isFastModeOption) ?? pendingSpeed(snapshot, catalogModel);
  const fastOn =
    fastOption?.options.find((option) => /^(on|true|enabled)$/i.test(option.value)) ?? fastOption?.options[1];
  const fastOff =
    fastOption?.options.find((option) => /^(off|false|disabled)$/i.test(option.value)) ?? fastOption?.options[0];
  const fastMode =
    fastOption && fastOn && fastOff && fastOn.value !== fastOff.value
      ? {
          name: fastOption.name ?? t("picker.fastModeSection"),
          currentValue: fastOption.currentValue,
          onValue: fastOn.value,
          offValue: fastOff.value,
          onLabel: fastOn.name ?? fastOn.value,
          offLabel: fastOff.name ?? fastOff.value,
          values: fastOption.options.map((option) => option.value),
          choices: fastOption.options,
          lastOnValue:
            fastOption.currentValue && fastOption.currentValue !== fastOff.value ? fastOption.currentValue : undefined,
          onPick: (value: string) => sendOption(fastOption.id, value),
        }
      : undefined;
  const fastOffered =
    fastMode !== undefined && (catalogModel?.fast !== false || fastMode.currentValue !== fastMode.offValue);
  return {
    runningModel,
    catalogModel,
    runningRelease,
    levelRow,
    defaultEffort,
    profileDeclaresNoEffort,
    efforts,
    ultracodeOption,
    ultracodeOffered,
    fastOption,
    fastMode,
    fastOffered,
  };
}

type ModelNamingStateInput = {
  snapshot: AcpmuxSnapshot;
  summary: AcpmuxSnapshot["summary"];
  pickerCatalog: PickerCatalog | undefined;
  modelCatalog: ReturnType<typeof useModelCatalogState>["catalog"];
  allEntries: ReturnType<typeof composerPickerEntries>;
  models: Choice[];
  model: Choice | undefined;
  catalogModel: { id: string; name?: string; release?: string } | undefined;
  runningModel: string | undefined;
  runningRelease: string | undefined;
  included: readonly IncludedOffer[];
  includedAll: readonly IncludedOffer[];
  harness: string | undefined;
  chipHarness: string | undefined;
  shown: string | undefined;
  defaulted: boolean;
  resolvedNow: string | undefined;
  switching: boolean;
  opening: boolean;
  openingEntry: AcpmuxSnapshot["sessions"][number] | undefined;
  keptChips: ReturnType<typeof loadChatChips>;
  folder: string | undefined;
  onNewTab: boolean;
  rememberedModelFor: ReturnType<typeof useLastModelLookup>;
  t: ReturnType<typeof useT>;
};

function resolveModelNamingState({
  snapshot,
  summary,
  pickerCatalog,
  modelCatalog,
  allEntries,
  models,
  model,
  catalogModel,
  runningModel,
  runningRelease,
  included,
  includedAll,
  harness,
  chipHarness,
  shown,
  defaulted,
  resolvedNow,
  switching,
  opening,
  openingEntry,
  keptChips,
  folder,
  onNewTab,
  rememberedModelFor,
  t,
}: ModelNamingStateInput) {
  const kinRows = (id = runningModel) => lookupKinRows(pickerCatalog, summary?.family, id);
  const releaseName = (id: string) =>
    kinRows(id).find((row) => row?.id === id || row?.release === id)?.name ?? modelIdName(id, t);
  const startingId = (agent: string) => {
    const entry = pickerCatalog?.harnesses.find((candidate) => (candidate.acpmuxHarness ?? candidate.id) === agent);
    const pickFolder = folder ?? summary?.cwd;
    const asked = defaultModel(
      agent,
      snapshot.catalog,
      harnessProfiles,
      pickFolder,
      onNewTab,
      rememberedModelFor(agent, pickFolder) ?? null,
    );
    const id = asked && !isDefaultChoice({ id: asked }) ? asked : entry?.defaultModel;
    return id && !isDefaultChoice({ id }) ? id : undefined;
  };
  const startingModel = (agent: string) => {
    const entry = pickerCatalog?.harnesses.find((candidate) => (candidate.acpmuxHarness ?? candidate.id) === agent);
    const id = startingId(agent);
    if (!id) return undefined;
    const offered = includedOfferFor(included, agent, id);
    const name = offered
      ? includedRowName(offered)
      : (entry?.models.find((choice) => choice.id === id)?.name ??
        models.find((choice) => choice.id === id)?.name ??
        modelIdName(id, t));
    const release = isKnownModelRelease(modelCatalog, id) ? undefined : loadResolvedAlias(agent, id);
    return release ? aliasNamedAsRelease(name, releaseName(release)) : name;
  };
  const chipEntry = pickerCatalog?.harnesses.find((entry) => (entry.acpmuxHarness ?? entry.id) === chipHarness);
  const unreported = shown === undefined && chipHarness !== undefined && (!summary?.sessionId || switching);
  const fresh = opening
    ? openingEntry?.unsent === true && !openingEntry.host && !openingEntry.peer && openingEntry.hostKind !== "cloud"
    : (summary?.turnCount ?? 0) === 0 && !summary?.host && summary?.hostKind !== "cloud";
  const opensListed = opening && !fresh;
  const silent = !opening && !switching && shown === undefined && !!summary?.sessionId && !fresh;
  const keptModel = keptChips && keptChips.harness === chipHarness ? keptChips.model : undefined;
  const listedModel =
    opening && openingEntry?.model && !isDefaultChoice({ id: openingEntry.model })
      ? openingEntry.model
      : opening || silent
        ? keptModel
        : undefined;
  const predictedId =
    unreported && fresh
      ? (loadResolvedDefaults()[chipHarness] ??
        pickerCatalog?.harnesses.find((entry) => (entry.acpmuxHarness ?? entry.id) === chipHarness)?.defaultModel ??
        defaultModel(
          chipHarness,
          snapshot.catalog,
          undefined,
          undefined,
          false,
          rememberedModelFor(chipHarness) ?? null,
        ))
      : undefined;
  const resolvedId = unreported
    ? predictedId
    : defaulted
      ? (resolvedNow ?? (harness ? loadResolvedDefaults()[harness] : undefined))
      : undefined;
  const resolvedName =
    resolvedId &&
    (models.find((choice) => choice.id === resolvedId && !isDefaultChoice(choice))?.name ??
      snapshot.catalog
        .find((entry) => entry.id === chipHarness)
        ?.models.find((choice) => choice.id === resolvedId && !isDefaultChoice(choice))?.name ??
      modelIdName(resolvedId, t));
  // A New Tab's chat names the model it will start on (the last pick here), not the default's last
  // resolution (Leo 2026-10-13: "Claude Sonnet 5", then his Opus 5.5).
  const starting = shown === undefined && chipHarness && fresh && !switching ? startingModel(chipHarness) : undefined;
  // A reported model is named as people say it, never by its raw id (Leo 2026-10-20: the chip read
  // "claude-opus-5-5", a profile that lists models without names): the model catalog's row (from
  // any harness, catalogModel), else the session's own name when that is more than its id, else a
  // name read off the id ("Opus 5.5").
  // A v2 chat's own name for its model is the bridge's, often the id again (cloudV2.ts `cloudV2ModelName`).
  const ownName =
    model?.name && ownModelName(model.id, model.name)
      ? isCloudV2Chat(summary)
        ? cloudV2ModelName(model.id, model.name, undefined, () => "") || undefined
        : model.name
      : undefined;
  const includedShown = !shown
    ? undefined
    : isCloudV2Chat(summary)
      ? includedOfferFor(includedAll, cloudV2Agent(shown), cloudV2ModelId(shown))
      : isLocalCmuxId(harness)
        ? includedAll.find((offer) => offer.model === shown)
        : includedOfferFor(included, harness, shown);
  const reportedName = shown
    ? includedShown
      ? includedRowName(includedShown)
      : ((catalogModel?.id === shown || catalogModel?.release === shown ? catalogModel?.name : undefined) ??
        ownName ??
        modelIdName(shown, t))
    : undefined;
  // An alias the harness names by its family alone ("opus" is "Opus" until Claude Code's own list
  // answers) is named as the release it runs ("Opus 5.5"), never the bare family (Leo 2026-11-02:
  // "WHY DOES IT ONLY SHOW OPUS"): the release the session's model option reports, else the one this
  // harness's alias last ran here. A name that says more than the family ("Opus plan · Sonnet
  // execute") stays.
  const aliasRelease =
    shown && !isKnownModelRelease(modelCatalog, shown) && !isDefaultChoice({ id: shown })
      ? runningRelease && runningRelease !== shown
        ? runningRelease
        : harness
          ? loadResolvedAlias(harness, shown)
          : undefined
      : undefined;
  const runningName =
    reportedName && aliasRelease ? aliasNamedAsRelease(reportedName, releaseName(aliasRelease)) : reportedName;
  const listedName =
    listedModel &&
    (kinRows(listedModel).find((row) => row?.id === listedModel || row?.release === listedModel)?.name ??
      modelIdName(listedModel, t));
  const harnessOnly = modelChipFallback(
    snapshot.catalog.find((entry) => entry.id === chipHarness),
    models,
  );
  const predictedModel =
    shown === undefined || defaulted ? (starting && chipHarness ? startingId(chipHarness) : resolvedId) : undefined;
  const startingPick = starting && chipHarness ? startingId(chipHarness) : undefined;
  const v2Chip = cloudV2PendingChip(
    { ...(chipHarness ? { harness: chipHarness } : {}), ...(shown ? { model: shown } : {}) },
    switching || !summary?.sessionId || cloudV2ModelUnnamed(shown),
    allEntries,
    (bare) => {
      const offered = includedAll.find((offer) => offer.model === bare);
      if (offered) return includedRowName(offered);
      return kinRows(bare).find((row) => row?.id === bare || row?.release === bare)?.name ?? modelIdName(bare, t);
    },
    (agent) => ({ id: startingId(agent), name: startingModel(agent) }),
    [keptModel, cloudV2LastModel()],
  );
  const named: { id?: string; name: string | undefined } = listedName
    ? { id: listedModel, name: listedName }
    : v2Chip
      ? { ...(v2Chip.id ? { id: v2Chip.id } : {}), name: v2Chip.name ?? t(PICKER_LABELS.model) }
      : opensListed
        ? { name: harnessOnly ?? t(PICKER_LABELS.model) }
        : defaulted || unreported
          ? starting
            ? { id: startingPick, name: starting }
            : resolvedName
              ? { id: resolvedId, name: resolvedName }
              : { name: harnessOnly ?? t(PICKER_LABELS.model) }
          : runningName
            ? { id: runningModel ?? shown, name: runningName }
            : starting
              ? { id: startingPick, name: starting }
              : { name: harnessOnly };
  const modelName = named.name;
  return {
    chipEntry,
    fresh,
    opensListed,
    keptModel,
    listedModel,
    predictedId,
    includedShown,
    aliasRelease,
    predictedModel,
    v2Chip,
    named,
    modelName,
  };
}

type HeldEffortStateInput = {
  reported: boolean;
  effortAwaited: boolean;
  chipHarness: string | undefined;
  shown: string | undefined;
  listedModel: string | undefined;
  predictedId: string | undefined;
  includedShown: IncludedOffer | undefined;
  catalogModel: { efforts: readonly string[]; defaultEffort?: string } | undefined;
  pickerCatalog: PickerCatalog | undefined;
  pickerEntries: ModelPickerProps["catalog"];
  snapshot: AcpmuxSnapshot;
  summary: AcpmuxSnapshot["summary"];
  heldPick: { harness: string; value: string } | undefined;
  startLevel: { harness: string; value: string } | undefined;
  startEffort: string | undefined;
  lastChips: { effort?: string } | undefined;
  opensListed: boolean;
  t: ReturnType<typeof useT>;
};

function resolveHeldEffortState({
  reported,
  effortAwaited,
  chipHarness,
  shown,
  listedModel,
  predictedId,
  includedShown,
  catalogModel,
  pickerCatalog,
  pickerEntries,
  snapshot,
  summary,
  heldPick,
  startLevel,
  startEffort,
  lastChips,
  opensListed,
  t,
}: HeldEffortStateInput) {
  const previousProfile = !reported && effortAwaited ? harnessProfiles.get(chipHarness) : undefined;
  const heldModelId = shown ?? listedModel ?? predictedId;
  const heldOption =
    previousProfile && (!heldModelId || previousProfile.model === heldModelId)
      ? previousProfile.configOptions?.find(isEffortOption)
      : undefined;
  // One of the plan's included models carries its own levels (the offer's): no agent's catalog lists it, and the
  // agent's stand-in row would lend that agent's levels instead.
  const heldModel =
    !reported && effortAwaited
      ? ((includedShown?.efforts?.length
          ? { efforts: includedShown.efforts, defaultEffort: includedShown.defaultEffort }
          : undefined) ??
        catalogModel ??
        catalogRow(
          pickerCatalog?.harnesses.find((entry) => (entry.acpmuxHarness ?? entry.id) === chipHarness)?.models,
          heldModelId,
        ))
      : undefined;
  // Before a session, Claude Code's chats offer Ultracode on a model that runs Extra High (its harness's
  // kind, as the menu's other models list it).
  const heldUltracode = pickerEntries.some(
    (entry) =>
      entry.kind === CLAUDE_STDIO_KIND &&
      (entry.id === chipHarness || ("acpmuxHarness" in entry && entry.acpmuxHarness === chipHarness)),
  );
  const baseHeldLevels =
    !reported && effortAwaited
      ? reasoningChoices(heldOption?.options ?? (heldModel?.efforts ?? []).map((value) => ({ value })), heldModel, t)
      : [];
  const heldLevels =
    heldUltracode && baseHeldLevels.some((choice) => choice.id === "xhigh")
      ? [...baseHeldLevels, { id: ULTRACODE, name: t("effort.level.ultracode") }]
      : baseHeldLevels;
  // With nothing kept or answered yet (the launch's first page), the chip names the model's own
  // default level, what acpmux starts on when no setting names one (hub/start_defaults.rs); acpmux's
  // answer replaces it only if different (Lucas 2026-10-24).
  // A Cloud start's chip (Cloud or Auto picked) names only the level held for it (`startLevel`, which
  // the Cloud send carries): this Mac's start and last-shown levels never go to the machine
  // (model-picker-local-cloud-state).
  const cloudStartChip = (snapshot.startsOnCloud === true || snapshot.cloudPicker === true) && !summary?.sessionId;
  const heldValue =
    (heldPick && heldPick.harness === chipHarness ? heldPick.value : undefined) ??
    (startLevel && startLevel.harness === chipHarness ? startLevel.value : undefined) ??
    (cloudStartChip
      ? heldLevels.find((choice) => choice.id === heldModel?.defaultEffort)?.id
      : (startEffort ??
        heldLevels.find((choice) => choice.name === lastChips?.effort)?.id ??
        (opensListed ? undefined : heldOption?.currentValue) ??
        (snapshot.catalog.length === 0 && !opensListed
          ? heldLevels.find((choice) => choice.id === heldModel?.defaultEffort)?.id
          : undefined)));
  // The held chip steps down like the reported one: "Med" in a narrow row (composerRowFit.ts).
  const heldChoice = heldLevels.find((choice) => choice.id === heldValue);
  const heldShort = heldChoice && heldChoice.id !== "ultracode" ? shortLevel(heldChoice, t) : undefined;
  return { heldOption, heldLevels, cloudStartChip, heldValue, heldChoice, heldShort };
}

type PendingAccessStateInput = {
  snapshot: AcpmuxSnapshot;
  summary: AcpmuxSnapshot["summary"];
  chipHarness: string | undefined;
  chipFamily: string | undefined;
  chipCatalogEntry: AcpmuxSnapshot["catalog"][number] | undefined;
  asksStart: boolean;
  startAnswer: KeptStartMode | null | undefined;
  startsCloud: boolean;
  cloudAttached: boolean;
  cloudKnown: boolean;
  cloudFamily: string | undefined;
  cloudHarness: string | undefined;
  cloudSentPick: string | undefined;
  levelAnswer: KeptStartMode | null | undefined;
  modesAwaited: boolean;
  rememberedStartId: string | undefined;
  onThisMac: boolean;
  fresh: boolean;
  switching: boolean;
  opening: boolean;
  openingEntry: AcpmuxSnapshot["sessions"][number] | undefined;
  listedEntry: AcpmuxSnapshot["sessions"][number] | undefined;
  modeMenu: ReturnType<typeof harnessModeMenu>;
  modes: ModeChoice[];
  startsChat: boolean;
  holdsModePick: boolean;
  holdsStartMode: boolean;
  t: ReturnType<typeof useT>;
};

function resolvePendingAccessState({
  snapshot,
  summary,
  chipHarness,
  chipFamily,
  chipCatalogEntry,
  asksStart,
  startAnswer,
  startsCloud,
  cloudAttached,
  cloudKnown,
  cloudFamily,
  cloudHarness,
  cloudSentPick,
  levelAnswer,
  modesAwaited,
  rememberedStartId,
  onThisMac,
  fresh,
  switching,
  opening,
  openingEntry,
  listedEntry,
  modeMenu,
  modes,
  startsChat,
  holdsModePick,
  holdsStartMode,
  t,
}: PendingAccessStateInput) {
  // Before acpmux has answered for this harness (first New Tab), the chip names the harness's highest
  // permission level, which acpmux starts a chat in when none was chosen (hub/start_mode.rs).
  const highest =
    asksStart && startAnswer === undefined
      ? highestMode(summary?.family ?? snapshot.catalog.find((entry) => entry.id === chipHarness)?.family, chipHarness)
      : undefined;
  // The access chip holds its place from the first frame of a chat that has not reported its modes
  // (Leo 2026-10-23, the New Tab: "why is this thing still not showing on the very beginning ... It
  // keeps switching around"): with no mode to name (acpmux sets none, has not answered, or the
  // chat is another machine's) it is the inert "Mode" chip, which the session's own replaces in
  // place, so nothing in the row moves when the harness, its model or its modes arrive.
  // A new chat whose first send starts it on a Cloud machine (`startsOnCloud`) begins there at the
  // person's start level (cloudStartMode): full access by default, so Claude Code's Auto and the
  // Codex bridge's Full access; their asking mode (Claude's Manual, Codex's Ask) when new chats
  // ask. The chip names that mode from the first frame, as the model chip names its model, never the
  // bare word "Mode" (Leo 2026-11-10: "the "mode" is weird"). A mode the person picked for that start
  // (`cloudStartMode`, cloudModePick.ts) is what the machine starts it in (Leo 2026-11-10: "but
  // shouldnt the user be allowed to just go through with stuff?").
  const cloudAsking = startsCloud ? remoteStartMode(cloudFamily, cloudHarness) : undefined;
  const cloudDefault = startsCloud ? cloudStartMode(cloudFamily, cloudHarness, levelAnswer) : undefined;
  const cloudPick = cloudAsking && snapshot.cloudStartMode;
  const cloudStart = cloudPick
    ? {
        id: cloudPick,
        name:
          harnessFamilyMenu(cloudFamily, cloudHarness)?.rows.find((row) => row.id === cloudPick)?.name ??
          (cloudPick === cloudAsking.id ? cloudAsking.name : cloudPick),
      }
    : cloudDefault;
  const cloudPickable = cloudAsking ? cloudPickableModes(cloudFamily, cloudHarness) : undefined;
  const cloudDefaultMenu = cloudAsking && !cloudKnown ? harnessFamilyMenu(cloudFamily, cloudHarness) : undefined;
  // A harness whose chats report no permission modes (Pi: its ACP modes only copy thinking levels,
  // permissionModes.ts) holds no Mode chip place (Lawrence 2026-11-19: "pi should not have a "mode"").
  // acpmux's harness list says so (`reported`), else this pane's last session of it. A listed harness
  // nothing says has modes holds none either (e.g. Pi on a Mac that never ran it, before its probe
  // answers or after it failed). Something says so when chats or probe reported modes, the last
  // session here had some, its family has its own menu (Claude Code, Codex), or acpmux names its new
  // chat start mode. Before acpmux lists harnesses the place is held (#24517).
  const profileModes = harnessProfiles.get(chipHarness);
  const someModes =
    chipCatalogEntry?.reportsModes === true ||
    (profileModes?.modes?.availableModes.length ?? 0) > 0 ||
    harnessFamilyMenu(chipFamily, chipHarness) !== undefined ||
    !!startAnswer?.modeId;
  const modeless =
    modesAwaited &&
    ((profileModes?.modeless ?? chipCatalogEntry?.modeless) === true || (chipCatalogEntry !== undefined && !someModes));
  const reportedRows = chipCatalogEntry?.reportedModes ?? [];
  const ownStartRow =
    asksStart && startAnswer === null
      ? reportedRows.find((row) => row.id === chipCatalogEntry?.ownStartMode)
      : undefined;
  const ownStart: KeptStartMode | undefined = ownStartRow
    ? { modeId: ownStartRow.id, ...(ownStartRow.name ? { name: ownStartRow.name } : {}) }
    : undefined;
  const rememberedRow = rememberedStartId
    ? harnessModeRows(chipHarness, snapshot.catalog, harnessProfiles, [rememberedStartId]).listed.find(
        (row) => row.id === rememberedStartId,
      )
    : undefined;
  const rememberedStart: KeptStartMode | undefined =
    rememberedRow && asksStart && !startsCloud && onThisMac
      ? { modeId: rememberedRow.id, ...(rememberedRow.name ? { name: rememberedRow.name } : {}) }
      : undefined;
  const keptMode = loadChatMode(opening ? snapshot.sessionId : summary?.sessionId || undefined);
  const keptModeId =
    !fresh && !startsCloud && !switching && modesAwaited && keptMode && keptMode.harness === chipHarness
      ? keptMode.mode
      : undefined;
  const cloudFirstTurn = cloudAttached && (summary?.turnCount ?? 0) <= 1 && cloudKnown;
  const cloudSentId = cloudFirstTurn
    ? (cloudSentPick ?? cloudStartMode(cloudFamily, cloudHarness, levelAnswer)?.id)
    : undefined;
  const attachedId = keptModeId ?? cloudSentId;
  const attachedName = attachedId
    ? harnessFamilyMenu(chipFamily, chipHarness)?.rows.find((row) => row.id === attachedId)?.name
    : undefined;
  const attachedStart: KeptStartMode | undefined = attachedId
    ? { modeId: attachedId, ...(attachedName ? { name: attachedName } : {}) }
    : undefined;
  const reportedModeId = summary?.modes?.currentModeId;
  const modeToKeep = reportedModeId && !switching ? reportedModeId : keptModeId ? undefined : cloudSentId;
  const startMode: KeptStartMode | undefined =
    (cloudStart ? { modeId: cloudStart.id, name: cloudStart.name } : undefined) ??
    attachedStart ??
    (modeless
      ? undefined
      : (rememberedStart ??
        startAnswer ??
        (highest ? { modeId: highest.id, name: highest.name } : undefined) ??
        ownStart ??
        (modesAwaited ? MODE_PLACEHOLDER : undefined)));
  const pendingMenu =
    cloudDefaultMenu ??
    modeMenu ??
    harnessModeMenu(undefined, chipHarness, [
      ...(harnessProfiles.get(chipHarness)?.modes?.availableModes ?? reportedRows).map((choice) => choice.id),
      ...(startMode && !startMode.borrowed ? [startMode.modeId] : []),
    ]);
  // The chip names a likely mode, not bare "Mode" (Lucas 2026-10-24: "always show the bypass
  // permissions or whatever the mode is meant to be"): another folder's answer names it until this
  // folder's own replaces it in place. "Mode" stays when acpmux answers it sets none here, for another
  // machine's chat (peer, remote host), or when cmux doesn't know the harness's Cloud start mode.
  const shownStart: StartMode | undefined = startMode?.borrowed
    ? startMode.modeId
      ? startMode
      : undefined
    : startMode;
  const startModeName = shownStart
    ? // Full access has one cmux name, whatever the harness calls it (fullAccessLabel).
      (fullAccessLabel(shownStart.modeId, t) ??
      pendingMenu?.rows.find((row) => row.id === shownStart.modeId)?.name ??
      shownStart.name ??
      harnessProfiles.get(chipHarness)?.modes?.availableModes.find((choice) => choice.id === shownStart.modeId)?.name ??
      shownStart.modeId)
    : startMode
      ? t(PICKER_LABELS.mode)
      : undefined;
  const listedModeId =
    !fresh && !switching && modesAwaited ? (opening ? openingEntry : listedEntry)?.currentModeId : undefined;
  const listedModeMenu = listedModeId ? harnessFamilyMenu(chipFamily, chipHarness) : undefined;
  const listedMode =
    listedModeMenu?.rows.find((row) => row.id === listedModeId) ??
    (listedModeMenu && listedModeMenu.remoteStart.id === listedModeId
      ? remoteStartMode(chipFamily, chipHarness)
      : undefined);
  const pendingModeLabel = listedMode?.name ?? startModeName;
  const pendingModeId = listedMode?.id ?? shownStart?.modeId;
  const pendingModeIcon = (listedMode ? listedModeMenu : pendingMenu)?.rows.find(
    (row) => row.id === pendingModeId,
  )?.icon;
  const namedStart = startMode && !startMode.borrowed ? startMode : undefined;
  // Until the chat reports modes, the access chip is a live menu where a pick is held
  // (`holdsModePick`): rows from the harness's last mode catalog (else its family's menu), checked at
  // the start mode acpmux answered (never the last chat's mode), named as acpmux named it. With no
  // start mode it checks none and says "Mode", still a pick (Lucas 2026-10-24: a New Tab's "Mode"
  // chip had a chevron but no menu). A Plan start keeps the inert chip: Plan is never an access row.
  // OpenCode's Build/Plan option stays in Options. Only a live local chat can change its policy.
  const openCodeCurrent =
    !startsChat &&
    !switching &&
    !cloudAsking &&
    onThisMac &&
    summary?.sessionId &&
    summary.harness === "opencode" &&
    summary.openCodeAccess === true
      ? OPENCODE_ACCESS_ROWS.find((row) => openCodePolicy(row.id) === summary.enforcement?.policy)?.id
      : undefined;
  const accessModes = openCodeCurrent ? [...OPENCODE_ACCESS_ROWS] : cloudAsking ? [] : modes;
  let pendingAccessModes: ModeChoice[] = [];
  const facePick = startsChat && !summary?.sessionId && chipHarness !== undefined;
  if ((holdsModePick || holdsStartMode || facePick) && startMode && !(namedStart && isPlan(namedStart.modeId))) {
    const own = harnessModeRows(chipHarness, snapshot.catalog, harnessProfiles);
    const menu = pendingMenu ?? own.menu ?? harnessFamilyMenu(summary?.family, chipHarness);
    const rows: readonly { id: string; name?: string; description?: string }[] =
      !cloudDefaultMenu && own.reported.length > 0 ? own.reported : (menu?.rows ?? []);
    const known = shownModes(
      menu,
      rows
        .filter((choice) => !isPlan(choice.id) && (cloudPickable === undefined || cloudPickable.includes(choice.id)))
        .map((choice) => ({
          id: choice.id,
          name: (choice.id === namedStart?.modeId ? namedStart.name : undefined) || choice.name || choice.id,
          ...(choice.description ? { description: choice.description } : {}),
        })),
      namedStart?.modeId,
    );
    const missing = (id: string) => !known.some((choice) => choice.id === id);
    const asking: ModeChoice[] =
      cloudAsking && missing(cloudAsking.id) && cloudAsking.id !== namedStart?.modeId
        ? [{ id: cloudAsking.id, name: cloudAsking.name }]
        : [];
    if (!namedStart || !missing(namedStart.modeId)) {
      pendingAccessModes = [...asking, ...known];
    } else {
      const description = unrestricted(namedStart.modeId) ? t(PICKER_LABELS.fullAccessWarning) : undefined;
      pendingAccessModes = [
        { id: namedStart.modeId, name: startModeName ?? namedStart.modeId, description },
        ...asking,
        ...known,
      ];
    }
  }
  return {
    highest,
    cloudAsking,
    cloudPick,
    modeToKeep,
    startMode,
    pendingMenu,
    shownStart,
    startModeName,
    pendingModeLabel,
    pendingModeId,
    pendingModeIcon,
    openCodeCurrent,
    accessModes,
    pendingAccessModes,
  };
}

type ChipDisplayStateInput = {
  snapshot: AcpmuxSnapshot;
  summary: AcpmuxSnapshot["summary"];
  modelName: string | undefined;
  named: { id?: string; name: string | undefined };
  catalogModel: { name?: string; shortName?: string } | undefined;
  chipEntry: PickerCatalog["harnesses"][number] | undefined;
  chipHarness: string | undefined;
  chipFamily: string | undefined;
  v2Chip: ReturnType<typeof cloudV2PendingChip>;
  shown: string | undefined;
  predictedModel: string | undefined;
  ultracodeOn: boolean;
  ultracodeOffered: boolean;
  effort: NonNullable<AcpmuxSnapshot["summary"]>["configOptions"] extends readonly (infer O)[] | undefined
    ? O | undefined
    : undefined;
  efforts: Choice[];
  effortChoice: Choice | undefined;
  effortLabel: string | undefined;
  effortValue: string | undefined;
  heldLevels: Choice[];
  heldValue: string | undefined;
  heldChoice: Choice | undefined;
  heldShort: string | undefined;
  heldPick: { harness: string; value: string } | undefined;
  startLevel: { harness: string; value: string } | undefined;
  effortStart: { effortUnfit?: { model: string; effort: string } } | undefined;
  startEffort: string | undefined;
  pendingEffort: string | undefined;
  effortAwaited: boolean;
  awaiting: boolean;
  opensListed: boolean;
  cloudStartChip: boolean;
  profileDeclaresNoEffort: boolean;
  studio: boolean;
  held: ReturnType<typeof useHeldFork>;
  menuAccountRow: ReturnType<typeof useModelMenuAccountRow>;
  chatAccounts: ReturnType<typeof useChatAccounts>;
  onCloud: boolean;
  fastMode: ModelPickerProps["fastMode"];
  fastOffered: boolean;
  rememberedFastValue: string | undefined;
  showContextUsage: boolean;
  contextPercent: number | undefined;
  allEntries: ReturnType<typeof composerPickerEntries>;
  pickerCatalog: PickerCatalog | undefined;
  onNewTab: boolean;
  harness: string | undefined;
  cloudServed: CloudServed | undefined;
  harnessesListed: boolean;
  included: readonly IncludedOffer[];
  t: ReturnType<typeof useT>;
};

function resolveChipDisplayState({
  snapshot,
  summary,
  modelName,
  named,
  catalogModel,
  chipEntry,
  chipHarness,
  chipFamily,
  v2Chip,
  shown,
  predictedModel,
  ultracodeOn,
  ultracodeOffered,
  effort,
  efforts,
  effortChoice,
  effortLabel,
  effortValue,
  heldLevels,
  heldValue,
  heldChoice,
  heldShort,
  heldPick,
  startLevel,
  effortStart,
  startEffort,
  pendingEffort,
  effortAwaited,
  awaiting,
  opensListed,
  cloudStartChip,
  profileDeclaresNoEffort,
  studio,
  held,
  menuAccountRow,
  chatAccounts,
  onCloud,
  fastMode,
  fastOffered,
  rememberedFastValue,
  showContextUsage,
  contextPercent,
  allEntries,
  pickerCatalog,
  onNewTab,
  harness,
  cloudServed,
  harnessesListed,
  included,
  t,
}: ChipDisplayStateInput) {
  const modelShort = modelName
    ? shortModelName(
        modelName,
        (catalogModel?.name === modelName ? catalogModel?.shortName : undefined) ??
          chipEntry?.models.find((choice) => choice.name === modelName)?.shortName,
        chipEntry?.name ?? snapshot.catalog.find((entry) => entry.id === chipHarness)?.name,
      )
    : undefined;
  const modelShown = modelShort ?? modelName;
  const familyShown = modelFamily(modelShown ?? "");
  const modelChip = modelName
    ? {
        ...(modelShort ? { short: modelShort } : {}),
        ...(familyShown ? { family: familyShown } : {}),
        title: modelName,
      }
    : undefined;
  const effortShort = ultracodeOn
    ? undefined
    : effortChoice
      ? shortLevel(effortChoice, t)
      : effortLabel && shortLevelName(effortLabel, t);
  const quickEffortKind: "reported" | "held" | undefined =
    effort && efforts.length > 1
      ? "reported"
      : heldLevels.length > 1 && chipHarness && !profileDeclaresNoEffort
        ? "held"
        : undefined;
  const quickEffortLevels =
    quickEffortKind === "reported"
      ? ultracodeOffered
        ? [...efforts, { id: "ultracode", name: t("effort.level.ultracode") }]
        : efforts
      : quickEffortKind === "held"
        ? heldLevels
        : undefined;
  const quickEffortCurrent =
    quickEffortKind === "reported"
      ? ultracodeOn
        ? "ultracode"
        : effortValue
      : quickEffortKind === "held"
        ? heldValue
        : undefined;
  const quickAccountFamily =
    chipFamily ??
    chipEntry?.family ??
    snapshot.catalog.find((entry) => entry.id === chipHarness)?.family ??
    (chipHarness ? agentKey(chipHarness) : undefined);
  const quickAccount: QuickMenuExtras["account"] = canShowQuickAccount({
    menuAccountRow,
    chatAccounts,
    origin: snapshot.origin,
    onCloud,
    summary,
  })
    ? {
        ...(summary?.sessionId ? { sessionId: summary.sessionId } : {}),
        ...(quickAccountFamily ? { family: quickAccountFamily } : {}),
        accounts: chatAccounts!,
      }
    : undefined;
  const quickFast: QuickMenuExtras["fast"] =
    fastMode && fastOffered
      ? {
          checked: fastModeIsOn(fastMode),
          onChange: (on) =>
            fastMode.onPick(on ? nextFastModeValue(fastMode, rememberedFastValue, fastMode.values) : fastMode.offValue),
        }
      : undefined;
  const hasStudioEffort = studio && !held && quickEffortLevels !== undefined;
  // The person's level (Settings row, else saved pick) that the starting model does not offer (acpmux
  // `start.effortUnfit`, hub/start_defaults.rs): the chip keeps naming it, marked, its title naming
  // the level the chat starts on, until they pick or the chat reports (Leo 2026-11-28: "Never silently
  // change the model when reasoning effort is unsupported; show the incompatibility and keep the
  // human's choice."). Cloud's chip names Cloud's level, never this Mac's.
  const startUnfit =
    awaiting && !opensListed && !effortLabel && !cloudStartChip && !hasStudioEffort
      ? effortStart?.effortUnfit
      : undefined;
  const unfitShown =
    startUnfit &&
    named.id === startUnfit.model &&
    !(heldPick && heldPick.harness === chipHarness) &&
    !(startLevel && startLevel.harness === chipHarness)
      ? startUnfit
      : undefined;
  const unfitKey = unfitShown ? LEVEL_KEYS[unfitShown.effort] : undefined;
  const unfitName = unfitShown ? (unfitKey ? t(unfitKey) : unfitShown.effort) : undefined;
  const unfitShortKey = unfitShown ? SHORT_LEVEL_KEYS[unfitShown.effort] : undefined;
  const unfitNote =
    unfitShown && unfitName
      ? t("effort.unfit", {
          model: modelName ?? unfitShown.model,
          level: unfitName,
          start: heldChoice?.name ?? pendingEffort ?? startEffort ?? "",
        })
      : undefined;
  const quickDetail = hasStudioEffort
    ? undefined
    : (unfitName ?? effortLabel ?? (effortAwaited ? (heldChoice?.name ?? pendingEffort) : undefined));
  const quickShort = hasStudioEffort
    ? undefined
    : unfitName
      ? unfitShortKey
        ? t(unfitShortKey)
        : undefined
      : effortLabel
        ? effortShort
        : effortAwaited
          ? heldShort
          : undefined;
  const usageNote =
    showContextUsage && contextPercent !== undefined
      ? t(PICKER_LABELS.context, { percent: contextPercent })
      : undefined;
  const heldEntry = held ? allEntries.find((entry) => entry.id === held.harness) : undefined;
  const heldCatalog = held
    ? pickerCatalog?.harnesses.find((entry) => (entry.acpmuxHarness ?? entry.id) === held.harness)
    : undefined;
  const heldRow = held?.model ? catalogRow(heldCatalog?.models, held.model) : undefined;
  const heldListed = held?.model ? heldEntry?.models.find((choice) => choice.id === held.model) : undefined;
  const heldName = held
    ? held.model
      ? (heldRow?.name ?? heldListed?.name ?? modelIdName(held.model, t))
      : (held.name ?? heldEntry?.name ?? held.harness)
    : undefined;
  const heldEffort = held?.effort ?? (held?.model ? heldRow?.defaultEffort : undefined);
  const heldEffortKey = heldEffort ? LEVEL_KEYS[heldEffort] : undefined;
  const heldDetail = heldEffortKey ? t(heldEffortKey) : undefined;
  const pickerForkHeld = held
    ? {
        harness: held.harness,
        ...(held.model ? { model: held.model } : {}),
        ...(held.effort ? { effort: held.effort } : {}),
        ...(held.fast ? { fast: true } : {}),
        name: held.name ?? heldEntry?.name ?? heldCatalog?.name ?? held.harness,
      }
    : undefined;
  const chipMark = isCloudV2Chat(chipHarness ? { harness: chipHarness } : {})
    ? (v2Chip?.mark ?? cloudV2Agent(shown))
    : chipHarness;
  const chipFace = held
    ? faceFor(held.model, heldName ?? held.harness, held.harness, heldDetail ? { detail: heldDetail } : {})
    : faceFor(named.id, modelName ?? t(PICKER_LABELS.model), chipMark, {
        ...(quickDetail ? { detail: quickDetail } : {}),
        ...(quickShort ? { detailShort: quickShort } : {}),
        ...(unfitNote ? { detailUnfit: unfitNote } : {}),
      });
  const unpickedNewTab = onNewTab && !harness && listedNoDefault(snapshot.catalog);
  const picksModel =
    !!cloudServed ||
    (!unpickedNewTab &&
      (snapshot.catalog.length > 0 ||
        Boolean(harness) ||
        Boolean(pickerCatalog?.harnesses.length && !harnessesListed)));
  const pickerHarness = includedEntryOf(included, harness, shown ?? predictedModel) ?? harness;
  return {
    modelChip,
    effortShort,
    quickEffortKind,
    quickEffortLevels,
    quickEffortCurrent,
    quickAccount,
    quickFast,
    hasStudioEffort,
    quickDetail,
    quickShort,
    usageNote,
    heldName,
    heldDetail,
    chipFace,
    picksModel,
    pickerHarness,
    pickerForkHeld,
  };
}

type ComposerPickersChipsProps = {
  t: ReturnType<typeof useT>;
  snapshot: AcpmuxSnapshot;
  summary: AcpmuxSnapshot["summary"];
  claudeConnect: ReturnType<typeof useClaudeConnectFlow>;
  picksModel: boolean;
  pickerEntries: ModelPickerProps["catalog"];
  searchWords: ModelPickerProps["searchWords"];
  pickerHarness: string | undefined;
  shown: string | undefined;
  predictedModel: string | undefined;
  held: ReturnType<typeof useHeldFork>;
  heldName: string | undefined;
  heldDetail: string | undefined;
  modelName: string | undefined;
  chipFace: ModelPickerProps["face"];
  signIn: SignIn | undefined;
  modelChip: ModelPickerProps["chip"];
  setup: HarnessSetup | undefined;
  setupStrip: { strip: QuickSetup; chip: string } | undefined;
  setupStrips: Record<string, QuickSetup> | undefined;
  efforts: Choice[];
  currentEffort: string | undefined;
  recents: ModelPickerProps["recents"];
  onLand: (pickedModel: string) => void;
  onEffort: (value: string) => void;
  pickIncludedHarness: ModelPickerProps["onHarness"];
  pickerFork: ModelPickerProps["fork"];
  profiles: ModelPickerProps["profiles"];
  pickIncludedCombo: (picked: ModelCombo) => void;
  hintIncludedHarness: ModelPickerProps["onHarnessHint"];
  onHarnessEnable: Props["onHarnessEnable"];
  addAgent: Props["onAddAgent"];
  onCloud: boolean;
  setUpPick: (pick: SetupRequest) => void;
  forks: boolean;
  fastMode: ModelPickerProps["fastMode"];
  fastOffered: boolean;
  switching: boolean;
  rememberedFastValue: string | undefined;
  catalogRefresh: CatalogRefreshState | undefined;
  usageNote: string | undefined;
  quick: QuickMenuExtras;
  reasoningMenu: ModelPickerProps["reasoningMenu"];
  hasStudioEffort: boolean;
  quickDetail: string | undefined;
  quickShort: string | undefined;
  harnessesListed: boolean;
  onAddAgent: Props["onAddAgent"];
  quickEffortLevels: Choice[] | undefined;
  quickEffortCurrent: string | undefined;
  onPickQuickEffort: (value: string) => void;
  effortDefaulted: boolean;
  effortShort: string | undefined;
  reasoningSlider: boolean;
  reasoningSliderStyle: ReturnType<typeof useComposerSettings>["reasoningSliderStyle"];
  forkTarget: string | undefined;
  forkAccess: ReturnType<typeof harnessAccess>;
  sessionId: string | undefined;
  fullAccessManaged: boolean;
  pickForkMode: (modeId: string) => void;
  accessModes: ModeChoice[];
  pendingModeLabel: string | undefined;
  pendingModeId: string | undefined;
  pendingModeIcon: ModeIconName | undefined;
  pendingAccessModes: ModeChoice[];
  openCodeCurrent: string | undefined;
  cloudAsking: ReturnType<typeof remoteStartMode>;
  planFace: ModeChoice | undefined;
  mode: ModeChoice | undefined;
  modeMissing: boolean;
  shownStart: StartMode | undefined;
  chipHarness: string | undefined;
  onMode: Props["onMode"];
  pendingMenu: ReturnType<typeof harnessModeMenu>;
  showPlan: boolean;
  plan: ModeChoice | undefined;
  planning: boolean;
  nextLastModeValue: string | undefined;
  modes: ModeChoice[];
  opening: boolean;
  extraOptions: ReturnType<typeof extraConfigOptions>;
  sendOption: Props["onEffort"];
};

function ComposerPickersChips({
  t,
  snapshot,
  summary,
  claudeConnect,
  picksModel,
  pickerEntries,
  searchWords,
  pickerHarness,
  shown,
  predictedModel,
  held,
  heldName,
  heldDetail,
  modelName,
  chipFace,
  signIn,
  modelChip,
  setup,
  setupStrip,
  setupStrips,
  efforts,
  currentEffort,
  recents,
  onLand,
  onEffort,
  pickIncludedHarness,
  pickerFork,
  profiles,
  pickIncludedCombo,
  hintIncludedHarness,
  onHarnessEnable,
  addAgent,
  onCloud,
  setUpPick,
  forks,
  fastMode,
  fastOffered,
  switching,
  rememberedFastValue,
  catalogRefresh,
  usageNote,
  quick,
  reasoningMenu,
  hasStudioEffort,
  quickDetail,
  quickShort,
  harnessesListed,
  onAddAgent,
  quickEffortLevels,
  quickEffortCurrent,
  onPickQuickEffort,
  effortDefaulted,
  effortShort,
  reasoningSlider,
  reasoningSliderStyle,
  forkTarget,
  forkAccess,
  sessionId,
  fullAccessManaged,
  pickForkMode,
  accessModes,
  pendingModeLabel,
  pendingModeId,
  pendingModeIcon,
  pendingAccessModes,
  openCodeCurrent,
  cloudAsking,
  planFace,
  mode,
  modeMissing,
  shownStart,
  chipHarness,
  onMode,
  pendingMenu,
  showPlan,
  plan,
  planning,
  nextLastModeValue,
  modes,
  opening,
  extraOptions,
  sendOption,
}: ComposerPickersChipsProps) {
  return (
    <div className="acpmux-chips">
      {claudeConnect.card}
      {picksModel ? (
        <LazyModelPicker
          catalog={pickerEntries}
          {...(searchWords ? { searchWords } : {})}
          harness={pickerHarness}
          model={shown}
          {...(predictedModel ? { predictedModel } : {})}
          label={heldName ?? modelName ?? t(PICKER_LABELS.model)}
          face={chipFace}
          sessionAuth={signIn?.sessionAuth}
          onSessionLogin={signIn?.loginSession}
          onSessionAuthRefresh={signIn?.recheckSession}
          {...(modelChip && !held ? { chip: modelChip } : {})}
          switching={
            setup && setupStrip
              ? { harness: setup.pick.harness, name: setupStrip.chip }
              : snapshot.switching?.phase === "failed"
                ? undefined
                : snapshot.switching
          }
          {...(setupStrips ? { setups: setupStrips } : {})}
          efforts={efforts}
          effort={currentEffort}
          recents={recents}
          onLand={onLand}
          onEffort={onEffort}
          onHarness={pickIncludedHarness}
          {...(pickerFork ? { fork: pickerFork } : {})}
          {...(profiles ? { profiles } : {})}
          onCombo={pickIncludedCombo}
          onHarnessHint={hintIncludedHarness}
          onHarnessEnable={onHarnessEnable}
          onAddAgent={addAgent}
          {...(onCloud ? { addAgentLabel: t("composer.cloudSetUpMore") } : {})}
          onSetUpPick={setUpPick}
          harnessFixed={forks}
          {...(signIn
            ? {
                signedOut: pickableSignedOut(signIn.signedOut, summary, signIn.activeFamilyRoutes, pickerEntries),
                onLogIn: signIn.logIn,
              }
            : {})}
          {...(claudeConnect.row ? { claudeConnect: claudeConnect.row } : {})}
          {...(fastMode && (!reasoningMenu || (fastOffered && !held && !switching))
            ? { fastMode: { ...fastMode, lastOnValue: fastMode.lastOnValue ?? rememberedFastValue } }
            : {})}
          catalogRefresh={catalogRefresh}
          harnessNotes={
            snapshot.switching?.phase === "failed"
              ? { [snapshot.switching.harness]: t("switch.failedShort") }
              : undefined
          }
          usage={usageNote}
          quick={
            reasoningMenu && (held || switching || (reasoningMenu === "separate" && hasStudioEffort))
              ? { ...quick, effort: undefined }
              : quick
          }
          reasoningMenu={reasoningMenu}
          {...(held
            ? heldDetail
              ? { detail: heldDetail }
              : {}
            : {
                ...(quickDetail ? { detail: quickDetail } : {}),
                ...(quickShort && quickShort !== quickDetail ? { detailShort: quickShort } : {}),
              })}
        />
      ) : (
        // No harness installed (Leo 2026-10-14): the chip itself adds one, a plain model-chip-styled button
        // with no menu or chevron. Before acpmux answers, nothing shows.
        harnessesListed &&
        onAddAgent && (
          <span className="acpmux-picker acpmux-model" data-chip-icon="off">
            <button type="button" className="acpmux-picker-button acpmux-add-harness" onClick={onAddAgent}>
              <span className="acpmux-model-name">{t("composer.addHarness")}</span>
            </button>
          </span>
        )
      )}
      {hasStudioEffort && quickEffortLevels && (
        <EffortPicker
          label={t(PICKER_LABELS.effort)}
          efforts={quickEffortLevels}
          {...(quickEffortCurrent ? { current: quickEffortCurrent } : {})}
          onPick={onPickQuickEffort}
          defaulted={effortDefaulted}
          chevron={<ChevronIcon />}
          {...(effortShort ? { short: effortShort } : {})}
          {...(reasoningSlider ? { slider: true, sliderStyle: reasoningSliderStyle } : {})}
        />
      )}
      {forkTarget ? (
        forkAccess && (
          <AccessMenu
            label={t(PICKER_LABELS.mode)}
            modes={forkAccess.modes}
            current={forkAccess.current}
            scope={`${sessionId ?? ""}\u0000${forkTarget}`}
            warning={t(PICKER_LABELS.fullAccessWarning)}
            managed={fullAccessManaged}
            managedReason={t(PICKER_LABELS.fullAccessManaged)}
            help={t(PICKER_LABELS.modeHelp)}
            refusedReason={t(PICKER_LABELS.modeRefused)}
            onMode={pickForkMode}
            {...(forkAccess.menu
              ? { heading: t(forkAccess.menu.heading ?? PICKER_LABELS.mode), numbered: forkAccess.menu.numbered }
              : {})}
          />
        )
      ) : (
        <>
          {picksModel && accessModes.length === 0 && pendingModeLabel && pendingAccessModes.length === 0 && (
            <PendingMode label={pendingModeLabel} modeId={pendingModeId} icon={pendingModeIcon} />
          )}
          {(accessModes.length > 0 || pendingAccessModes.length > 0) && (
            <AccessMenu
              label={t(PICKER_LABELS.mode)}
              modes={accessModes.length > 0 ? accessModes : pendingAccessModes}
              current={
                openCodeCurrent ??
                (cloudAsking ? undefined : planFace ? planFace.id : mode?.id) ??
                (pendingAccessModes.length > 0 || modeMissing ? shownStart?.modeId : undefined)
              }
              {...(planFace && !cloudAsking ? { offMenu: planFace } : {})}
              scope={`${summary?.sessionId ?? ""}\u0000${chipHarness ?? ""}`}
              warning={t(PICKER_LABELS.fullAccessWarning)}
              managed={fullAccessManaged}
              managedReason={t(PICKER_LABELS.fullAccessManaged)}
              help={t(PICKER_LABELS.modeHelp)}
              refusedReason={t(PICKER_LABELS.modeRefused)}
              approvesAll={summary?.enforcement?.policy === "approve-all"}
              onMode={(modeId) => onMode(modeId, chipHarness)}
              {...(openCodeCurrent
                ? { numbered: false }
                : pendingMenu
                  ? { heading: t(pendingMenu.heading ?? PICKER_LABELS.mode), numbered: pendingMenu.numbered }
                  : {})}
            />
          )}
        </>
      )}
      {!forkTarget && showPlan && plan && (
        <ContextMenu
          className="acpmux-plan-menu"
          items={[
            {
              id: "plan",
              label: t(PICKER_LABELS.plan),
              disabled: planning,
              onSelect: () => void settle(() => onMode(plan.id)),
            },
            {
              id: "build",
              label: t(PICKER_LABELS.build),
              disabled: !planning,
              onSelect: () => void settle(() => onMode(nextLastModeValue ?? modes[0]?.id ?? plan.id)),
            },
          ]}
        >
          <PlanToggle
            planning={planning}
            label={planning ? t(PICKER_LABELS.plan) : t(PICKER_LABELS.build)}
            onToggle={() => onMode(planning ? (nextLastModeValue ?? modes[0]?.id ?? plan.id) : plan.id)}
          />
        </ContextMenu>
      )}
      <AgentOptionsMenu
        options={opening || snapshot.switching?.phase === "starting" ? [] : extraOptions}
        managed={fullAccessManaged}
        managedReason={t(PICKER_LABELS.fullAccessManaged)}
        onPick={(configId, value) => sendOption(configId, value)}
      />
    </div>
  );
}

/// No start mode to name: the access chip holds its place as "Mode".
const MODE_PLACEHOLDER: KeptStartMode = { modeId: "", borrowed: true };

/// The mode a chat starts in before it reports modes: the access chip's inert face (AccessMenu),
/// replaced in place by the session's own. `modeId` comes from storage: only a string names a mode.
/// The one cmux name for a full-access mode id (Claude Code's Bypass permissions, Codex's Full access), else nothing.
function fullAccessLabel(modeId: unknown, t: ReturnType<typeof useT>): string | undefined {
  return typeof modeId === "string" && unrestricted(modeId) ? t(PICKER_LABELS.fullAccess) : undefined;
}

/// A full-access row's subtitle: the harness's own name for the mode when it differs from cmux's, then what it does.
export function fullAccessDetail(ownName: string, cmuxName: string, detail: string): string {
  return ownName && ownName !== cmuxName ? `${ownName} · ${detail}` : detail;
}

function PendingMode({ label, modeId, icon }: { label: string; modeId?: unknown; icon?: ModeIconName }) {
  const warning = typeof modeId === "string" && unrestricted(modeId) ? " acpmux-unrestricted" : "";
  return (
    <span className={`acpmux-mode acpmux-access acpmux-chip-pending${warning}`} aria-hidden="true">
      <span className="acpmux-picker-button acpmux-access-trigger">
        <ModeIcon modeId={modeId} icon={icon} />
        <span className="acpmux-mode-text" data-fit-part="access" data-fit-forms="full">
          {label}
        </span>
        <AccessChevronIcon />
      </span>
    </span>
  );
}

/** The permission control stays quiet in the footer: the mode's shield names the control and the
 * menu carries the mode title and one-line explanation, each row with its own shield. The menu
 * lists the modes alone: granted folder trust and chat allowance are revoked from the chat menu's
 * Revoke Granted Access (header/grantsMenu.ts) and Session Info's Environment, not here (Leo,
 * 2026-10-29). Base UI owns focus, typeahead and Escape. */
/// Runs a mode pick; resolves false when the agent refused it (a rejected promise or a throw).
function settle(run: () => void | Promise<unknown>): Promise<boolean> {
  try {
    return Promise.resolve(run()).then(
      () => true,
      () => false,
    );
  } catch {
    return Promise.resolve(false);
  }
}

export function AccessMenu({
  label,
  modes,
  current,
  scope,
  warning,
  managed,
  managedReason,
  help,
  refusedReason,
  approvesAll = false,
  onMode,
  heading,
  numbered = true,
  offMenu,
}: {
  label: string;
  modes: ModeChoice[];
  current?: string;
  /// A mode the chat can run but the menu doesn't list (Plan, toggled by the + menu): the chip names
  /// it while `current` is its id; every listed mode is a pick that leaves it.
  offMenu?: ModeChoice;
  /// Whose modes the menu lists: the chat and the harness they belong to. A pick drawn ahead of its
  /// answer, and the modes refused, hold only there, so another harness's never shows (harnessAccess.ts).
  scope: string;
  warning: string;
  /// Full access is managed off for this chat (`useFullAccessManaged`, this Mac's chats only).
  managed: boolean;
  managedReason: string;
  help: string;
  refusedReason: string;
  /// acpmux's policy answers every permission prompt (approve-all, `enforcement`), so the chat acts
  /// without asking whatever its harness mode (cmux#27847).
  approvesAll?: boolean;
  onMode(modeId: string): void | Promise<unknown>;
  /// The harness menu's mode supplies the icon layout; its heading is not drawn.
  heading?: string;
  /// Rows show number keys, as Claude Code's mode menu does (keys pick either way).
  numbered?: boolean;
}) {
  const t = useT();
  // On New Tab the menu opens down, with no key hints (newTabComposer.ts).
  const newTab = useContext(OnNewTab);
  const [open, setOpen] = useState(false);
  // Right-click and automation open it by label (pickerOpeners.ts).
  const parked = useContext(ChatViewParked);
  useEffect(() => (parked ? undefined : registerPicker(label, () => setOpen(true))), [label, parked]);
  const modeShortcut = useShortcut(SHORTCUT_ACTIONS.composerSwitchMode);
  // A pick draws at once until the session reports a mode: the picked one, or once the agent answered,
  // any other than the one the pick left (the agent mapped the pick to its own mode, or another window
  // changed it). Keeping the pick until the session reported exactly its id named a mode never run.
  const [optimistic, setOptimistic] = useState<{
    scope: string;
    modeId: string;
    from?: string;
    answered?: boolean;
  }>();
  const optimisticSettled =
    optimistic !== undefined &&
    (optimistic.scope !== scope ||
      optimistic.modeId === current ||
      (optimistic.answered === true && current !== optimistic.from));
  if (optimisticSettled) {
    setOptimistic(undefined);
  }
  const optimisticMode = optimistic && !optimisticSettled ? optimistic.modeId : undefined;
  // Modes the agent refused this session (e.g. a managed Mac's Claude Code settings disabling bypass):
  // the chip returns to the mode in force and their rows are disabled.
  const [refused, setRefused] = useState<{ scope?: string; ids: readonly string[] }>({ ids: [] });
  const refusedIds = refused.scope === scope ? refused.ids : [];
  // A set, so a row's check isn't a scan of the refused list.
  const refusedSet = new Set(refusedIds);
  // MDM or team policy keeps full access off (#23322, `managed`): its rows are disabled and say so.
  const blocked = (id: string) => refusedSet.has(id) || (managed && unrestricted(id));
  // A chat that hasn't reported its mode (acpmux hasn't started it) names none, and every mode,
  // the first included, is a pick.
  const value = optimisticMode ?? current ?? "";
  const valueIndex = modes.findIndex((choice) => choice.id === value);
  const reportedMode: ModeChoice | undefined = modes[valueIndex] ?? (offMenu?.id === value ? offMenu : undefined);
  // A harness mode that asks, under an approve-all policy, acts without asking: the chip says full
  // access, not Manual (cmux#27847). The menu still marks the harness's own mode, which a pick
  // changes. Plan stops edits in the harness itself, so it keeps its name.
  const answeredForYou = approvesAll && reportedMode !== undefined && !unrestricted(value) && !isPlan(value);
  // Full access reads "Full access" for every harness (Claude Code's Bypass permissions, Codex's Full
  // access): the row keeps the harness's own name in its subtitle (`fullAccessDetail`).
  const fullAccessName = t(PICKER_LABELS.fullAccess);
  const shownName = (choice: ModeChoice) => (unrestricted(choice.id) ? fullAccessName : choice.name);
  const currentMode: ModeChoice | undefined = answeredForYou
    ? { id: value, name: t(PICKER_LABELS.approvesAll), icon: "shield-alert" }
    : reportedMode && { ...reportedMode, name: shownName(reportedMode) };
  const fullAccess = answeredForYou || unrestricted(value);
  // The row's fit counts the room of the longest name a pick can show (`.acpmux-mode-room`,
  // composerRowFit.ts), so picking another mode never changes the row's forms: the model chip stays
  // where it is (Leo, cmux#53226: "the model picker doesn't move around and stuff when i select
  // cloud, change modes and stuff"; a wider mode at 400 px took the row's room, and the row's fit
  // shortened the model's level to "Med" to make it). The chip itself hugs its label, its chevron
  // right after it: the label no longer holds that room as blank space ("Auto      ⌄", cmux#68790).
  const widest = [...modes.map(shownName), offMenu?.name, currentMode?.name].reduce<string>(
    (longest, name) => (name && name.length > longest.length ? name : longest),
    "",
  );
  const pick = (next: string) => {
    if (blocked(next)) return;
    const pick = { scope, modeId: next, from: current };
    setOptimistic(pick);
    setOpen(false);
    void settle(() => onMode(next)).then((applied) => {
      if (applied) {
        setOptimistic((pending) => (pending === pick ? { ...pick, answered: true } : pending));
        return;
      }
      setOptimistic((pending) => (pending?.modeId === next ? undefined : pending));
      setRefused((old) => ({
        scope,
        ids: [...(old.scope === scope ? old.ids : []), next],
      }));
    });
  };
  const tooltip = answeredForYou
    ? `${label}: ${currentMode?.name ?? label}\n${t(PICKER_LABELS.approvesAllDetail, { mode: reportedMode.name })}\n${help}`
    : `${label}: ${currentMode?.name ?? label}\n${help}`;
  // A numbered menu (Claude Code's) draws no icon column; the button keeps the mode's symbol.
  const iconless = numbered && heading !== undefined;
  // Past MENU_WINDOW_AT modes only rows near the viewport draw (menuWindow.ts).
  const menu = useMenuWindow(
    open,
    [modes.length],
    (row) => modes[row]?.name ?? "",
    valueIndex >= 0 ? valueIndex : undefined,
  );
  const badge = t(RECOMMENDED_BADGE);
  const modeRow = (choice: ModeChoice, index: number, size?: number) => (
    <AccessModeRow
      key={choice.id}
      id={choice.id}
      name={shownName(choice)}
      icon={choice.icon}
      badge={choice.recommended ? badge : undefined}
      detail={
        managed && unrestricted(choice.id)
          ? // Managed off outranks an earlier refusal.
            managedReason
          : refusedSet.has(choice.id)
            ? refusedReason
            : unrestricted(choice.id)
              ? fullAccessDetail(choice.name, fullAccessName, choice.description ?? warning)
              : choice.description || undefined
      }
      disabled={blocked(choice.id)}
      shortcut={numbered && !newTab && index < 9 ? String(index + 1) : undefined}
      iconless={iconless}
      {...(size === undefined ? {} : { place: index + 1, size })}
    />
  );
  // Every other mode refused: plain label, never a dead menu.
  if (
    refusedIds.length > 0 &&
    // A full-access row managed off, even the current one, keeps the menu, disabled with its reason (reviews 37, 48).
    modes.every((choice) => !(managed && unrestricted(choice.id)) && (choice.id === value || refusedSet.has(choice.id)))
  ) {
    return (
      <span
        className={`acpmux-mode acpmux-access acpmux-access-fixed${fullAccess ? " acpmux-unrestricted" : ""}`}
        data-fit-title={currentMode?.name ?? label}
        data-fit-title-unit="access"
        /* tooltip-allow: shield-only chip; the tooltip says what it is and why it is fixed */
        title={`${tooltip}\n${refusedReason}`}
      >
        <ModeIcon modeId={value} icon={currentMode?.icon} />
        <span className="acpmux-mode-text" data-fit-part="access" data-fit-forms="full">
          {currentMode?.name ?? label}
        </span>
      </span>
    );
  }
  return (
    <span
      className={`acpmux-mode acpmux-access${fullAccess ? " acpmux-unrestricted" : ""}`}
      // A narrow row shows the glyph alone; the mode's name goes in a tooltip (composerRowFit.ts).
      data-fit-title={currentMode?.name ?? label}
      data-fit-title-unit="access"
    >
      <Menu open={open} onOpenChange={setOpen}>
        <MenuButton
          className="acpmux-picker-button acpmux-access-trigger"
          label={label}
          /* tooltip-allow: shield-only chip; the tooltip names the mode and the control */
          {...tooltipProps(tooltip, modeShortcut)}
          aria-haspopup="menu"
        >
          <ModeIcon modeId={value} icon={currentMode?.icon} />
          <span className="acpmux-mode-text" data-fit-part="access" data-fit-forms="full">
            {currentMode?.name ?? label}
            {/* The longest name, unseen and out of the row: the row's fit counts its room, the chip hugs its label. */}
            <span className="acpmux-mode-room" data-label={widest} aria-hidden="true" />
          </span>
          <AccessChevronIcon />
        </MenuButton>
        <MenuPopup
          side={newTab ? "bottom" : "top"}
          align="start"
          className="acpmux-access-menu"
          // ui-allow: 1-9 pick the mode in that place while the menu is open, as in Claude's.
          onKeyDown={(event) => {
            if (event.defaultPrevented || event.nativeEvent.isComposing || event.keyCode === 229) return;
            if (event.metaKey || event.ctrlKey || event.altKey || !/^[1-9]$/.test(event.key)) {
              menu?.keyDown(event);
              return;
            }
            const choice = modes[Number(event.key) - 1];
            if (!choice) return;
            event.preventDefault();
            if (choice.id === value) setOpen(false);
            else pick(choice.id);
          }}
        >
          {modes.length > 0 && (
            <MenuRadioGroup value={value} onValueChange={pick}>
              {menu ? (
                <MenuWindowRows
                  menu={menu}
                  section={0}
                  start={0}
                  count={modes.length}
                  estimate={ACCESS_ROW_ESTIMATE}
                  {...(valueIndex >= 0 ? { opensAt: valueIndex } : {})}
                  row={(index) => modeRow(modes[index]!, index, modes.length)}
                />
              ) : (
                modes.map((choice, index) => modeRow(choice, index))
              )}
            </MenuRadioGroup>
          )}
        </MenuPopup>
      </Menu>
    </span>
  );
}

/// A mode row's height before measuring.
const ACCESS_ROW_ESTIMATE = 36;

/// One mode row; props are values, so it redraws only when its own mode changes.
const AccessModeRow = memo(function AccessModeRow({
  id,
  name,
  icon,
  badge,
  detail,
  disabled,
  shortcut,
  iconless,
  place,
  size,
}: {
  id: string;
  name: string;
  icon?: ModeIconName;
  /// Claude Code's Recommended badge.
  badge?: string;
  /// The line under the name: the disabled reason or the description.
  detail?: string;
  disabled: boolean;
  shortcut?: string;
  iconless: boolean;
  /** In a windowed menu: the row's place among all modes, and their count. */
  place?: number;
  size?: number;
}) {
  return (
    <MenuRadioItem
      value={id}
      disabled={disabled}
      shortcut={shortcut}
      className={`acpmux-access-item${unrestricted(id) ? " acpmux-unrestricted" : ""}${iconless ? " acpmux-access-item-iconless" : ""}`}
      {...(place === undefined ? {} : { "aria-posinset": place, "aria-setsize": size })}
    >
      {!iconless && (
        <span className="acpmux-access-item-icon" aria-hidden="true">
          <ModeIcon modeId={id} icon={icon} />
        </span>
      )}
      <span className="acpmux-menu-text">
        {badge !== undefined ? (
          // The name and Claude Code's Recommended badge on one line.
          <span className="acpmux-access-title">
            <span className="acpmux-menu-label">{name}</span>
            <span className="acpmux-menu-badge">{badge}</span>
          </span>
        ) : (
          <span className="acpmux-menu-label">{name}</span>
        )}
        {detail !== undefined && <span className="acpmux-menu-description">{detail}</span>}
      </span>
    </MenuRadioItem>
  );
});

/// What the keyboard tabs to, for leaving the context card forward.
const TABBABLE =
  'a[href],button:not(:disabled),input:not(:disabled),select:not(:disabled),textarea:not(:disabled),[tabindex]:not([tabindex="-1"])';

/// The ring's looks (experiment `context-ring-look`), in its 14-unit viewBox.
const CONTEXT_RING_LOOKS: Record<
  "track" | "arc" | "percent" | "fill-quiet",
  { radius: number; width: number; trackOpacity: number; usedStroke: string; usedOpacity: number; roundEnds: boolean }
> = {
  // Shipped: remaining share at half the used arc's ink, flat ends: one gauge.
  track: { radius: 6, width: 1.75, trackOpacity: 0.5, usedStroke: "currentColor", usedOpacity: 1, roundEnds: false },
  arc: { radius: 6, width: 1.75, trackOpacity: 0.3, usedStroke: "currentColor", usedOpacity: 1, roundEnds: true },
  percent: { radius: 6, width: 1.75, trackOpacity: 0.3, usedStroke: "currentColor", usedOpacity: 1, roundEnds: true },
  "fill-quiet": {
    radius: 5.5,
    width: 2.75,
    trackOpacity: 0.3,
    usedStroke: "var(--agent-text)",
    usedOpacity: 0.7,
    roundEnds: false,
  },
};

/// The composer's ring for `summary`: a usage update renders this alone, not the composer (liveSummary.ts).
export function LiveContextRing({
  summary: drawn,
  ...props
}: { summary: AcpmuxSnapshot["summary"] } & Omit<
  Parameters<typeof ContextRing>[0],
  "used" | "size" | "setup" | "cacheExpiresAt" | "breakdown"
>) {
  const summary = useLiveSummary(drawn);
  const usage = compactingUsage(summary?.usage, summary?.usageStats, summary?.contextBreakdown);
  return (
    <ContextRing
      {...props}
      used={usage?.used}
      size={usage?.size}
      setup={usage?.setup}
      cacheExpiresAt={usage?.cacheExpiresAt}
      breakdown={summary?.contextBreakdown}
    />
  );
}

/// Context window used, as a neutral filling ring. Hover or focus shows the context card (ContextCard.tsx; Leo 2026-10-21, after Claude's and Codex's): share, tokens, stacked bar, and Details ›, which opens Session Info's Context section. A click pins it until a press outside; Escape always closes. Tab goes into the card's buttons, then past the ring. The ring takes no hover pill (contextCard.css). With `plan` (`agentPane.composerRing` is "planUsage") and a reported limit, it draws the plan window nearest its cap and the card is the plan usage popover (PlanUsageCard.tsx); with none it stays on context, never 0%. A new reading eases the arc (useRingMotion); a chat opens at its own.
export function ContextRing({
  chat,
  used,
  size,
  setup,
  cacheExpiresAt,
  now,
  breakdown: reported,
  onOpenDetails,
  onCompact,
  compactDisabled,
  plan,
}: {
  /// The chat the reading is of: a new chat's ring shows its value at once.
  chat?: string;
  used?: number;
  size?: number;
  /// Tokens the agent took before the conversation; the card splits it out when known.
  setup?: number;
  /// When the prompt cache lapses (unix ms, acpmux); the card counts down.
  cacheExpiresAt?: number;
  /// The clock the cache countdown reads (the gallery pins it).
  now?: () => number;
  /// Claude Code's /context (`summary.contextBreakdown`): its categories replace the bar and parts.
  breakdown?: unknown;
  /// Opens Session Info at Context; Details › shows only with it.
  onOpenDetails?(): void;
  /// Sends the agent's /compact; Compact conversation shows only with it.
  onCompact?(): void;
  /// A turn or compaction is running: the row stays, disabled.
  compactDisabled?: boolean;
  /// Ring shows plan usage: limits (acpmux `usageLimits`) and the harness family, which names the usage page.
  plan?: { limits?: AcpmuxUsageLimits; family?: string };
}) {
  const ringShortcut = useShortcut(SHORTCUT_ACTIONS.composerShowContextUsage);
  const t = useT();
  const planFraction = plan ? planUsedFraction(plan.limits) : undefined;
  const planShown = planFraction !== undefined;
  const hover = useHoverCard(HOVER_INTENT.tooltipDelay);
  const [pinned, setPinned] = useState(false);
  const wrapper = useRef<HTMLSpanElement>(null);
  const trigger = useRef<HTMLButtonElement>(null);
  const [triggerEl, setTriggerEl] = useState<HTMLButtonElement | null>(null);
  const setTriggerRef = useCallback((el: HTMLButtonElement | null) => {
    trigger.current = el;
    setTriggerEl(el);
  }, []);
  const card = useRef<HTMLDivElement>(null);
  const contextKnown = used !== undefined && size !== undefined && size > 0;
  const known = planShown || contextKnown;
  const fraction = planShown
    ? Math.min(1, Math.max(0, planFraction))
    : contextKnown
      ? Math.min(1, Math.max(0, used / size))
      : 0;
  const percent = Math.round(fraction * 100);
  const label = planShown
    ? t("planUsage.ringLabel", { percent })
    : known
      ? t(PICKER_LABELS.context, { percent })
      : `${t("context.title")} · ${t("status.notReported")}`;
  const breakdown = contextKnown && !planShown ? contextBreakdown(reported) : undefined;
  const shown = known && (pinned || hover.open);
  const dismissHover = hover.dismiss;
  const closeCard = useCallback(() => {
    setPinned(false);
    dismissHover();
  }, [dismissHover]);
  // As Claude desktop's: the used share as an arc from twelve o'clock; never a pie or spinner. Leo (2026-11-03) read the faint-track arc at 68% as a spinner, so `track` draws the remainder as a visible track with flat ends: one gauge. Still at rest; a new reading in the same chat eases (useRingMotion).
  const look = experimentArm(contextRingLook);
  const ring = CONTEXT_RING_LOOKS[look];
  const arcRadius = ring.radius;
  const meter = useRingMotion(chat, planShown ? "plan" : contextKnown ? "context" : undefined, fraction);
  const counts = meter.motion !== "ease-number-jumps" && meter.motion !== "instant";
  const parked = useContext(ChatViewParked);
  useEffect(() => {
    // Before the first usage report the ring is inert, so opening it by label must not show an empty 0% card.
    if (parked) return;
    const unregister = registerPicker(t("context.title"), () => {
      if (known) setPinned(true);
    });
    return unregister;
  }, [known, t, parked]);
  useEffect(() => {
    // Usage can vanish on a session reset: no pinned card over a stale reading.
    if (!known) closeCard();
  }, [closeCard, known]);
  useEffect(() => {
    // Escape closes the card however it opened and takes the press from the composer.
    if (!shown) return;
    const onKey = (event: KeyboardEvent) => {
      if (event.key !== "Escape" || event.defaultPrevented || event.isComposing || event.keyCode === 229) return;
      if (event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return;
      event.preventDefault();
      event.stopPropagation();
      // Move focus to the ring before closing, or the ring's focus would reopen the card.
      if (card.current?.contains(document.activeElement)) trigger.current?.focus();
      closeCard();
    };
    document.addEventListener("keydown", onKey, true);
    return () => document.removeEventListener("keydown", onKey, true);
  }, [shown, closeCard]);
  useEffect(() => {
    // A press outside the ring and card unpins; the card is the outer element, so its padding is inside.
    if (!pinned) return;
    const onPress = (event: PointerEvent) => {
      const target = event.target as Node | null;
      if (target && (wrapper.current?.contains(target) || card.current?.contains(target))) return;
      closeCard();
    };
    document.addEventListener("pointerdown", onPress, true);
    return () => document.removeEventListener("pointerdown", onPress, true);
  }, [closeCard, pinned]);
  /// The card's buttons the keyboard reaches (Details ›).
  const cardButtons = () => [...(card.current?.querySelectorAll<HTMLElement>("button:not(:disabled)") ?? [])];
  /// Leaves the card forward: to what the page tabs to after the ring; closes the card.
  const tabPastCard = () => {
    const ring = trigger.current;
    if (!ring) return;
    const order = [...ring.ownerDocument.querySelectorAll<HTMLElement>(TABBABLE)].filter(
      (element) => element.tabIndex >= 0 && !card.current?.contains(element),
    );
    const next = order[order.indexOf(ring) + 1];
    if (next) next.focus();
    else ring.blur();
    closeCard();
  };
  // Tab in the open card: Shift-Tab off the first button goes to the ring, Tab off the last goes past it. A document listener like Escape's, since the card is a portal.
  const onTabFromCard = useEffectEvent((event: KeyboardEvent) => {
    if (event.key !== "Tab" || event.defaultPrevented || event.isComposing || event.keyCode === 229) return;
    if (event.metaKey || event.ctrlKey || event.altKey) return;
    const buttons = cardButtons();
    const at = buttons.indexOf(event.target as HTMLElement);
    if (at < 0) return;
    if (event.shiftKey && at === 0) {
      event.preventDefault();
      trigger.current?.focus();
    } else if (!event.shiftKey && at === buttons.length - 1) {
      event.preventDefault();
      tabPastCard();
    }
  });
  useEffect(() => {
    if (!shown) return;
    const onKey = (event: KeyboardEvent) => onTabFromCard(event);
    document.addEventListener("keydown", onKey, true);
    return () => document.removeEventListener("keydown", onKey, true);
  }, [shown]);
  return (
    // Inert ring before any usage has no tooltip (Lucas 2026-11-11); once known the card shows.
    <span ref={wrapper} className="acpmux-picker acpmux-context">
      <button
        ref={setTriggerRef}
        type="button"
        className="acpmux-context-ring"
        data-menu={t("context.title")}
        aria-label={label}
        // tooltip-allow: unknown usage has no hover card; explain the empty ring without a percentage.
        {...(known ? {} : tooltipProps(label, ringShortcut))}
        aria-haspopup="dialog"
        aria-expanded={shown}
        // Before the first usage the ring keeps its place, off. aria-disabled, not disabled: WebKit gives a disabled button no contextmenu, and right-click (UsageRingMenu) must still hide it or switch to plan usage (Leo 2026-11-04: "i want to be able to right click disable it").
        aria-disabled={known ? undefined : true}
        {...hover.trigger}
        onClick={() => {
          if (known) setPinned((was) => !was);
        }}
        onKeyDown={(event) => {
          // Tab enters the open card (a portal, outside the page's tab order).
          if (
            event.key !== "Tab" ||
            event.shiftKey ||
            event.metaKey ||
            event.ctrlKey ||
            event.altKey ||
            event.defaultPrevented ||
            event.nativeEvent.isComposing ||
            event.keyCode === 229 ||
            !shown
          )
            return;
          const first = cardButtons()[0];
          if (!first) return;
          event.preventDefault();
          setPinned(true);
          first.focus();
        }}
      >
        <svg
          key={meter.key}
          className="acpmux-context-meter"
          data-ring-motion={meter.motion}
          style={meter.style}
          width={14}
          height={14}
          viewBox="0 0 14 14"
          aria-hidden="true"
          focusable="false"
        >
          <circle
            className="acpmux-context-track"
            cx="7"
            cy="7"
            r={arcRadius}
            fill="none"
            stroke="currentColor"
            strokeOpacity={ring.trackOpacity}
            strokeWidth={ring.width}
          />
          {fraction > 0 && (
            <circle
              className="acpmux-context-used"
              cx="7"
              cy="7"
              r={arcRadius}
              fill="none"
              stroke={ring.usedStroke}
              strokeOpacity={ring.usedOpacity}
              strokeWidth={ring.width}
              strokeLinecap={fraction >= 1 || !ring.roundEnds ? "butt" : "round"}
              // Dash is the used share, from the eased --acpmux-ring-used (contextRingMotion.css).
              pathLength={1}
              transform="rotate(-90 7 7)"
            />
          )}
        </svg>
      </button>
      {look === "percent" && known && (
        // The percent counts with the arc (::before reads the same eased number), except in arms that compare jumping.
        <span
          key={meter.key}
          className="acpmux-context-caption"
          aria-hidden="true"
          data-ring-motion={meter.motion}
          data-ring-counts={counts ? "" : undefined}
          style={meter.style}
        >
          {counts ? null : `${percent}%`}
        </span>
      )}
      <AnchoredCard
        anchor={shown ? triggerEl : null}
        // AnchoredCard makes it the shared glass hover card.
        className={`acpmux-context-card acpmux-context-pop${planShown ? " acpmux-plan-pop" : breakdown ? " acpmux-context-pop--breakdown" : " acpmux-context-pop--compact"}`}
        side="top"
        interactive
        ariaLabel={planShown ? t("planUsage.title") : t("context.title")}
        popupRef={card}
        hoverBridgeId={hover.card["data-cmux-hover-bridge"]}
        // On the outer element, so padding counts as inside.
        onPointerEnter={hover.card.onPointerEnter}
        onPointerLeave={hover.card.onPointerLeave}
      >
        {/* Known usage shows this card in place of the ring's tooltip, so the card names the key
            (Show Context Usage) where the tooltip would: top right, in the secondary ink. */}
        {ringShortcut && <KeyHint keys={ringShortcut} className="ui-tooltip-hint acpmux-context-card-hint" />}
        {planShown && (
          <div onFocusCapture={hover.card.onFocusCapture} onBlurCapture={hover.card.onBlurCapture}>
            <PlanUsageCardBody limits={plan?.limits} family={plan?.family} now={now} />
          </div>
        )}
        {contextKnown && !planShown && (
          <div onFocusCapture={hover.card.onFocusCapture} onBlurCapture={hover.card.onBlurCapture}>
            <ContextCardBody
              used={used}
              size={size}
              setup={setup}
              cacheExpiresAt={cacheExpiresAt}
              now={now}
              breakdown={reported}
              onOpenDetails={
                onOpenDetails &&
                (() => {
                  closeCard();
                  onOpenDetails();
                })
              }
              onCompact={
                onCompact &&
                (() => {
                  closeCard();
                  onCompact();
                })
              }
              compactDisabled={compactDisabled}
            />
          </div>
        )}
      </AnchoredCard>
    </span>
  );
}

/// The ring's eased reading (Leo, 2026-11-07, of a compaction: "I feel like that should,
/// like, play a cute little, like, eased animation that goes down"). The share is one registered number, --acpmux-ring-used, on ring and caption, eased by CSS from what is drawn (contextRingMotion.css). Keyed by chat and source, and only once there is a reading: opening or switching chats, the first report, or switching context/plan mounts at the value. A vanished reading (session reset) holds the last share to ease from.
function useRingMotion(chat: string | undefined, source: "context" | "plan" | undefined, fraction: number) {
  const motion = experimentArm(contextRingMotion);
  const reading = source && `${chat ?? ""}:${source}`;
  const [held, setHeld] = useState<{ key: string; fraction: number } | undefined>(() =>
    reading ? { key: reading, fraction } : undefined,
  );
  // Adjust state during render so the first render with a reading already has its key and value.
  const nextHeld = reading
    ? { key: reading, fraction }
    : held && !held.key.startsWith(`${chat ?? ""}:`)
      ? undefined
      : held;
  const heldChanged =
    nextHeld === undefined
      ? held !== undefined
      : held === undefined || nextHeld.key !== held.key || !Object.is(nextHeld.fraction, held.fraction);
  if (heldChanged) {
    setHeld(nextHeld);
  }
  const key = nextHeld?.key ?? "none";
  const shown = nextHeld?.fraction ?? 0;
  const style = { "--acpmux-ring-used": shown } as React.CSSProperties;
  return { key, motion, style };
}

/// Returning "keep" leaves the menu open (e.g. a row that expands it).
export type Section = { title?: string; choices: Choice[]; current?: string; onPick(id: string): void | "keep" };

/// The first section's current row, where a windowed menu opens.
function currentRow(sections: readonly Section[]): { section: number; index: number } | undefined {
  for (let section = 0; section < sections.length; section++) {
    const { current, choices } = sections[section]!;
    if (current === undefined) continue;
    const index = choices.findIndex((choice) => choice.id === current);
    if (index >= 0) return { section, index };
  }
  return undefined;
}

/// Menu row `row`'s name, for typeahead.
function rowLabel(sections: readonly Section[], starts: readonly number[], row: number): string {
  let section = 0;
  while (section + 1 < starts.length && starts[section + 1]! <= row) section++;
  return sections[section]?.choices[row - (starts[section] ?? 0)]?.name ?? "";
}

/// A button opening a menu above the composer: a select-only combobox, focus stays on the button, which names the active option. Sections are groups with a check on the current choice; arrows move, Enter, Space or click picks, Escape, outside click or focus leaving closes.
/// The Plan and Build toggle: click or its shortcut (Toggle Plan Mode, composerControls.ts) flips it; the tooltip names the mode and key.
function PlanToggle({ planning, label, onToggle }: { planning: boolean; label: string; onToggle(): void }) {
  const shortcut = useShortcut(SHORTCUT_ACTIONS.composerTogglePlan);
  // An effect event calls the latest onToggle, so the shortcut registers once per mount.
  const toggle = useEffectEvent(() => onToggle());
  useEffect(() => registerPicker(PLAN_TOGGLE_OPENER, () => toggle()), []);
  return (
    <button
      type="button"
      className="acpmux-plan"
      aria-pressed={planning}
      {...tooltipProps(label, shortcut)}
      onClick={onToggle}
    >
      {planning ? <PlanIcon /> : <BuildIcon />}
      <span>{label}</span>
    </button>
  );
}

export function Picker({
  label,
  className,
  button,
  sections,
  align,
  warnUnrestricted = false,
  heading,
  tooltip,
  shortcut,
  onOpen,
  returnHint = false,
  side = "top",
}: {
  label: string;
  className: string;
  button: React.ReactNode;
  sections: Section[];
  align: "start" | "end";
  warnUnrestricted?: boolean;
  heading?: string;
  tooltip?: string;
  /// Keycaps of the opening shortcut, shown after the tooltip (shortcuts.ts).
  shortcut?: string | undefined;
  onOpen?: () => void;
  /// The highlighted row ends in the Return keycap and its `verb` (the + menu). Off: no hint.
  returnHint?: boolean;
  /// Menu opens over the button (composer bar at pane bottom) or under it (New Tab's +).
  side?: "top" | "bottom";
}) {
  const [menuOpen, setMenuOpen] = useState(false);
  const trigger = useRef<HTMLButtonElement | null>(null);
  const open = useCallback(() => {
    onOpen?.();
    setMenuOpen(true);
  }, [onOpen]);
  const onMenuOpenChange = useCallback(
    (next: boolean) => {
      if (next) open();
      else setMenuOpen(false);
    },
    [open],
  );
  const parked = useContext(ChatViewParked);
  useEffect(() => (parked ? undefined : registerPicker(label, open)), [label, open, parked]);
  // Past MENU_WINDOW_AT rows (host catalog rows are unbounded) only rows near the viewport draw (menuWindow.ts).
  const sizes = sections.map((section) => section.choices.length);
  const starts = sectionStarts(sizes);
  const windowed = sizes.reduce((sum, size) => sum + size, 0) > MENU_WINDOW_AT;
  const opensAt = windowed ? currentRow(sections) : undefined;
  const menu = useMenuWindow(
    menuOpen,
    sizes,
    (row) => rowLabel(sections, starts, row),
    opensAt === undefined ? undefined : starts[opensAt.section]! + opensAt.index,
  );
  // One pick function for all rows, so rows don't redraw when the menu model rebuilds.
  const latest = useRef(sections);
  useLayoutEffect(() => {
    latest.current = sections;
  });
  const pick = useCallback((section: number, id: string) => {
    if (latest.current[section]?.onPick(id) !== "keep") setMenuOpen(false);
  }, []);

  return (
    <span className={cx("acpmux-picker", className)}>
      <Menu open={menuOpen} onOpenChange={onMenuOpenChange}>
        <MenuButton
          buttonRef={trigger}
          className="acpmux-picker-button"
          label={label}
          {...tooltipProps(tooltip ?? label, shortcut)}
          aria-haspopup="menu"
          data-menu={label}
        >
          {button}
        </MenuButton>
        <MenuPopup
          label={heading ?? label}
          side={side}
          align={align}
          // Pointer closes return focus to the prompt; if an action focuses another field, Menu's focusAfterClose leaves it there. Keeping the shared policy also preserves prompt focus when a native capture is cancelled.
          finalFocus={undefined}
          className={cx("acpmux-menu acpmux-picker-menu", className)}
          {...(menu ? { onKeyDown: (event: React.KeyboardEvent<HTMLDivElement>) => void menu.keyDown(event) } : {})}
        >
          {heading && (
            <div className="acpmux-menu-heading" aria-hidden="true">
              {heading}
            </div>
          )}
          {sections.map((section, sectionIndex) => {
            const rows = menu ? (
              <MenuWindowRows
                menu={menu}
                section={sectionIndex}
                start={starts[sectionIndex]!}
                count={section.choices.length}
                estimate={PICKER_ROW_ESTIMATE}
                {...(opensAt?.section === sectionIndex ? { opensAt: opensAt.index } : {})}
                row={(index) => {
                  const choice = section.choices[index]!;
                  return (
                    <PickerMenuItem
                      choice={choice}
                      section={sectionIndex}
                      current={choice.id === section.current}
                      warnUnrestricted={warnUnrestricted}
                      pick={pick}
                      place={starts[sectionIndex]! + index + 1}
                      size={menu.total}
                      returnHint={returnHint}
                    />
                  );
                }}
              />
            ) : (
              section.choices.map((choice) => (
                <PickerMenuItem
                  key={choice.id}
                  choice={choice}
                  section={sectionIndex}
                  current={choice.id === section.current}
                  warnUnrestricted={warnUnrestricted}
                  pick={pick}
                  returnHint={returnHint}
                />
              ))
            );
            return (
              <React.Fragment key={`section-${sectionIndex}`}>
                {sectionIndex > 0 && <MenuSeparator />}
                <div className="acpmux-menu-section">
                  {section.title ? <MenuGroup label={section.title}>{rows}</MenuGroup> : rows}
                </div>
              </React.Fragment>
            );
          })}
        </MenuPopup>
      </Menu>
    </span>
  );
}

/// A + menu row's height before measuring (one line).
const PICKER_ROW_ESTIMATE = 32;

/// A row redraws only when its own choice changes (by value: a rebuilt model makes new choice and icon objects) or it becomes current.
type PickerRowProps = {
  choice: Choice;
  section: number;
  current: boolean;
  warnUnrestricted: boolean;
  returnHint: boolean;
  pick(section: number, id: string): void;
  /** In a windowed menu: the row's place among all rows, and their count. */
  place?: number;
  size?: number;
};

const PickerMenuItem = memo(function PickerMenuItem({
  choice,
  section,
  current,
  warnUnrestricted,
  pick,
  place,
  size,
  returnHint,
}: PickerRowProps) {
  return (
    <MenuItem
      closeOnClick={false}
      data-value={choice.id}
      className={cx(
        "acpmux-menu-item",
        warnUnrestricted && unrestricted(choice.id) ? "acpmux-unrestricted" : undefined,
      )}
      {...(place === undefined ? {} : { "aria-posinset": place, "aria-setsize": size })}
      onSelect={() => pick(section, choice.id)}
    >
      <span className="acpmux-menu-hit-area" aria-hidden="true" />
      {choice.icon}
      <span className="acpmux-menu-text">
        <span className="acpmux-menu-label">{choice.name}</span>
        {choice.description && (
          <span className="acpmux-menu-description" data-popup-detail="">
            {choice.description}
          </span>
        )}
      </span>
      {choice.hint &&
        (hintIsKey(choice.hint) ? (
          <KeyHint keys={choice.hint} className="acpmux-menu-hint" />
        ) : (
          <span className="acpmux-menu-hint acpmux-menu-arg">{choice.hint}</span>
        ))}
      {returnHint && choice.verb && (
        // Drawn on every row, shown on the highlighted one only (styles.css), so moving the highlight re-renders nothing. Decoration: screen readers read the row's name.
        <span className="acpmux-menu-return" aria-hidden="true">
          <span className="acpmux-menu-return-verb">{choice.verb}</span>
          <KeyHint keys="↩" />
        </span>
      )}
      {current && <CheckIcon />}
    </MenuItem>
  );
}, samePickerRow);

function samePickerRow(a: PickerRowProps, b: PickerRowProps): boolean {
  return (
    a.section === b.section &&
    a.current === b.current &&
    a.warnUnrestricted === b.warnUnrestricted &&
    a.returnHint === b.returnHint &&
    a.pick === b.pick &&
    a.place === b.place &&
    a.size === b.size &&
    (a.choice === b.choice ||
      (a.choice.id === b.choice.id &&
        a.choice.name === b.choice.name &&
        a.choice.description === b.choice.description &&
        a.choice.hint === b.choice.hint &&
        a.choice.verb === b.choice.verb &&
        a.choice.recommended === b.choice.recommended &&
        sameNode(a.choice.icon, b.choice.icon)))
  );
}

/// The same element drawn again (an icon rebuilt with the same props).
function sameNode(a: React.ReactNode, b: React.ReactNode): boolean {
  if (a === b) return true;
  if (!React.isValidElement(a) || !React.isValidElement(b) || a.type !== b.type || a.key !== b.key) return false;
  const left = a.props as Record<string, unknown>;
  const right = b.props as Record<string, unknown>;
  let leftCount = 0;
  for (const key in left) {
    if (!Object.hasOwn(left, key)) continue;
    leftCount += 1;
    if (!Object.hasOwn(right, key) || left[key] !== right[key]) return false;
  }
  let rightCount = 0;
  for (const key in right) {
    if (Object.hasOwn(right, key)) rightCount += 1;
  }
  return leftCount === rightCount;
}

// Composer icons (16px grid at 18px, stroke currentColor).
function Icon({
  children,
  size = 18,
  shield,
  modeIcon,
  fit,
}: {
  children: React.ReactNode;
  size?: number;
  shield?: string;
  modeIcon?: ModeIconName;
  /** The row's fit unit this glyph belongs to and the forms it shows in (composerRowFit.ts). */
  fit?: { part: string; forms: string };
}) {
  return (
    <svg
      className="acpmux-icon"
      data-shield={shield}
      data-mode-icon={modeIcon}
      data-fit-part={fit?.part}
      data-fit-forms={fit?.forms}
      width={size}
      height={size}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth={1.25}
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      focusable="false"
    >
      {children}
    </svg>
  );
}
const SHIELD = "M8 1.9 13 3.7v4.1c0 3.1-2.3 5.3-5 6.3-2.7-1-5-3.2-5-6.3V3.7Z";
/** Full access: shield with an exclamation mark, in the warning color. */
export const ShieldIcon = ({ shield, modeIcon }: { shield?: string; modeIcon?: ModeIconName }) => (
  <Icon shield={shield} modeIcon={modeIcon}>
    <path d={SHIELD} />
    <path d="M8 5.2v3.3" />
    <circle cx="8" cy="10.9" r=".35" fill="currentColor" />
  </Icon>
);
/** Asks first (Claude default and plan, Codex read-only): shield with a check. */
const ShieldCheckIcon = ({ shield }: { shield?: string }) => (
  <Icon shield={shield}>
    <path d={SHIELD} />
    <path d="m5.9 8.1 1.5 1.5 2.8-2.9" />
  </Icon>
);
/** Acts without asking within limits (accept edits, Codex auto, Claude's don't
 * ask): plain shield. */
const ShieldPlainIcon = ({ shield }: { shield?: string }) => (
  <Icon shield={shield}>
    <path d={SHIELD} />
  </Icon>
);
/** One shield family for the permission mode, on trigger and menu: the inner mark carries the risk (compact-composer verdict, 2026-10-14). The svg carries data-shield with no wrapper, staying the trigger's first child so `.acpmux-icon:last-child` chevron rules never restyle it. */
function ModeShield({ modeId }: { modeId?: unknown }) {
  const kind =
    typeof modeId !== "string"
      ? "plain"
      : unrestricted(modeId)
        ? "alert"
        : /accept|auto|dont[-_ ]?ask/i.test(modeId)
          ? "plain"
          : "check";
  return kind === "alert" ? (
    <ShieldIcon shield={kind} />
  ) : kind === "check" ? (
    <ShieldCheckIcon shield={kind} />
  ) : (
    <ShieldPlainIcon shield={kind} />
  );
}
/** Codex's approval icons: raised hand (Ask for approval), terminal prompt in a shield (Approve for me), shield with "!" (Full access). */
const HandIcon = () => (
  <Icon modeIcon="hand">
    <path d="M5.5 8.6V4.4a.9.9 0 0 1 1.8 0V8M7.3 7.6V3.3a.9.9 0 0 1 1.8 0v4.3M9.1 7.7V4a.9.9 0 0 1 1.8 0v4.6" />
    <path d="M10.9 7.4a.9.9 0 0 1 1.8 0v1.9a4.6 4.6 0 0 1-4.6 4.6h-.3a4 4 0 0 1-3-1.4L3.3 10.8a.9.9 0 0 1 1.3-1.2l.9.9" />
  </Icon>
);
const TerminalShieldIcon = () => (
  <Icon modeIcon="terminal-shield">
    <path d={SHIELD} />
    <path d="m5.8 6.4 1.6 1.4-1.6 1.4M8.4 9.6h2" />
  </Icon>
);
/** A mode's symbol: the harness's own icon when its menu draws one, else the shield family. */
export function ModeIcon({ modeId, icon }: { modeId?: unknown; icon?: ModeIconName }) {
  if (icon === "hand") return <HandIcon />;
  if (icon === "terminal-shield") return <TerminalShieldIcon />;
  if (icon === "shield-alert") return <ShieldIcon shield="alert" modeIcon="shield-alert" />;
  return <ModeShield modeId={modeId} />;
}
export const ChevronIcon = () => (
  <Icon size={14}>
    <path d="M4.6 6.3 8 9.6l3.4-3.3" />
  </Icon>
);
/** The mode chip's chevron. The row's last step lays it out of the row (composerRowFit.ts ROW_LAST_STEPS, `bare`),
 *  so in the narrowest row the shield stands alone and still opens the menu. */
const ACCESS_CHEVRON_FIT = { part: "access", forms: "full icon" };
export const AccessChevronIcon = () => (
  <Icon size={14} fit={ACCESS_CHEVRON_FIT}>
    <path d="M4.6 6.3 8 9.6l3.4-3.3" />
  </Icon>
);
export const ChevronRightIcon = () => (
  <Icon>
    <path d="m6.25 4.25 3.5 3.75-3.5 3.75" />
  </Icon>
);
/// 16px in the model menu's search; the + menu uses 18px.
export const SearchIcon = ({ size = 16 }: { size?: number }) => (
  <Icon size={size}>
    <circle cx="7" cy="7" r="4.25" />
    <path d="m10.25 10.25 3 3" />
  </Icon>
);
export const CheckIcon = () => (
  <Icon>
    <path d="M3 8.6 6.3 12 13 4.5" />
  </Icon>
);
export const PlusIcon = () => (
  <Icon>
    <path d="M8 1.9v12.2M1.9 8h12.2" />
  </Icon>
);
/** Folder menu's Use path row: the folder chip's outline. */
export const MenuFolderIcon = () => (
  <Icon>
    <path d="M1.9 4.6c0-.8.6-1.4 1.4-1.4h2.6l1.5 1.6h5.3c.8 0 1.4.6 1.4 1.4v5.6c0 .8-.6 1.4-1.4 1.4H3.3c-.8 0-1.4-.6-1.4-1.4Z" />
  </Icon>
);
export { ArrowUpIcon } from "./icons/arrowUpIcon";
export const ReturnIcon = () => (
  <Icon>
    <path d={RETURN_GLYPH_PATH} />
  </Icon>
);
/** Stop: plain outline square with the mic's stroke, as Claude Code desktop, never a disc. */
export const StopIcon = () => (
  <Icon>
    <rect x="3.5" y="3.5" width="9" height="9" rx="1.5" />
  </Icon>
);
export const PlanIcon = () => (
  <Icon>
    <path d="M5.5 4.25h7.25M5.5 8h7.25M5.5 11.75h7.25" />
    <circle cx="3" cy="4.25" r=".6" fill="currentColor" />
    <circle cx="3" cy="8" r=".6" fill="currentColor" />
    <circle cx="3" cy="11.75" r=".6" fill="currentColor" />
  </Icon>
);
export const BuildIcon = () => (
  <Icon>
    <path d="m9.6 3.2 3.2 3.2-6.9 6.9H2.7V10.1Z" />
    <path d="m8.2 4.6 3.2 3.2" />
  </Icon>
);
export const PaperclipIcon = () => (
  <Icon>
    <path d="m13.1 7.6-5 5a3.2 3.2 0 0 1-4.5-4.5l5.3-5.3a2.1 2.1 0 0 1 3 3L6.6 11a1.05 1.05 0 0 1-1.5-1.5L10 4.6" />
  </Icon>
);
export const AtIcon = () => (
  <Icon>
    <circle cx="8" cy="8" r="2.4" />
    <path d="M10.4 8v.9a1.8 1.8 0 0 0 3.6 0V8A6 6 0 1 0 11 13.2" />
  </Icon>
);
export const MicIcon = () => (
  <Icon>
    <rect x="5.7" y="1.9" width="4.6" height="7.6" rx="2.3" />
    <path d="M3.5 7.4a4.5 4.5 0 0 0 9 0M8 11.9v2.2" />
  </Icon>
);
export const SlashIcon = () => (
  <Icon>
    <path d="M10.5 2.5 5.5 13.5" />
  </Icon>
);

/// Level names the pane writes itself ("Xhigh" reads Extra High).
/// Signed-out harnesses the picker blocks, never a started chat's own or any harness whose family
/// already has an enabled bound route (`activeFamilyRoutes`): a signed-out built-in CLI must not
/// lock out models served by an added account route.
function pickableSignedOut(
  signedOut: Readonly<Record<string, string>>,
  summary: AcpmuxSnapshot["summary"],
  activeFamilyRoutes?: ReadonlySet<string>,
  catalog?: readonly { id: string; family?: string; acpmuxHarness?: string }[],
): Readonly<Record<string, string>> {
  const running = summary?.sessionId ? summary.harness : undefined;
  let next: Record<string, string> | undefined;
  for (const harnessId in signedOut) {
    if (!Object.hasOwn(signedOut, harnessId)) continue;
    let family: string | undefined;
    if (catalog) {
      for (let i = 0; i < catalog.length; i += 1) {
        const item = catalog[i]!;
        if (item.id === harnessId || item.acpmuxHarness === harnessId) {
          family = item.family;
          break;
        }
      }
    }
    if (family === undefined) family = agentKey(harnessId);
    const cleared =
      harnessId === running ||
      Boolean(activeFamilyRoutes?.has(harnessId)) ||
      Boolean(family && activeFamilyRoutes?.has(family));
    if (cleared) {
      if (!next) next = { ...signedOut };
      delete next[harnessId];
    }
  }
  return next ?? signedOut;
}

/// A level's short name in a narrow row: "Med" for Medium.
const SHORT_LEVEL_KEYS: Record<string, StringKey> = {
  low: "effort.short.low",
  medium: "effort.short.medium",
  high: "effort.short.high",
  xhigh: "effort.short.xhigh",
  "extra-high": "effort.short.xhigh",
  max: "effort.short.max",
};

const FIRST_WHITESPACE_RE = /\s/;

/// Short name of level `name` ("Medium" -> "Med"); `name` if not a level.
function shortLevelName(name: string, t: (key: StringKey) => string): string {
  for (const level in SHORT_LEVEL_KEYS) {
    if (!Object.hasOwn(SHORT_LEVEL_KEYS, level)) continue;
    const levelKey = LEVEL_KEYS[level];
    if (levelKey && t(levelKey) === name) return t(SHORT_LEVEL_KEYS[level]!);
  }
  return name;
}

/// Name of level `value` when the model's row lacks it: the pane's name if known, else the agent's. None for no value, the agent's default or Ultracode.
function levelName(
  options: readonly { value: string; name?: string | null }[],
  value: string | undefined,
  t: (key: StringKey) => string,
): string | undefined {
  if (!value || isDefaultChoice({ id: value }) || value === "ultracode" || value === "ultrathink") return undefined;
  const key = LEVEL_KEYS[value];
  return key ? t(key) : options.find((option) => option.value === value)?.name || undefined;
}

/// A level's short name for a narrow row, whole words only: its own ("Med"), else a multi-word level's first word ("Medium Fast" -> "Med"). Undefined if none is shorter.
function shortLevel(choice: Choice, t: (key: StringKey) => string): string | undefined {
  const key = SHORT_LEVEL_KEYS[choice.id];
  if (key) return t(key);
  const trimmed = choice.name.trim();
  const ws = trimmed.search(FIRST_WHITESPACE_RE);
  if (ws < 3) return undefined;
  return shortLevelName(trimmed.slice(0, ws), t);
}

/// A setup's strip in the model menu and the chip name while it runs.
function setupView(setup: HarnessSetup, t: ReturnType<typeof useT>): { strip: QuickSetup; chip: string } {
  const harness = setup.pick.name;
  const id = setup.pick.harness;
  const cancel = { label: t("picker.setup.cancel"), run: () => clearHarnessSetup(id) };
  const { phase } = setup;
  switch (phase.kind) {
    case "installing": {
      const text = t("picker.setup.installing", { harness });
      return {
        strip: {
          text,
          ...(phase.line ? { detail: installProgress(phase.line, t) } : {}),
          busy: true,
          actions: [cancel],
        },
        chip: text,
      };
    }
    case "checking": {
      const text = t("picker.setup.checking", { harness });
      return { strip: { text, busy: true, actions: [cancel] }, chip: text };
    }
    case "signIn":
      return {
        strip: {
          text: t("picker.setup.signIn", { harness }),
          busy: false,
          actions: [{ label: t("harnesses.signIn"), run: () => signInHarnessSetup(id) }, cancel],
        },
        chip: t("picker.setup.signInChip", { harness }),
      };
    case "signingIn": {
      const text = t("picker.setup.signingIn", { harness });
      return { strip: { text, busy: true, actions: [cancel] }, chip: text };
    }
    case "ready": {
      const text = t("picker.setup.starting", { harness });
      return { strip: { text, busy: true, actions: [] }, chip: text };
    }
    case "failed": {
      const text = t("picker.setup.failed", { harness });
      const docsUrl = setup.docsUrl;
      return {
        strip: {
          text,
          // Plain words for a dropped network or terminal-only hint ("--force"): first-run finding 6.
          detail: phase.reason
            ? (plainInstallFailure(phase.reason, t) ?? phase.reason)
            : t(phase.reasonKey ?? "harnesses.commandFailed"),
          busy: false,
          actions: [
            // retry-prompt-ok: reruns the harness install (and sign-in), a command with side effects.
            { label: t("picker.tryAgain"), run: () => retryHarnessSetup(id) },
            ...(docsUrl
              ? [
                  {
                    label: t("harnesses.setupGuide"),
                    run: () =>
                      void postNative("tab.open", { kind: "browser", text: docsUrl, keep: true }).catch(
                        () => undefined,
                      ),
                  },
                ]
              : []),
            { label: t("picker.setup.dismiss"), run: () => clearHarnessSetup(id) },
          ],
        },
        chip: text,
      };
    }
  }
}

class LastModeHolder {
  sessionId: string | undefined;
  mode: string | undefined;

  constructor(sessionId: string | undefined, mode: string | undefined) {
    this.sessionId = sessionId;
    this.mode = mode;
  }

  commit(sessionId: string | undefined, mode: string | undefined): void {
    this.sessionId = sessionId;
    this.mode = mode;
  }
}
