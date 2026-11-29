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
import { useModelMenuAccountRow, useModelMenuSearchField } from "./chatDisplay";
import { useClaudeConnectFlow } from "./useClaudeConnectFlow";
import { CLAUDE_CONNECT_BRAND, CODEX_CONNECT_BRAND } from "./claudeConnect";
import { CloudServedContext } from "./cloudServed";
import type { QuickMenuExtras } from "./QuickModelMenu";
import { sessionModels } from "./modelCatalog";
import { modelChipFallback } from "./agents";
import { chipFace as faceFor } from "./chipFace";
import {
  isDefaultChoice,
  loadResolvedAlias,
  loadResolvedDefaults,
  modelIdName,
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
import type { AcpmuxSnapshot, AcpmuxUsageLimits } from "./model";
import { useComposerContribution } from "./composer/extensionCommands";
import { modelPickerLayoutFrom } from "./composer/modelPickerLayoutFrom";
import { EffortPicker, type SpeedSection } from "./EffortPicker";
import { useComposerLook } from "./composerLook";
import { pendingSpeed } from "./pendingSpeed";
import { fastModeIsOn, nextFastModeValue } from "./fastModeState";
import { type StringKey, useT } from "./i18n";
import { ModelPicker } from "./ModelPicker";
import { pickerFaceHarness } from "./modelPickerModel";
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
  useHarnessSetup,
  type HarnessSetup,
} from "./harnessSetup";
import { INSTALL_COMMANDS } from "./harnesses/harnessRows";
import { installProgress, plainInstallFailure } from "./harnesses/installRetry";
import { postNative } from "./native";
import { rememberPick } from "./lastPick";
import {
  cloudPickerEntries,
  cloudServedEntries,
  cloudSignedOut,
  openCloudSettings,
  pickerOnCloud,
  useCloudFamilies,
} from "./cloudPickerEntries";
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
} from "./heldOptions";
import {
  type KeptStartMode,
  type StartMode,
  useFullAccessManaged,
  useFullAccessProbe,
  useStartMode,
} from "./startMode";
import { chipProbe } from "./chipProbe";
import { useNewChatMode } from "./newChatMode";
import type { PickerCatalog } from "./modelCatalogData";
import { catalogProfiles } from "./pickerProfiles";
import { switchTargets } from "./cmuxCommands";
import { clearHeldFork, holdFork, useHeldFork } from "./forkHold";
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
  hintIsKey,
} from "./composerPickerModel";
/// A permission mode row: a choice with the harness's own badge and icon (harnessModes.ts).
type ModeChoice = Omit<Choice, "icon"> & Pick<ShownMode, "recommended" | "icon">;

/// Runs `run` after `ms` unless the returned cancel runs first.
export type SettleTimer = (run: () => void, ms: number) => () => void;

const browserSettleTimer: SettleTimer = (run, ms) => {
  const timer = setTimeout(run, ms);
  return () => clearTimeout(timer);
};

/// The share of the context window the chat has used, in whole percent; none before a report.
function contextPercentOf(summary: AcpmuxSnapshot["summary"]): number | undefined {
  const usage = compactingUsage(summary?.usage, summary?.usageStats, summary?.contextBreakdown);
  return usage && usage.size > 0 ? Math.round(Math.min(1, Math.max(0, usage.used / usage.size)) * 100) : undefined;
}

type Props = {
  snapshot: AcpmuxSnapshot;
  onModel(modelId: string): void;
  /** A rejected promise (or a throw) means the agent refused the mode: the access chip goes back to the mode in force. */
  /** `harness` is the agent the chip names (a New Tab's face when its snapshot names none), the one a
   * pick before the chat has a session starts. */
  onMode(modeId: string, harness?: string): void | Promise<unknown>;
  onEffort(configId: string, value: string): void;
  /// How long a combo must hold before it counts as recent.
  settleMs?: number;
  /// Schedules the settle check and returns its cancel; tests run it by hand.
  settleTimer?: SettleTimer;
  /// How often a sign-in a model pick started is checked (harnessSetup.ts); tests shorten it.
  setupPollMs?: number;
  /// Starts a new chat in another harness (the model picker offers it), on `model` when a model
  /// row of that harness was picked: the switch carries it, so the new chat starts on that model
  /// and draws it at once, also before it opens (a New Tab's deferred switch). `options`: a typed
  /// combo's effort and Fast, held under their kind's id (heldOptions.ts); the switch applies them
  /// to the new session before its first prompt.
  onHarness?(harness: string, model?: string, options?: Readonly<Record<string, string>>): void;
  /// A started chat can switch to another harness's model (see ModelPickerProps.fork): with it, its
  /// model menus list the models of every other harness that runs here (switchTargets), and a pick
  /// of another harness's model is held as the next message's target (forkHold.ts), which the
  /// composer's send forks the chat onto in the same pane, asking nothing (App.tsx `chat.switchModel`).
  fork?: boolean;
  /// The folder a pick is remembered for (lastPick.ts), when the chat has none yet (a New Tab's).
  folder?: string;
  /// The pointer or keyboard rests on a harness row (undefined: it left them), for a prewarm hint.
  onHarnessHint?(harness: string | undefined): void;
  /// Enables the chat folder's profile `id` (see ModelPickerProps.onHarnessEnable).
  onHarnessEnable?(folder: string, id: string): void;
  /// Add harness… (see ModelPickerProps.onAddAgent): the picker's last row, and the whole chip
  /// once acpmux has listed no harness at all.
  onAddAgent?(): void;
  /// The harnesses this Mac's acpmux found signed out, and their Log In (see ModelPickerProps.signedOut).
  signIn?: SignIn;
  /// acpmux has answered with its harnesses: only then does an empty catalog mean none is installed.
  harnessesListed?: boolean;
  /// The Plan/Build toggle lives in the composer's + menu in the default pane.
  showPlan?: boolean;
  /** Host-backed catalog refresh; transport stays outside the picker UI. */
  catalogRefresh?: CatalogRefreshState;
  /** Joined host catalog supplied by the app root; direct tests keep using the daemon catalog. */
  pickerCatalog?: PickerCatalog;
  /** A mode pick before the chat has a session is held (a New Tab's start, a harness switch
   * running): only then is a pending chat's start mode a live menu, else an inert chip. */
  holdsModePick?: boolean;
  /** A mode pick before the chat has a session is held, though a model or effort pick is not: a
   * chat on another machine (the cloud, a remote host) that starts with its first send, which
   * takes the held mode first. Its pending start mode is then a live menu, as with `holdsModePick`. */
  holdsStartMode?: boolean;
  /** The chips belong to a page with no chat yet (a New Tab): no prompt has gone, so the harness
   * is never fixed there, even once the page's deferred chat has started behind it. */
  startsChat?: boolean;
  /** A level held outside the chips for the chat their first send starts (a Cloud start's pick,
   * cloudAgentPick.ts): the chip names it until a pick here replaces it, also after the chips mount
   * again (cmux#59716). */
  startLevel?: { harness: string; value: string };
};

/// The composer bar's controls after the + button: one model button that names the model and its
/// effort (its tooltip says how much of the context window the chat has used; its menu holds
/// Effort, More models, Account and Fast mode), the permission mode (in the warning color when it
/// skips approvals) and a Plan/Build toggle. Each control shows only when the agent offers it.
/// The row draws no context ring (hq#1957 item 15 compact row): the running state shows on
/// Send/Stop alone.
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
  pickerCatalog,
  holdsModePick = false,
  holdsStartMode = false,
  startsChat = false,
  startLevel,
}: Props) {
  acpmuxPerf.render("composer:pickers");
  const reasoningMenu = useComposerContribution(modelPickerLayoutFrom, undefined);
  const t = useT();
  const lastFastValue = useRef<{ scope: string; value: string } | undefined>(undefined);
  // Context usage rides on the model chip's tooltip, unless the person hid it (composerSettings.ts).
  // The model button is the row's one model control (Leo 2026-10-20): it names the model and its
  // effort ("Opus 5.5  Medium") and opens the compact menu, which carries Effort, More models,
  // Account and, when the model advertises a free inline toggle, Fast mode. Paid or otherwise
  // non-toggleable Fast remains in the model menu.
  const { showContextUsage, harnessSwitch, reasoningSlider, reasoningSliderStyle } = useComposerSettings();
  const studio = useComposerLook() === "studio";
  const chatAccounts = useChatAccounts();
  // A look's compact model menu (customize-app-profiles): when its search field shows, and whether it
  // draws the Account row (chatDisplay.ts MODEL_MENU_SEARCH_FIELD_KEY, MODEL_MENU_ACCOUNT_ROW_KEY).
  const menuSearchField = useModelMenuSearchField();
  const menuAccountRow = useModelMenuAccountRow();
  // With no Claude connection that serves Cloud, the Claude section's Connect row and its dialog.
  const claudeConnect = useClaudeConnectFlow();
  const summary = snapshot.summary;
  // A usage update reaches the chip's context note without the pane (liveSummary.ts): the pickers
  // render only when its whole percent moves.
  const contextPercent = useLiveSummaryValue(summary, contextPercentOf);
  // The rail lists the harnesses set up here (Leo 2026-10-11): one whose launcher check failed (not
  // installed, not signed in) stays behind the rail's +, unless this chat runs it. A failed model
  // probe alone (a timeout) keeps it.
  // Once a chat has a message (`locked`), a pick of another harness's model is held for the next
  // message, which forks (Leo 2026-10-22: "why did you guys even remove the fucking harness model
  // picker"; Leo 2026-11-06: "it should only need to necessarily fork when you enter a message on
  // that new model"). Debug Settings' "Allow switching harness in a started chat" (`harnessSwitch`)
  // switches in place instead.
  // A message, not the session's start row: the deferred chat a New Tab pick or typed prompt starts
  // behind the page draws its start row before any prompt (Leo 2026-10-31: "IM SAYING I CANT
  // FUCKING SEE ANY HARNESS"), and a New Tab never fixes the harness.
  const locked =
    !startsChat &&
    !harnessSwitch &&
    !!summary?.harness &&
    ((summary.turnCount ?? 0) > 0 || snapshot.rows.some((row) => row.kind !== "sessionStart"));
  const allEntries = composerPickerEntries(
    snapshot,
    pickerCatalog,
    // A snapshot that already holds acpmux's harnesses has had its answer, flag or not.
    harnessesListed || snapshot.catalog.some((entry) => !entry.folder),
  );
  // Every chat's menu is the one shared picker: every harness and its models (cmux#55750:
  // "it should be the same picker here so i can fork to a different agent as well"). A started chat
  // that can fork holds a pick of another harness's model for its next message's fork (`forks`);
  // one that cannot (no session yet, a daemon without forks, the Quick Composer) switches to it in
  // place, as a chat with no message does. No chat's menu narrows to its own harness's models.
  // With Cloud picked, or in a chat on a Cloud machine (cmux#51731), the picker lists the agents the
  // machine carries and none of this Mac's profiles (cloudPickerEntries.ts). A started Cloud chat that
  // cannot fork on its machine opens a new Cloud chat on another agent's pick (`cloudSwitch`).
  const sessionId = summary?.sessionId;
  const forks = locked && fork === true && !!sessionId;
  const onCloud = pickerOnCloud(snapshot);
  // A level the person picked (a chip, a menu row, a model's level) is the only writer of the level a new
  // chat draws (chipMemory.ts): a level the session reports on its own (a backend option list, a model's
  // default) never is (Leo 2026-11-28: "Backend option lists must not overwrite them."). Fast mode and the
  // other options go through `sendOption` directly. `levelPlace` is this render's `chipHarness`/`chipPlace`.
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
  const cloudServed = cloudSetup?.served;
  const cloudSwitch = onCloud && locked && !forks;
  // On Cloud, never this Mac's list: none of the machine's agents listed yet leaves the picker empty.
  const legacyCloud = onCloud && !cloudServed;
  // A Cloud picker lists only what the Cloud machine runs; this Mac's launch profiles (claude-sr2) stay
  // out of it, served or not (cmux#66503).
  const pickerEntries = legacyCloud
    ? cloudPickerEntries(allEntries)
    : onCloud && cloudServed
      ? cloudServedEntries(allEntries, cloudServed)
      : allEntries;
  // On Cloud, Claude Code and Codex are pickable once a connection serves their family on Cloud; the rest
  // list as signed out with Cloud's set up button (cloudPickerEntries.ts `useCloudFamilies`).
  const cloudFamilies = useCloudFamilies(legacyCloud && !cloudSetup);
  const cloudSetUpNeeded = legacyCloud ? cloudSignedOut(pickerEntries, cloudFamilies.families) : undefined;
  // Installed launch configurations are separate from route-backed accounts in the model menu; a
  // Cloud machine has none of them.
  const profiles = pickerCatalog && !onCloud ? catalogProfiles(snapshot.catalog, pickerCatalog.harnesses) : undefined;
  const switchHarness = cloudSwitch
    ? (picked: string, pickedModel?: string) => {
        if (picked === summary?.harness) return;
        // New Cloud Chat, handed the pick under a one-time token (commandPlace.ts): that tab starts on it, with
        // Cloud picked, on the person's machine. This Mac's own last pick is left as it is.
        const store = handoffStore();
        const handoff = handCloudStart(
          store,
          { agent: { harness: picked, ...(pickedModel ? { model: pickedModel } : {}) } },
          Date.now(),
        );
        void postNative("action.run", { id: "palette.newCloudChat", ...(handoff ? { handoff } : {}) }).catch(() =>
          dropHandedCloudStart(store, handoff),
        );
      }
    : forks
      ? undefined
      : onHarness;
  // Its last row opens Settings > Cloud, where more ways to reach models on Cloud are set up.
  const addAgent = onCloud ? () => openCloudSettings() : onAddAgent;
  // An agent's own default remains an internal sentinel. The picker omits it
  // instead of exposing a separate "Default" row.
  const models: Choice[] = sessionModels(snapshot.catalog, summary);
  // The harness's own mode menu (harnessModes.ts): Claude Code's and Codex's labels, descriptions
  // and order for the ids they report; any other harness's modes as it reports them.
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
  // Plan is its own toggle, unless the harness's own menu lists it as a mode (Claude Code's does).
  const plan = modeMenu?.rows.some((row) => isPlan(row.id)) ? undefined : allModes.find((choice) => isPlan(choice.id));
  const modes = allModes.filter((choice) => choice !== plan);
  const currentId = summary?.modes?.currentModeId;
  const planning = plan !== undefined && currentId === plan.id;
  // Leaving Plan returns to the permission mode this session had before it, never another session's.
  const lastMode = useRef<{ sessionId?: string; mode?: string }>({});
  if (lastMode.current.sessionId !== summary?.sessionId) lastMode.current = { sessionId: summary?.sessionId };
  if (currentId && !planning) lastMode.current.mode = currentId;
  const mode = modes.find((choice) => choice.id === (planning ? lastMode.current.mode : currentId));
  // With no Plan toggle drawn (the app's composer: the + menu's Plan row, /plan and Toggle Plan Mode
  // switch it), the Mode chip is the one place that says the chat runs Plan, so it names Plan then.
  const planFace = planning && !showPlan ? plan : undefined;
  const effort = summary?.configOptions?.find(isEffortOption);
  // The running model's catalog row (live list_models / model/list when known): which levels it
  // supports and which one is its own default. A chat on the agent's default model is described
  // by the model that default resolved to.
  const runningModel =
    summary?.model && isDefaultChoice({ id: summary.model })
      ? (resolvedModel(summary) ?? (summary.harness ? loadResolvedDefaults()[summary.harness] : undefined))
      : summary?.model;
  // A profile the catalog does not map to its family (a second Claude account's harness id) still
  // runs a catalogued model: its family's row for that id (else any harness's) names it, so the
  // chips never fall back to the raw id or to the word Reasoning.
  const kinRows = (id = runningModel) =>
    [
      ...(pickerCatalog?.harnesses.filter((entry) => entry.id === summary?.family) ?? []),
      ...(pickerCatalog?.harnesses ?? []),
    ].map((entry) => catalogRow(entry.models, id));
  // A release is named by its exact catalog row, else read off its id ("claude-opus-5-5[1m]" keeps
  // its wide-context name).
  const releaseName = (id: string) =>
    kinRows(id).find((row) => row?.id === id || row?.release === id)?.name ?? modelIdName(id, t);
  const ownRow = catalogRow(
    pickerCatalog?.harnesses.find((entry) => entry.acpmuxHarness === summary?.harness || entry.id === summary?.harness)
      ?.models,
    runningModel,
  );
  const catalogModel = ownRow ?? kinRows().find((row) => row !== undefined);
  // The levels the chat runs and the one the agent's "default" resolves to come from this chat's
  // own model row, else from the release it runs (Leo 2026-10-22: "this should just show the effort
  // too right? and then the effort tells you what you're already currrently on?"). A profile's probed
  // row (a claude-sr2 chat's Opus 5.5) names the model but no level; the release's catalog row does.
  // An alias ("opus") is not a release: what it runs depends on the installed harness, so another
  // profile's row for it never lends its levels. Its release is the one its own row names, else
  // acpmux's row for it, else the one the session's model option reports it runs (Claude Code's
  // `opus` running claude-opus-5-5), once no switch or other pick is in flight. A release is an id
  // the model catalog lists as a model; unknown, the button names no level.
  const { catalog: modelCatalog } = useModelCatalogState();
  const isRelease = (id: string | undefined): id is string => {
    const bare = id?.replace(/\[[^\]]*\]$/, "");
    return (
      !!bare &&
      !isDefaultChoice({ id: bare }) &&
      (bare in modelCatalog.models ||
        modelCatalog.harnesses.some((harness) => harness.models.some((model) => model.id === bare)))
    );
  };
  const modelOption = summary?.configOptions?.find((option) => option.category === "model" || option.id === "model");
  // A harness still starting shows its last session's options, which name no model this chat runs.
  const settled =
    snapshot.switching === undefined && (!summary?.confirmedModel || summary.confirmedModel === summary.model);
  const runningRelease = [
    runningModel,
    ownRow?.release,
    snapshot.catalog.find((entry) => entry.id === summary?.harness)?.models.find((row) => row.id === runningModel)
      ?.release,
    settled && typeof modelOption?.currentValue === "string" ? modelOption.currentValue : undefined,
  ].find(isRelease);
  // The release's own row first (a harness that lists it pinned), else a row that stands for it.
  const releaseRows = runningRelease
    ? [
        ...kinRows(runningRelease).filter((row) => row?.id === runningRelease && !row.release),
        ...kinRows(runningRelease),
      ].filter((row) => row !== undefined)
    : [];
  const levelRow = ownRow?.efforts.length ? ownRow : (releaseRows.find((row) => row.efforts.length > 0) ?? ownRow);
  const defaultEffort =
    ownRow?.defaultEffort ?? releaseRows.find((row) => row.defaultEffort !== undefined)?.defaultEffort;
  // A direct profile can declare an alias with `efforts: []` before the joined catalog has retained
  // its `own` marker. Keep that explicit no-level declaration attached to the running release row.
  const profileDeclaresNoEffort =
    (ownRow?.own?.efforts === true && ownRow.efforts.length === 0) ||
    snapshot.catalog
      .find((entry) => entry.id === summary?.harness)
      ?.models.some(
        (model) =>
          model.id === runningModel &&
          Object.hasOwn(model, "efforts") &&
          Array.isArray(model.efforts) &&
          model.efforts.length === 0,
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
  // Claude Code's Ultracode: a switch beside the levels, offered where the model runs Extra High.
  // It rides the free effort option (ultracode on, Extra High off): acpmux's own `ultracode` id is a
  // mode switch the app would confirm with a sheet.
  const ultracodeOption = summary?.configOptions?.find((option) => option.id === "ultracode");
  const ultracode: SpeedSection | undefined =
    ultracodeOption && efforts.some((choice) => choice.id === "xhigh")
      ? {
          title: t("effort.level.ultracode"),
          choices: [
            { id: "on", name: t("picker.on"), description: t("effort.ultracodeDetail") },
            { id: "off", name: t("picker.off") },
          ],
          current: ultracodeOption.currentValue,
          on: "on",
          onPick: (value) => onEffort(effort?.id ?? "effort", value === "on" ? "ultracode" : "xhigh"),
        }
      : undefined;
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
  // Fast mode is offered where the running model honors it, or while it is still on.
  const fastOffered =
    fastMode !== undefined && (catalogModel?.fast !== false || fastMode.currentValue !== fastMode.offValue);
  const fastCurrentValue = fastMode?.currentValue;
  const fastOffValue = fastMode?.offValue;
  // Fast mode is a row in the model menu for every harness. The picker owns the toggle;
  // the composer never renders a separate lightning button.
  const model = models.find((choice) => choice.id === summary?.model);
  const effortName = efforts.find((choice) => choice.id === effort?.currentValue)?.name;
  // Recents follow what the session actually runs, whichever control changed it,
  // once it settles: a switch passes through the new model with the old effort.
  const [recents, setRecents] = useState(loadRecents);
  const harness = summary?.harness;
  const onNewTab = useContext(OnNewTab);
  // The chip draws a pick at once; the combo sequencing and the recents follow what the agent
  // reports (`confirmedModel`, set while a pick is unconfirmed).
  const shown = summary?.model;
  const current = summary?.confirmedModel ?? shown;
  const currentEffort = effort?.currentValue;
  const offersEffort = effort !== undefined;
  // A harness still starting reports nothing yet: what it draws is not a combo the viewer used.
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
  // A combo for another model sends the model first, then its effort once the
  // agent reports that model and offers the effort; anything else drops it.
  const pending = useRef<
    { sessionId?: string; from?: string; model: string; effort: string; reached?: boolean } | undefined
  >(undefined);
  const effortId = effort?.id;
  const hasUltracode = ultracodeOption !== undefined;
  const effortValues = (effort?.options ?? []).map((option) => option.value).join("\u0000");
  useEffect(() => {
    const wanted = pending.current;
    if (!wanted) return;
    // Dropped on a session switch, or once the session moves off the picked model (or never reaches
    // it). While a model pick is still in flight (`confirmedModel`: the chip draws the pick), a report
    // of another model is an earlier pick landing on the way, not a move away: two quick picks then
    // a level lost the level when the first pick's model reported before the second's.
    const inFlight = summary?.confirmedModel !== undefined && summary.model === wanted.model;
    const away = current !== wanted.model && !inFlight && (current !== wanted.from || wanted.reached);
    if (wanted.sessionId !== summary?.sessionId || away) {
      pending.current = undefined;
      return;
    }
    if (current === wanted.model) wanted.reached = true;
    const takes = effortTakes(wanted.effort, effortValues.split("\u0000"), hasUltracode);
    if (current !== wanted.model || !effortId || !takes) return;
    pending.current = undefined;
    if (wanted.effort !== currentEffort) onEffort(effortId, wanted.effort);
  }, [
    summary?.sessionId,
    summary?.model,
    summary?.confirmedModel,
    current,
    currentEffort,
    effortId,
    effortValues,
    hasUltracode,
    onEffort,
  ]);
  // One pick of a model and effort: the model first, then the effort once the agent reports
  // that model offering it (the effect above); the same model only changes the effort.
  // A pick in a chat on another machine names that machine's models: this one's new chats keep theirs.
  // A pick for a Cloud machine is the machine's (cloudAgentPick.ts), never this Mac's remembered pick.
  // Only a New Tab's pick is New Tab's (lastPick.ts): a started chat's pick is that chat's, which
  // acpmux saves as the next chat's start (Leo 2026-11-27: "it should purely just be new tab"). A
  // New Tab's chips name no session (newTabStart), and neither does its chat before it starts.
  const remembers = !summary?.host && summary?.hostKind !== "cloud" && !onCloud && (onNewTab || !summary?.sessionId);
  // Before the chat has a session (a New Tab's deferred chat, a harness still starting) the switch
  // holds every pick and applies it before the first prompt (harnessSwitch.ts): a combo's effort and
  // Fast go to it at once, so a prompt sent right after the pick runs on the whole combo. An option
  // the chat shows no row for yet goes under its kind's id, which the switch maps onto the option
  // the session names once it opens (heldOptions.ts), or drops when it offers none.
  const presession = holdsModePick && !summary?.sessionId;
  // A harness picked without a model (an account, a profile's New chat, another harness's row) is a
  // pick too: the next New Tab, new chat and split start on it (lastPick.ts).
  const pickHarness =
    switchHarness &&
    ((picked: string, pickedModel?: string, options?: Readonly<Record<string, string>>) => {
      if (remembers)
        rememberPick({ harness: picked, ...(pickedModel ? { model: pickedModel } : {}) }, folder ?? summary?.cwd);
      switchHarness(picked, pickedModel, options);
    });
  // A started chat that can fork holds a pick of another harness's model as its next message's
  // target (forkHold.ts; Leo 2026-11-06: "it should only need to necessarily fork when you enter a
  // message on that new model"). Leaving the chat, the composer closing, or the chat losing its
  // fork drops its held pick, so none comes back when the chat shows again (review of #37196, F2).
  const forkTargets = forks ? switchTargets(snapshot.catalog, summary?.harness) : [];
  // One set per list of targets, so the menus' lists are not rebuilt on every render.
  const targetsKey = forkTargets.map((target) => target.id).join("\u0000");
  const targetSet = useMemo(() => new Set(targetsKey ? targetsKey.split("\u0000") : []), [targetsKey]);
  const held = useHeldFork(forks ? sessionId : undefined);
  useEffect(() => {
    if (!forks || !sessionId) return;
    return () => clearHeldFork(sessionId);
  }, [forks, sessionId]);
  // A harness that can't run here is never held.
  const hold = (picked: { harness: string; model?: string; effort?: string; fast?: boolean; name?: string }) => {
    if (!forks || !sessionId || !forkTargets.some((target) => target.id === picked.harness)) return;
    holdFork({
      sessionId,
      harness: picked.harness,
      ...(picked.model ? { model: picked.model } : {}),
      ...(picked.effort ? { effort: picked.effort } : {}),
      ...(picked.fast ? { fast: true } : {}),
      ...(picked.name ? { name: picked.name } : {}),
    });
  };
  const land = (pickedModel: string, pickedEffort?: string) => {
    // A pick of the chat's own harness drops another harness's held pick: the next message stays
    // in this chat.
    if (forks) clearHeldFork(sessionId);
    // Any new pick replaces a combo still waiting on its effort, but a second pick of the model that
    // combo waits for (its Fast, its level, from a menu that stays open) keeps waiting with it.
    const waiting =
      pending.current?.model === pickedModel && pending.current.sessionId === summary?.sessionId
        ? pending.current
        : undefined;
    pending.current = undefined;
    const pickEffort = (value: string) => {
      if (presession && harness) setHeldPick({ harness, value });
      onEffort(effort?.id ?? HELD_EFFORT_ID, value);
    };
    if (harness && remembers) rememberPick({ harness, model: pickedModel }, folder ?? summary?.cwd);
    if (pickedModel !== shown) {
      pending.current =
        pickedEffort && !presession
          ? { sessionId: summary?.sessionId, from: current, model: pickedModel, effort: pickedEffort }
          : undefined;
      onModel(pickedModel);
      if (pickedEffort && presession) pickEffort(pickedEffort);
    } else if (waiting && current !== pickedModel) {
      pending.current = pickedEffort ? { ...waiting, effort: pickedEffort } : waiting;
    } else if (
      pickedEffort &&
      pickedEffort !== currentEffort &&
      (effort ? efforts.some((choice) => choice.id === pickedEffort) : presession)
    )
      pickEffort(pickedEffort);
  };
  // A typed combo ("gpt medium fast", ModelPicker): its model and effort land as a pick does, and
  // fast mode turns on once the agent reports the model and offers it. A combo for another harness
  // starts that harness with the whole combo held on the switch (applied before the first prompt),
  // then checks the effort and Fast once its new session opens. A failed switch, or a session that
  // is not the one the pick started, drops it.
  const crossing = useRef<(ModelCombo & { from?: string }) | undefined>(undefined);
  const fastWanted = useRef<{ sessionId?: string; model: string } | undefined>(undefined);
  // A combo's "fast" on the Fast option this chat draws, as the switch maps a held one onto a
  // session (heldOptions.ts): its plain fast tier, never a higher one; none where the option has no
  // such tier (standard and ultrafast only). Every path a combo's Fast takes sends this or nothing.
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
      // A started Cloud chat's pick opens a new Cloud chat on it: this chat keeps its harness and level.
      if (cloudSwitch) {
        switchHarness(picked.harness, picked.model);
        return;
      }
      crossing.current = { ...picked, from: summary?.sessionId };
      if (remembers) rememberPick({ harness: picked.harness, model: picked.model }, folder ?? summary?.cwd);
      // The chip's held level follows the pick to its harness: the combo's own, or none (a level an
      // earlier pick held there would name an effort this combo does not send).
      if (picked.effort) setHeldPick({ harness: picked.harness, value: picked.effort });
      else setHeldPick((held) => (held?.harness === picked.harness ? undefined : held));
      // The effort and Fast ride the switch, so a prompt sent right after the pick (it queues on the
      // switch) runs its first turn on the whole combo; the effect below only fills in what the new
      // session still reports otherwise.
      const held: Record<string, string> = {
        ...(picked.effort ? { [HELD_EFFORT_ID]: picked.effort } : {}),
        ...(picked.fast ? { [HELD_FAST_ID]: HELD_FAST_ON } : {}),
      };
      switchHarness(picked.harness, picked.model, Object.keys(held).length > 0 ? held : undefined);
      return;
    }
    land(picked.model, picked.effort);
    if (!picked.fast) return;
    // The model already runs: fast mode changes now; else once the agent reports the model.
    if (picked.model === current && fastMode) {
      if (comboFast && fastMode.currentValue !== comboFast.value) sendOption(comboFast.configId, comboFast.value);
    } else if (presession)
      // Held as what it means on the option drawn now (a catalog's priority tier, pendingSpeed.ts),
      // else as plain on: the switch maps either onto the names the session reports.
      sendOption(comboFast?.configId ?? fastOption?.id ?? HELD_FAST_ID, comboFast?.value ?? HELD_FAST_ON);
    else fastWanted.current = { sessionId: summary?.sessionId, model: picked.model };
  };
  // A pick of a model whose harness this Mac cannot run yet (Lawrence 2026-11-07: "search for any
  // model ... it needs to 'just work' aka download the relevant harness"): its CLI installs in
  // place, it signs in when it needs to, and then the chat starts on the model (harnessSetup.ts).
  const setup = useHarnessSetup();
  const setupCwd = folder ?? summary?.cwd;
  const setUpPick = (pick: SetupRequest) => {
    const { notInstalled, login, ...picked } = pick;
    const install = notInstalled ? INSTALL_COMMANDS[pick.harness] : undefined;
    // No command installs it here: the Harnesses page offers its setup page.
    if (notInstalled && !install) {
      onAddAgent?.();
      return;
    }
    const entry = pickerCatalog?.harnesses.find(
      (candidate) => (candidate.acpmuxHarness ?? candidate.id) === pick.harness,
    );
    startHarnessSetup(picked, {
      native: postNative,
      ...(setupCwd ? { cwd: setupCwd } : {}),
      ...(install ? { install } : {}),
      ...(login ? { login } : {}),
      ...(entry?.docsUrl ? { docsUrl: entry.docsUrl } : {}),
      ...(catalogRefresh ? { refreshCatalog: async () => await catalogRefresh.refresh() } : {}),
      // The pane's own Log In (a terminal tab running the login); a page with none opens the same tab.
      logIn: async (command) => {
        if (signIn?.openLogIn) return signIn.openLogIn(pick.harness, command);
        if (signIn) {
          signIn.logIn(pick.harness, command);
          return true;
        }
        await postNative("tab.open", {
          kind: "terminal",
          text: command,
          ...(setupCwd ? { cwd: setupCwd } : {}),
          run: true,
        });
        return true;
      },
      ...(setupPollMs ? { pollMs: setupPollMs } : {}),
    });
  };
  useEffect(() => {
    if (setup?.phase.kind !== "ready") return;
    const { pick } = setup;
    // Once acpmux lists the harness (its rescan found the new CLI), the pick starts there as any
    // pick of another harness's model does; until then the setup waits (harnessSetup.ts bounds it).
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
    if (!target) return;
    clearHarnessSetup();
    combo({
      harness: target,
      model: pick.model,
      ...(pick.effort ? { effort: pick.effort } : {}),
      ...(pick.fast ? { fast: true } : {}),
    });
  });
  const setupStrip = setup ? setupView(setup, t) : undefined;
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
    // session's options: each is sent again only where the session still reports another value
    // (an older acpmux whose attach named no options), now when the agent runs that model (its
    // default, or it reported the switch first), else once it reports it.
    pending.current = undefined;
    if (wanted.effort && current === wanted.model) {
      if (effort && wanted.effort !== currentEffort && efforts.some((choice) => choice.id === wanted.effort))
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
  // A default model draws as the model it resolves to: the running session's, else the one this
  // harness's default last resolved to, else the model placeholder.
  // The model a New Tab starts a chat on `agent` with (newTabStart, newTabChipSnapshot): the last
  // pick here, else its profile's, else its first listed model, else the catalog's default.
  const startingId = (agent: string) => {
    const entry = pickerCatalog?.harnesses.find((candidate) => (candidate.acpmuxHarness ?? candidate.id) === agent);
    const asked = defaultModel(agent, snapshot.catalog, harnessProfiles, folder ?? summary?.cwd, onNewTab);
    const id = asked && !isDefaultChoice({ id: asked }) ? asked : entry?.defaultModel;
    return id && !isDefaultChoice({ id }) ? id : undefined;
  };
  const startingModel = (agent: string) => {
    const entry = pickerCatalog?.harnesses.find((candidate) => (candidate.acpmuxHarness ?? candidate.id) === agent);
    const id = startingId(agent);
    if (!id) return undefined;
    const name =
      entry?.models.find((choice) => choice.id === id)?.name ??
      models.find((choice) => choice.id === id)?.name ??
      modelIdName(id, t);
    // An alias ("opus") is named as the release it last ran here ("Opus 5.5").
    const release = isRelease(id) ? undefined : loadResolvedAlias(agent, id);
    return release ? aliasNamedAsRelease(name, releaseName(release)) : name;
  };
  const defaulted = shown !== undefined && isDefaultChoice(model ?? { id: shown });
  // A harness still starting draws its last session's options, which name no model this chat runs.
  const resolvedNow = switching ? undefined : resolvedModel(summary);
  useEffect(() => {
    if (harness && resolvedNow) rememberResolvedDefault(harness, resolvedNow);
  }, [harness, resolvedNow]);
  // A new chat draws its chips for the harness its first prompt starts: the one named, else the
  // picker's first installed, pickable one, the one the model picker's face draws (a bundled
  // harness acpmux does not have can come first in `pickerEntries`); else the catalog's first.
  // A chat the pane opened that acpmux has not attached yet (its loading state): the chat list's row
  // names its harness, model and effort. It is no new chat, so the chips never stand in the picker's
  // first harness or its default model (#28884: a loading Opus 5.5 chat read "Sonnet 4.5 Medium").
  // A New Tab's chips (newTabStart: a summary with no session id) stay its own while the page waits
  // for a picked chat to attach; only a pane with no summary for its chat is opening one.
  const opening =
    !switching &&
    snapshot.sessionId !== undefined &&
    (summary === undefined || (summary.sessionId !== "" && summary.sessionId !== snapshot.sessionId));
  const openingEntry = opening ? snapshot.sessions.find((entry) => entry.sessionId === snapshot.sessionId) : undefined;
  const chipHarness =
    harness ??
    openingEntry?.harness ??
    (opening ? undefined : (pickerFaceHarness(pickerEntries) ?? pickerEntries[0]?.id));
  // Preserve an on tier only for this chat and option. ComposerPickers stays mounted when
  // the person switches chats, so a plain/off chat must not inherit another chat's tier.
  const fastScope = `${summary?.sessionId ?? `new:${chipHarness ?? ""}`}\u0000${chipHarness ?? ""}\u0000${fastOption?.id ?? ""}`;
  const rememberedFastValue = lastFastValue.current?.scope === fastScope ? lastFastValue.current.value : undefined;
  useEffect(() => {
    if (fastCurrentValue === undefined || fastCurrentValue === fastOffValue) return;
    lastFastValue.current = { scope: fastScope, value: fastCurrentValue };
  }, [fastScope, fastCurrentValue, fastOffValue]);
  const chipEntry = pickerCatalog?.harnesses.find((entry) => (entry.acpmuxHarness ?? entry.id) === chipHarness);
  const unreported = shown === undefined && chipHarness !== undefined && (!summary?.sessionId || switching);
  // A fresh chat on this Mac whose session has not reported its model yet names the one its New Tab
  // started it on (cx-e2aa, cx-21jvw). A resumed or remote chat may run another: it waits.
  // A chat still opening is fresh only when its listed row says nothing was sent in it yet (a New
  // Tab's chat acpmux started before its first prompt) and it runs on this Mac.
  const fresh = opening
    ? openingEntry?.unsent === true && !openingEntry.host && !openingEntry.peer && openingEntry.hostKind !== "cloud"
    : (summary?.turnCount ?? 0) === 0 && !summary?.host && summary?.hostKind !== "cloud";
  // An opened chat that ran before draws the model and effort its listed row names, else the
  // neutral placeholders until its session reports; never a prediction made for a new chat. The
  // row's model is the truth for an unsent one too (a pick after its New Tab started it).
  const opensListed = opening && !fresh;
  const listedModel =
    opening && openingEntry?.model && !isDefaultChoice({ id: openingEntry.model }) ? openingEntry.model : undefined;
  // Before a fresh chat's session reports, the default this harness last resolved to, else the model
  // catalog's default for it, else the first model it lists (defaultModel: its last session's).
  const predictedId =
    unreported && fresh
      ? (loadResolvedDefaults()[chipHarness] ??
        pickerCatalog?.harnesses.find((entry) => (entry.acpmuxHarness ?? entry.id) === chipHarness)?.defaultModel ??
        defaultModel(chipHarness, snapshot.catalog))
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
  // resolution: no other model first (Leo 2026-10-13: "Claude Sonnet 5", then his Opus 5.5).
  const starting = shown === undefined && chipHarness && fresh && !switching ? startingModel(chipHarness) : undefined;
  // A reported model is named as people say it, never by its raw id (Leo 2026-10-20: the chip read
  // "claude-opus-5-5", a profile that lists models without names): the model catalog's row (from
  // any harness, catalogModel), else the session's own name when that is more than its id, else a
  // name read off the id ("Opus 5.5").
  const ownName = model?.name && model.name !== model.id ? model.name : undefined;
  const reportedName = shown
    ? // Only the exact row: "claude-opus-5-5[1m]" keeps its wide-context name (modelIdName).
      ((catalogModel?.id === shown || catalogModel?.release === shown ? catalogModel?.name : undefined) ??
      ownName ??
      modelIdName(shown, t))
    : undefined;
  // An alias the harness names by its family alone ("opus" is "Opus" until Claude Code's own list
  // answers) is named as the release it runs ("Opus 5.5"), never the bare family (Leo 2026-11-02:
  // "WHY DOES IT ONLY SHOW OPUS"): the release the session's model option reports, else the one this
  // harness's alias last ran here. A name that says more than the family ("Opus plan · Sonnet
  // execute") stays.
  const aliasRelease =
    shown && !isRelease(shown) && !isDefaultChoice({ id: shown })
      ? runningRelease && runningRelease !== shown
        ? runningRelease
        : harness
          ? loadResolvedAlias(harness, shown)
          : undefined
      : undefined;
  useEffect(() => {
    if (harness && shown && aliasRelease && aliasRelease === runningRelease && !switching)
      rememberResolvedAlias(harness, shown, aliasRelease);
  }, [harness, shown, aliasRelease, runningRelease, switching]);
  const runningName =
    reportedName && aliasRelease ? aliasNamedAsRelease(reportedName, releaseName(aliasRelease)) : reportedName;
  // Named as a reported model is: only the exact catalog row, else a name read off the id.
  const listedName =
    listedModel &&
    (kinRows(listedModel).find((row) => row?.id === listedModel || row?.release === listedModel)?.name ??
      modelIdName(listedModel, t));
  // Before the session reports, the predicted model's name holds the chip's width (cx-ncc.58).
  const harnessOnly = modelChipFallback(
    snapshot.catalog.find((entry) => entry.id === chipHarness),
    models,
  );
  // The model the chip names before the session reports one: the model menu checks it.
  const predictedModel =
    shown === undefined || defaulted ? (starting && chipHarness ? startingId(chipHarness) : resolvedId) : undefined;
  // The model the chip names, with its name: one pair, so the chip's logo (that model's provider,
  // chipFace.ts) never names another model than its text. No id: the chip names the harness only.
  const startingPick = starting && chipHarness ? startingId(chipHarness) : undefined;
  const named: { id?: string; name: string | undefined } = listedName
    ? { id: listedModel, name: listedName }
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
  // Until the session reports its options (a new chat, an agent still starting), the effort chip
  // draws what this harness's chats last showed (chipMemory.ts) and the access chip acpmux's
  // start-mode answer (startMode.ts), never grey bars; the session's values then replace them in
  // place (cx-ncc.58, Leo 2026-10-13).
  const awaiting =
    chipHarness !== undefined && (!summary?.sessionId || (switching && snapshot.switching?.phase !== "failed"));
  // The agent's own level ("default") names the level it resolves to: the running model's default
  // effort. It never guesses the first level.
  const effortDefaulted = effort?.currentValue === "default";
  const effortValue = effort && (effortDefaulted ? defaultEffort : effort.currentValue);
  const effortChoice = efforts.find((choice) => choice.id === effortValue);
  const ultracodeOn = ultracode !== undefined && ultracode.current === ultracode.on;
  // The owning daemon carries the resolved start effort across the attach gap. It clears
  // the answer when options arrive; the pane does not infer it from origin or catalog state.
  const effortAwaited = awaiting || summary?.pendingEffort !== undefined;
  // Another chat's chips are no guess for an opened chat that ran before (opensListed).
  // This Mac's chats and Cloud's keep their own (chipMemory.ts): a new chat starting on a Cloud
  // machine draws what Cloud chats last showed, never this Mac's. A chat on another Mac keeps none.
  const chipPlace: ChipPlace | undefined = onCloud
    ? "cloud"
    : snapshot.origin === "remote" || snapshot.origin === "peer" || summary?.peer || summary?.host
      ? undefined
      : "local";
  useEffect(() => {
    levelPlace.current = { harness: chipHarness, place: chipPlace };
  }, [chipHarness, chipPlace]);
  const lastChips =
    awaiting && chipHarness && !opensListed && chipPlace
      ? loadLastChips()[lastChipsKey(chipHarness, chipPlace)]
      : undefined;
  // A harness no chat has shown here yet (a fresh profile, the New Tab's first chat) names the
  // level acpmux starts it on (`_acpmux/harnesses` start).
  // An opened chat that ran before names the level its listed row reports, never a start level.
  const startEffort =
    summary?.pendingEffort ??
    (!effortAwaited
      ? undefined
      : opensListed
        ? openingEntry?.effort
        : snapshot.catalog.find((entry) => entry.id === chipHarness)?.start?.effort);
  const startEffortKey = startEffort ? LEVEL_KEYS[startEffort] : undefined;
  const pendingEffort = lastChips?.effort ?? (startEffortKey ? t(startEffortKey) : undefined);
  // The button names a level, never the word Reasoning (Leo 2026-10-20): the listed level, else the
  // level the effort value is (one the model's row does not list), else what this harness's chats
  // last showed, else the level acpmux starts it on. Unknown, the button names the model alone.
  const effortLabel =
    effort && efforts.length > 1
      ? ultracodeOn
        ? t("effort.level.ultracode")
        : (effortChoice?.name ?? levelName(effort.options, effortValue, t) ?? pendingEffort)
      : undefined;
  // An unresolved level is not remembered: the next chat would paint it as a pick.
  const effortShown = effortChoice || ultracodeOn ? effortLabel : undefined;
  // Before the session reports its effort option (a New Tab, a new chat, a harness still
  // starting), the menu's Effort is still a live pick, never a picture of one (P0 #8): its levels are
  // the ones this harness's last session offered (harnessProfiles.ts), else the chip model's
  // catalog levels under acpmux's generic `effort` id, which acpmux resolves to the harness's own
  // option (model_options.rs). A pick goes through `onEffort` as a reported option's does, and the
  // pane holds it for the session the pick starts (harnessSwitch.ts pickConfig).
  const [heldPick, setHeldPick] = useState<{ harness: string; value: string }>();
  useEffect(() => {
    if (!effortAwaited) setHeldPick(undefined);
  }, [effortAwaited]);
  const reported = effort !== undefined && efforts.length > 1;
  const heldOption =
    !reported && effortAwaited ? harnessProfiles.get(chipHarness)?.configOptions?.find(isEffortOption) : undefined;
  const heldModel =
    !reported && effortAwaited
      ? (catalogModel ??
        catalogRow(
          pickerCatalog?.harnesses.find((entry) => (entry.acpmuxHarness ?? entry.id) === chipHarness)?.models,
          shown ?? listedModel ?? predictedId,
        ))
      : undefined;
  const heldLevels =
    !reported && effortAwaited
      ? reasoningChoices(heldOption?.options ?? (heldModel?.efforts ?? []).map((value) => ({ value })), heldModel, t)
      : [];
  // With nothing kept or answered yet (the launch's first page), the chip model's own default level:
  // what acpmux starts the chat on when no setting names one (its curated catalog's default for the
  // model, hub/start_defaults.rs), so the chip names it from the first frame and acpmux's answer
  // replaces it only when it differs (Lucas 2026-10-24).
  // A Cloud start's chip (Cloud or Auto picked) names only the level held for it (`startLevel`, Cloud's
  // own pick, which the Cloud send carries): this Mac's start level and the level this Mac's chats last
  // showed are This Mac's, and the machine never gets them (model-picker-local-cloud-state).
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
  // The held chip steps down as the reported one does: "Med" in a narrow row (composerRowFit.ts).
  const heldChoice = heldLevels.find((choice) => choice.id === heldValue);
  const heldShort = heldChoice && heldChoice.id !== "ultracode" ? shortLevel(heldChoice, t) : undefined;
  // Before a chat reports its modes, the access chip names the mode acpmux answers it will start
  // the chat in (`_acpmux/start_mode`: its kept answer on the first frame, then the one asked for),
  // never the mode this harness's last chat showed; nothing when it sets none. A chat on another
  // machine (a peer, the cloud) starts in what that machine decides: none until it reports. A new
  // chat here whose send starts it on a Cloud machine (`startsOnCloud`) starts at the person's start
  // level there (cloudStartMode): this Mac's answer for the agent the machine runs tells that level,
  // never the mode itself, which is the machine's harness's (cloud-ergo-start-chat).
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
  const asksStart = modesAwaited && local;
  // The agent the Cloud machine starts (cloudStartAgent): the composer's own, except UniiChat (a Mac
  // with no agent CLI shows it), which the send leaves out so the machine starts Claude. Another
  // agent whose Cloud modes cmux does not know keeps the chip's generic label: the machine decides.
  const cloudAgent = cloudStartAgent(chipFamily, chipHarness);
  const cloudKnown = cloudAgent.named;
  const cloudFamily = cloudAgent.family;
  const cloudHarness = cloudAgent.harness;
  // The chat starts on the machine, not here: a session this Mac's acpmux already opened for the
  // new chat (a real app's New Agent Chat does, with or without modes) is not the one that runs, so
  // its session id and modes never decide the chip (journey run 43021965230: every cell read "Mode").
  const startsCloud = fresh && snapshot.startsOnCloud === true && snapshot.switching?.phase !== "failed";
  const levelAnswer = useStartMode(
    startsCloud ? cloudHarness : chipHarness,
    folder ?? summary?.cwd,
    asksStart || startsCloud,
  );
  const rememberedStartId = useNewChatMode(snapshot.cloudPicker === true ? "cloud" : "local", chipHarness);
  // This Mac's start mode names only a chat this Mac starts; for a Cloud start it is the level.
  const startAnswer = startsCloud ? undefined : levelAnswer;
  // A chat this Mac's acpmux runs: not a peer's, a remote host's or the cloud's. A peer's chat comes
  // over this Mac's own connection; its summary or its listed row names the peer (the attach's
  // detail names none: server/peer_forward.rs adds `peer` to the reply, not to the session).
  const listedPeer = summary?.sessionId
    ? snapshot.sessions.find((session) => session.sessionId === summary.sessionId)?.peer
    : undefined;
  const onThisMac =
    snapshot.origin !== "remote" &&
    snapshot.origin !== "peer" &&
    !summary?.peer &&
    !listedPeer &&
    !summary?.host &&
    summary?.hostKind !== "cloud";
  // A local chat whose menu has a full-access row learns whether full access is managed off, and
  // again on `_acpmux/start_mode_changed` (#23322).
  // The Options chip's choices count too: a harness can offer full access only as a config option
  // (review 48).
  const extraOptions = extraConfigOptions(summary);
  useFullAccessProbe(
    chipHarness,
    folder ?? summary?.cwd,
    !asksStart &&
      onThisMac &&
      (modes.some((choice) => unrestricted(choice.id)) ||
        extraOptions.some((option) => option.options.some((choice) => unrestricted(choice.value)))),
  );
  // This Mac's daemon said full access is managed off: it bounds only the chats it runs (review 37).
  const fullAccessManaged = useFullAccessManaged() && onThisMac;
  // Before acpmux has ever answered for this harness here (a first New Tab), the chip names the
  // harness's highest permission level, the level acpmux starts a chat in when the person chose
  // none (hub/start_mode.rs); acpmux's answer, which carries a saved choice, then replaces it.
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
  // The modes a Cloud start can be picked into (cloudPickableModes): the harness's asking mode, its
  // Cloud default (Claude Code's Auto) and its highest level.
  const cloudPickable = cloudAsking ? cloudPickableModes(cloudFamily, cloudHarness) : undefined;
  // The default agent's own menu, not the face harness's modes, for a Cloud start that runs it.
  const cloudDefaultMenu = cloudAsking && !cloudKnown ? harnessFamilyMenu(cloudFamily, cloudHarness) : undefined;
  // A harness whose chats report no permission modes (Pi: its ACP modes only copy its thinking
  // levels, permissionModes.ts) has no Mode chip to hold a place for, and none appears later: its
  // own session reports none (Lawrence 2026-11-19: "pi should not have a "mode""). acpmux's harness
  // list says so (`reported`), else this pane's last session of it. A listed harness nothing says
  // has modes holds no place either: a first New Tab on Pi on a Mac that never ran it, before Pi's
  // startup probe answers or after it failed, has no `reported` row. Something says so when its
  // chats or probe reported modes, its last session here had some, its family has its own menu
  // (Claude Code, Codex) or acpmux names the mode a new chat on it starts in. Before acpmux lists
  // its harnesses the place is held (#24517).
  const profileModes = harnessProfiles.get(chipHarness);
  const someModes =
    chipCatalogEntry?.reportsModes === true ||
    (profileModes?.modes?.availableModes.length ?? 0) > 0 ||
    harnessFamilyMenu(chipFamily, chipHarness) !== undefined ||
    !!startAnswer?.modeId;
  const modeless =
    modesAwaited &&
    ((profileModes?.modeless ?? chipCatalogEntry?.modeless) === true || (chipCatalogEntry !== undefined && !someModes));
  // A harness whose modes acpmux knows only from its harness row (`reported`: its startup probe, or
  // a chat of it this daemon ran, such as Antigravity's) and where acpmux sets no start mode (it has
  // no full-access mode, start_mode.rs): a new chat starts in the harness's own start mode, which
  // the chip names.
  const reportedRows = chipCatalogEntry?.reportedModes ?? [];
  // Only once acpmux answered that it sets none (`null`): before its answer the "Mode" placeholder
  // holds the place, so a start mode acpmux does set never renames the chip.
  const ownStartRow =
    asksStart && startAnswer === null
      ? reportedRows.find((row) => row.id === chipCatalogEntry?.ownStartMode)
      : undefined;
  const ownStart: KeptStartMode | undefined = ownStartRow
    ? { modeId: ownStartRow.id, ...(ownStartRow.name ? { name: ownStartRow.name } : {}) }
    : undefined;
  // The mode this bucket's last new chat was picked into (newChatMode.ts, cmux#57157): a new chat on
  // this Mac starts in This Mac's last pick, an Auto one in Cloud's, and the chip names it from the
  // first frame (App.tsx and the first send apply it to the session).
  const rememberedRow = rememberedStartId
    ? (harnessFamilyMenu(chipFamily, chipHarness)?.rows.find((row) => row.id === rememberedStartId) ??
      (profileModes?.modes?.availableModes ?? reportedRows).find((row) => row.id === rememberedStartId))
    : undefined;
  const rememberedStart: KeptStartMode | undefined =
    rememberedRow && asksStart && !startsCloud && onThisMac
      ? { modeId: rememberedRow.id, ...(rememberedRow.name ? { name: rememberedRow.name } : {}) }
      : undefined;
  const startMode: KeptStartMode | undefined =
    (cloudStart ? { modeId: cloudStart.id, name: cloudStart.name } : undefined) ??
    (modeless
      ? undefined
      : (rememberedStart ??
        startAnswer ??
        (highest ? { modeId: highest.id, name: highest.name } : undefined) ??
        ownStart ??
        (modesAwaited ? MODE_PLACEHOLDER : undefined)));
  // Another folder's answer (acpmux has not answered for this one yet) only holds the chip's
  // place: this folder's profile or preset may start the chat in another mode, so it names none.
  // The harness's own menu names the start mode as it names the mode once the chat reports it.
  const pendingMenu =
    cloudDefaultMenu ??
    modeMenu ??
    harnessModeMenu(undefined, chipHarness, [
      ...(harnessProfiles.get(chipHarness)?.modes?.availableModes ?? reportedRows).map((choice) => choice.id),
      ...(startMode && !startMode.borrowed ? [startMode.modeId] : []),
    ]);
  // The chip names a mode whenever one is likely, not a bare "Mode" (Lucas 2026-10-24: "always
  // show the bypass permissions or whatever the mode is meant to be"): another folder's answer names
  // its mode until this folder's own replaces it in place. "Mode" stays for acpmux answering that it
  // sets none here (the harness's own mode applies) and for a chat on another machine (a peer, a
  // remote host) or a harness whose Cloud start mode cmux does not know.
  const shownStart: StartMode | undefined = startMode?.borrowed
    ? startMode.modeId
      ? startMode
      : undefined
    : startMode;
  const startModeName = shownStart
    ? (pendingMenu?.rows.find((row) => row.id === shownStart.modeId)?.name ??
      shownStart.name ??
      harnessProfiles.get(chipHarness)?.modes?.availableModes.find((choice) => choice.id === shownStart.modeId)?.name ??
      shownStart.modeId)
    : startMode
      ? t(PICKER_LABELS.mode)
      : undefined;
  // The start mode the chip names: none for the "Mode" placeholder or another folder's answer.
  const namedStart = startMode && !startMode.borrowed ? startMode : undefined;
  // Until the chat reports its modes, the access chip is a live menu (not an inert chip) where a
  // pick is held (`holdsModePick`): the harness's last mode catalog for the rows (else its family's
  // own menu), checked at the start mode acpmux answered, never at the mode its last chat showed,
  // and named as acpmux named it. With no start mode to name (acpmux sets none, has not answered
  // for this folder) it checks none and says "Mode", still a pick (Lucas 2026-10-24: a New Tab's
  // "Mode" chip had a chevron but no menu). A start in Plan keeps the inert chip: Plan is never an
  // access row.
  // The modes the access chip lists: this session's, except for a Cloud start, whose own modes
  // (pendingAccessModes) are the ones the machine starts in.
  const accessModes = cloudAsking ? [] : modes;
  const pendingAccessModes: ModeChoice[] = (() => {
    // A New Tab whose snapshot names no harness yet still names one on its chips (the picker's face):
    // its pick starts that one, so the chip is a live menu there too, never the inert placeholder
    // (probe local-composer-matrix-nightly gui.lc_mode.mode_not_picked: "no mode menu opened").
    const facePick = startsChat && !summary?.sessionId && chipHarness !== undefined;
    if (!(holdsModePick || holdsStartMode || facePick) || !startMode || (namedStart && isPlan(namedStart.modeId)))
      return [];
    const menu =
      pendingMenu ??
      harnessFamilyMenu(
        summary?.family ?? snapshot.catalog.find((entry) => entry.id === chipHarness)?.family,
        chipHarness,
      );
    // This pane's last session of the harness, else what its harness row reports (`reported`).
    const profileModes = cloudDefaultMenu
      ? []
      : (harnessProfiles.get(chipHarness)?.modes?.availableModes ?? reportedRows);
    const rows: readonly { id: string; name?: string; description?: string }[] =
      profileModes.length > 0 ? profileModes : (menu?.rows ?? []);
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
    // A Cloud start can always be picked into its asking mode, also one its harness's menu hides
    // (the Codex bridge's Ask) while the start names its full-access mode.
    const asking: ModeChoice[] =
      cloudAsking && missing(cloudAsking.id) && cloudAsking.id !== namedStart?.modeId
        ? [{ id: cloudAsking.id, name: cloudAsking.name }]
        : [];
    if (!namedStart || !missing(namedStart.modeId)) return [...asking, ...known];
    const description = unrestricted(namedStart.modeId) ? t(PICKER_LABELS.fullAccessWarning) : undefined;
    return [{ id: namedStart.modeId, name: startModeName ?? namedStart.modeId, description }, ...asking, ...known];
  })();
  // The access chip's inputs as this render saw them, for the debug `chat_state` verb (chipProbe.ts).
  useEffect(() => {
    chipProbe.last = {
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
    };
  });
  // Each side keeps its own (chipMemory.ts `ChipPlace`, cmux#63719): a Cloud chat's level is Cloud's,
  // never the one this Mac's next chat draws before it reports. A Cloud start's chips draw Cloud's own
  // pick (cloudStartChip below), never this memory.
  useEffect(() => {
    // Only the level the person picked here: a level the session reports on its own is not kept.
    const picked = chipHarness && chipPlace ? levelPicked(chipHarness, chipPlace) : undefined;
    if (!awaiting && chipHarness && chipPlace && summary?.sessionId && effortShown && picked !== undefined)
      if (picked === (ultracodeOn ? "ultracode" : effortValue))
        rememberLastChips(chipHarness, { effort: effortShown }, chipPlace);
  }, [awaiting, chipHarness, chipPlace, summary?.sessionId, effortShown, effortValue, ultracodeOn]);
  // The controls row's short forms (composerRowFit.ts): the model's name without its vendor
  // ("Opus 5.5": the catalog's short name, else the name less its harness's vendor word), its
  // family for a narrow row ("Opus"), and the effort level's short name ("Med").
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
  // The compact menu's Effort rows: the reported levels (Ultracode last, where the model offers it),
  // else the held ones before the session reports, picked the same way as their chips pick them.
  const quickEffort: QuickMenuExtras["effort"] =
    effort && efforts.length > 1
      ? {
          levels: ultracode ? [...efforts, { id: "ultracode", name: ultracode.title }] : efforts,
          current: ultracodeOn ? "ultracode" : effortValue,
          onPick: (value) => {
            pending.current = undefined;
            onEffort(effort.id, value);
          },
          ...(reasoningSlider ? { slider: true, sliderStyle: reasoningSliderStyle } : {}),
        }
      : heldLevels.length > 1 && chipHarness && !profileDeclaresNoEffort
        ? {
            levels: heldLevels,
            current: heldValue,
            onPick: (value) => {
              pending.current = undefined;
              setHeldPick({ harness: chipHarness, value });
              onEffort(heldOption?.id ?? "effort", value);
            },
            ...(reasoningSlider ? { slider: true, sliderStyle: reasoningSliderStyle } : {}),
          }
        : undefined;
  // Accounts are this Mac's acpmux routes: a chat on another machine has none here.
  const quickAccount: QuickMenuExtras["account"] =
    menuAccountRow && chatAccounts && summary?.sessionId && !summary.host && summary.hostKind !== "cloud" && !onCloud
      ? { sessionId: summary.sessionId, accounts: chatAccounts }
      : undefined;
  // Fast mode is one checkbox row in the menu, after Account. On is any tier past off;
  // a click turns it off, or on at the option's first tier.
  const quickFast: QuickMenuExtras["fast"] =
    fastMode && fastOffered
      ? {
          checked: fastModeIsOn(fastMode),
          onChange: (on) =>
            fastMode.onPick(on ? nextFastModeValue(fastMode, rememberedFastValue, fastMode.values) : fastMode.offValue),
        }
      : undefined;
  const quick: QuickMenuExtras = {
    ...(quickEffort ? { effort: quickEffort } : {}),
    ...(quickAccount ? { account: quickAccount } : {}),
    // The sign-in the chat's agent really runs on, on this Mac or a Cloud machine (cmux#63167).
    ...(summary?.authSource ? { signIn: summary.authSource } : {}),
    ...(quickFast ? { fast: quickFast } : {}),
    // "always" is the menu's own default, so it adds nothing.
    ...(menuSearchField !== "always" ? { searchField: menuSearchField } : {}),
  };
  // The button names the effort after the model ("Opus 5.5  Medium"), and its short name for a
  // narrow row ("Med"). Before the session reports, it names the held pick.
  // Studio's look (composerLook.ts) draws the effort as its own chip after the model's, as the
  // reference composer does, so the model chip names only the model there.
  const studioEffort = studio && !held ? quickEffort : undefined;
  // The person's own level (Settings row, else saved pick) that the model this chat starts on does not
  // offer (acpmux `start.effortUnfit`, hub/start_defaults.rs): the chip keeps naming their level,
  // marked, its title naming the level the chat starts on, until they pick one or the chat reports
  // (Leo 2026-11-28: "Never silently change the model when reasoning effort is unsupported; show the
  // incompatibility and keep the human's choice."). Cloud's chip names Cloud's own level, never this Mac's.
  const startUnfit =
    awaiting && !opensListed && !effortLabel && !cloudStartChip && !studioEffort
      ? snapshot.catalog.find((entry) => entry.id === chipHarness)?.start?.effortUnfit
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
  const quickDetail = studioEffort
    ? undefined
    : (unfitName ?? effortLabel ?? (effortAwaited ? (heldChoice?.name ?? pendingEffort) : undefined));
  const quickShort = studioEffort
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

  // A held pick of another harness's model: the chip names it, with its effort (the typed one, else
  // the model's own default level) and a fork mark (ModelPicker), as the next message runs it.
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
  const pickerFork: ModelPickerProps["fork"] = forks
    ? {
        targets: targetSet,
        hold: (target, name) => hold({ harness: target, ...(name ? { name } : {}) }),
        ...(held
          ? {
              held: {
                harness: held.harness,
                ...(held.model ? { model: held.model } : {}),
                ...(held.effort ? { effort: held.effort } : {}),
                ...(held.fast ? { fast: true } : {}),
                name: held.name ?? heldEntry?.name ?? heldCatalog?.name ?? held.harness,
              },
            }
          : {}),
      }
    : undefined;
  // The chip's logo, name and effort, made once from the model it names (chipFace.ts): a held pick
  // of another harness's model names that model with its level; else the model this chat runs, or
  // will start on, with this chat's level.
  const chipMark = chipHarness;
  const chipFace = held
    ? faceFor(held.model, heldName ?? held.harness, held.harness, heldDetail ? { detail: heldDetail } : {})
    : faceFor(named.id, modelName ?? t(PICKER_LABELS.model), chipMark, {
        ...(quickDetail ? { detail: quickDetail } : {}),
        ...(quickShort ? { detailShort: quickShort } : {}),
        ...(unfitNote ? { detailUnfit: unfitNote } : {}),
      });
  // A New Tab on a Mac whose acpmux names no default (only the built-in Chief and UniiChat) starts
  // on no agent (newTabStart): its chip is Add harness, as with none installed.
  const unpickedNewTab = onNewTab && !harness && listedNoDefault(snapshot.catalog);
  const picksModel =
    !!cloudServed ||
    (!unpickedNewTab &&
      (snapshot.catalog.length > 0 ||
        Boolean(harness) ||
        Boolean(pickerCatalog?.harnesses.length && !harnessesListed)));
  const chips = (
    <div className="acpmux-chips">
      {claudeConnect.card}
      {picksModel ? (
        <ModelPicker
          catalog={pickerEntries}
          harness={harness}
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
          {...(setupStrip ? { setup: setupStrip.strip } : {})}
          efforts={efforts}
          effort={currentEffort}
          recents={recents}
          onLand={(pickedModel) => land(pickedModel)}
          onEffort={(value) => {
            pending.current = undefined;
            if (effort) onEffort(effort.id, value);
          }}
          onHarness={pickHarness}
          {...(pickerFork ? { fork: pickerFork } : {})}
          {...(profiles ? { profiles } : {})}
          onCombo={combo}
          onHarnessHint={onHarnessHint}
          onHarnessEnable={onHarnessEnable}
          onAddAgent={addAgent}
          {...(onCloud ? { addAgentLabel: t("composer.cloudSetUpMore") } : {})}
          onSetUpPick={setUpPick}
          harnessFixed={forks}
          // On Cloud this Mac's sign-in says nothing: the machine runs on a connection that serves Cloud. A
          // family with none lists as signed out, and its button runs Cloud's own set up (cloudPickerEntries.ts).
          {...(cloudSetUpNeeded
            ? {
                signedOut: pickableSignedOut(cloudSetUpNeeded, summary),
                onLogIn: (_harness: string, family: string) => {
                  const brand = family === "codex" ? CODEX_CONNECT_BRAND : CLAUDE_CONNECT_BRAND;
                  if (claudeConnect.row?.brands.includes(brand)) claudeConnect.row.onConnect(brand);
                  else cloudFamilies.setUp(family);
                },
              }
            : signIn
              ? { signedOut: pickableSignedOut(signIn.signedOut, summary), onLogIn: signIn.logIn }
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
          // Studio's look already draws the effort as its own chip (studioEffort below), so a profile's
          // separate reasoning menu would draw a second one beside it ("Medium Medium").
          quick={
            reasoningMenu && (held || switching || (reasoningMenu === "separate" && studioEffort))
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
        // No harness installed (Leo 2026-10-14): the chip itself adds one, a plain button styled as
        // the model chip, with no menu and no chevron. Before acpmux answers, nothing shows.
        harnessesListed &&
        onAddAgent && (
          <span className="acpmux-picker acpmux-model" data-chip-icon="off">
            <button type="button" className="acpmux-picker-button acpmux-add-harness" onClick={onAddAgent}>
              <span className="acpmux-model-name">{t("composer.addHarness")}</span>
            </button>
          </span>
        )
      )}
      {studioEffort && (
        <EffortPicker
          label={t(PICKER_LABELS.effort)}
          efforts={studioEffort.levels}
          {...(studioEffort.current ? { current: studioEffort.current } : {})}
          onPick={studioEffort.onPick}
          defaulted={effortDefaulted}
          chevron={<ChevronIcon />}
          {...(effortShort ? { short: effortShort } : {})}
          {...(studioEffort.slider ? { slider: true, sliderStyle: reasoningSliderStyle } : {})}
        />
      )}
      {/* With no harness installed (the Add harness chip above) there is nothing to set a mode for:
          the start mode, its highest-level fallback and the inert "Mode" placeholder are the chips'
          catalog fallback's, a harness acpmux does not have, so the row shows none of them. While
          acpmux has not listed its harnesses yet, `picksModel` holds and the placeholder keeps its
          place (#24517). */}
      {picksModel && accessModes.length === 0 && startMode && startModeName && pendingAccessModes.length === 0 && (
        <PendingMode
          label={startModeName}
          modeId={shownStart?.modeId}
          icon={pendingMenu?.rows.find((row) => row.id === shownStart?.modeId)?.icon}
        />
      )}
      {(accessModes.length > 0 || pendingAccessModes.length > 0) && (
        <AccessMenu
          label={t(PICKER_LABELS.mode)}
          modes={accessModes.length > 0 ? accessModes : pendingAccessModes}
          current={
            (cloudAsking ? undefined : planFace ? planFace.id : mode?.id) ??
            (pendingAccessModes.length > 0 ? shownStart?.modeId : undefined)
          }
          {...(planFace && !cloudAsking ? { offMenu: planFace } : {})}
          sessionId={summary?.sessionId}
          warning={t(PICKER_LABELS.fullAccessWarning)}
          managed={fullAccessManaged}
          managedReason={t(PICKER_LABELS.fullAccessManaged)}
          help={t(PICKER_LABELS.modeHelp)}
          refusedReason={t(PICKER_LABELS.modeRefused)}
          approvesAll={summary?.enforcement?.policy === "approve-all"}
          onMode={(modeId) => onMode(modeId, chipHarness)}
          {...(pendingMenu
            ? { heading: t(pendingMenu.heading ?? PICKER_LABELS.mode), numbered: pendingMenu.numbered }
            : {})}
        />
      )}
      {showPlan && plan && (
        // Its right-click menu names both modes; the current one is disabled (cx-2lm4).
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
              onSelect: () => void settle(() => onMode(lastMode.current.mode ?? modes[0]?.id ?? plan.id)),
            },
          ]}
        >
          <PlanToggle
            planning={planning}
            label={planning ? t(PICKER_LABELS.plan) : t(PICKER_LABELS.build)}
            onToggle={() => onMode(planning ? (lastMode.current.mode ?? modes[0]?.id ?? plan.id) : plan.id)}
          />
        </ContextMenu>
      )}
      {/* A custom harness's other settings: each config option no chip above owns, picked like the
          effort level. Codex's collaboration mode stays on its command/mode paths. */}
      {/* A chat still opening, or starting another harness, carries its last session's options
          (another chat's recap and suggestions switches), so Options waits for this chat's own. */}
      <AgentOptionsMenu
        options={opening || snapshot.switching?.phase === "starting" ? [] : extraOptions}
        managed={fullAccessManaged}
        managedReason={t(PICKER_LABELS.fullAccessManaged)}
        onPick={(configId, value) => sendOption(configId, value)}
      />
    </div>
  );
  return chips;
}

/// No start mode to name: the access chip holds its place as "Mode" (a borrowed answer's face).
const MODE_PLACEHOLDER: KeptStartMode = { modeId: "", borrowed: true };

/// The mode a chat will start in, before it reports its modes: the access chip's face (AccessMenu),
/// inert until the session's own replaces it in place. `modeId` is read from storage: only a
/// string names a mode that may skip approvals.
function PendingMode({ label, modeId, icon }: { label: string; modeId?: unknown; icon?: ModeIconName }) {
  const warning = typeof modeId === "string" && unrestricted(modeId) ? " acpmux-unrestricted" : "";
  return (
    <span className={`acpmux-mode acpmux-access acpmux-chip-pending${warning}`} aria-hidden="true">
      <span className="acpmux-picker-button acpmux-access-trigger">
        <ModeIcon modeId={modeId} icon={icon} />
        <span className="acpmux-mode-text" data-fit-part="access" data-fit-forms="full">
          {label}
        </span>
        <ChevronIcon />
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

function AccessMenu({
  label,
  modes,
  current,
  sessionId,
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
  /// A mode the chat can run that the menu does not list (Plan, which the + menu toggles): the chip
  /// names it while `current` is its id, and every listed mode is a pick that leaves it.
  offMenu?: ModeChoice;
  sessionId?: string;
  warning: string;
  /// Full access is managed off for this chat (`useFullAccessManaged`, this Mac's chats only).
  managed: boolean;
  managedReason: string;
  help: string;
  refusedReason: string;
  /// acpmux's policy for the chat answers every permission prompt (approve-all, `enforcement`), so
  /// the chat acts without asking whatever its harness mode is (cmux#27847).
  approvesAll?: boolean;
  onMode(modeId: string): void | Promise<unknown>;
  /// The harness menu's mode supplies the icon layout even though its explanatory heading is not drawn.
  heading?: string;
  /// Rows show their number keys, as Claude Code's mode menu does (the keys pick either way).
  numbered?: boolean;
}) {
  const t = useT();
  // On New Tab the menu opens down, with no key hints (newTabComposer.ts).
  const newTab = useContext(OnNewTab);
  const [open, setOpen] = useState(false);
  // Right-click and automation open it by its label (pickerOpeners.ts).
  const parked = useContext(ChatViewParked);
  useEffect(() => (parked ? undefined : registerPicker(label, () => setOpen(true))), [label, parked]);
  const modeShortcut = useShortcut(SHORTCUT_ACTIONS.composerSwitchMode);
  // A pick draws at once, until the session reports a mode: the picked one, or (once the agent
  // answered) any other than the one the pick left, which the agent runs instead (it mapped the
  // pick onto its own mode, or another window changed it). A pick kept until the session reported
  // exactly its id named a mode the chat never ran whenever the agent ran another.
  const [optimistic, setOptimistic] = useState<{
    sessionId?: string;
    modeId: string;
    from?: string;
    answered?: boolean;
  }>();
  const optimisticSettled =
    optimistic !== undefined &&
    (optimistic.sessionId !== sessionId ||
      optimistic.modeId === current ||
      (optimistic.answered === true && current !== optimistic.from));
  useEffect(() => {
    if (optimisticSettled) setOptimistic(undefined);
  }, [optimisticSettled]);
  const optimisticMode = optimistic && !optimisticSettled ? optimistic.modeId : undefined;
  // Modes the agent refused in this session (a company-managed Mac's Claude Code settings can
  // disable bypass mode): the chip goes back to the mode in force and their rows are disabled.
  const [refused, setRefused] = useState<{ sessionId?: string; ids: readonly string[] }>({ ids: [] });
  const refusedIds = refused.sessionId === sessionId ? refused.ids : [];
  // A set, so a row's check is not a pass over the refused list.
  const refusedSet = new Set(refusedIds);
  // MDM or a team policy keeps full access off (#23322, `managed`): its rows are disabled and say so.
  const blocked = (id: string) => refusedSet.has(id) || (managed && unrestricted(id));
  // A chat that has not reported its mode (one acpmux has not started) names none, not the first,
  // and every mode, the first included, is a pick.
  const value = optimisticMode ?? current ?? "";
  const valueIndex = modes.findIndex((choice) => choice.id === value);
  const reportedMode: ModeChoice | undefined = modes[valueIndex] ?? (offMenu?.id === value ? offMenu : undefined);
  // A harness mode that asks under a policy that answers every prompt (approve-all) acts without
  // asking: the chip says full access, not the harness's Manual (cmux#27847). The menu still marks
  // the harness's own mode, the one a pick changes.
  // Plan stops edits in the harness itself, not by asking: it keeps its own name.
  const answeredForYou = approvesAll && reportedMode !== undefined && !unrestricted(value) && !isPlan(value);
  const currentMode: ModeChoice | undefined = answeredForYou
    ? { id: value, name: t(PICKER_LABELS.approvesAll), icon: "shield-alert" }
    : reportedMode;
  const fullAccess = answeredForYou || unrestricted(value);
  // The label holds the room of the longest name a pick can show (composerLocation.css draws it
  // unseen under the shown one), so picking another mode never resizes the chip: the model chip
  // beside it stays where it is (Leo, cmux#53226: "the model picker doesn't move around and stuff
  // when i select cloud, change modes and stuff"). A wider mode at 400 px took the row's room, and
  // the row's fit shortened the model's level to "Med" to make it.
  const widest = [...modes.map((choice) => choice.name), offMenu?.name, currentMode?.name].reduce<string>(
    (longest, name) => (name && name.length > longest.length ? name : longest),
    "",
  );
  const pick = (next: string) => {
    if (blocked(next)) return;
    const pick = { sessionId, modeId: next, from: current };
    setOptimistic(pick);
    setOpen(false);
    void settle(() => onMode(next)).then((applied) => {
      if (applied) {
        setOptimistic((pending) => (pending === pick ? { ...pick, answered: true } : pending));
        return;
      }
      setOptimistic((pending) => (pending?.modeId === next ? undefined : pending));
      setRefused((old) => ({
        sessionId,
        ids: [...(old.sessionId === sessionId ? old.ids : []), next],
      }));
    });
  };
  const tooltip = answeredForYou
    ? `${label}: ${currentMode?.name ?? label}\n${t(PICKER_LABELS.approvesAllDetail, { mode: reportedMode.name })}\n${help}`
    : `${label}: ${currentMode?.name ?? label}\n${help}`;
  // A numbered menu (Claude Code's) draws no icon column, as Claude Code's mode menu does; the
  // button keeps the mode's symbol.
  const iconless = numbered && heading !== undefined;
  // Past MENU_WINDOW_AT modes (an agent reports as many as it has) only the rows near the menu's
  // viewport draw (menuWindow.ts).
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
      name={choice.name}
      icon={choice.icon}
      badge={choice.recommended ? badge : undefined}
      detail={
        managed && unrestricted(choice.id)
          ? // Managed off outranks an earlier refusal: the organization's bound is the reason now.
            managedReason
          : refusedSet.has(choice.id)
            ? refusedReason
            : choice.description || unrestricted(choice.id)
              ? (choice.description ?? warning)
              : undefined
      }
      disabled={blocked(choice.id)}
      shortcut={numbered && !newTab && index < 9 ? String(index + 1) : undefined}
      iconless={iconless}
      {...(size === undefined ? {} : { place: index + 1, size })}
    />
  );
  // Nothing left to pick (every other mode refused): a plain label, never a dead menu.
  if (
    refusedIds.length > 0 &&
    // A full-access row managed off, the current one included, keeps the menu: it stays, disabled
    // and saying why (reviews 37 and 48).
    modes.every((choice) => !(managed && unrestricted(choice.id)) && (choice.id === value || refusedSet.has(choice.id)))
  ) {
    return (
      <span
        className={`acpmux-mode acpmux-access acpmux-access-fixed${fullAccess ? " acpmux-unrestricted" : ""}`}
        data-fit-title={currentMode?.name ?? label}
        data-fit-title-unit="access"
        /* tooltip-allow: the chip is its shield alone; the tooltip says what it is and why it is fixed */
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
      // A narrow row shows the glyph alone; the row's fit names the mode in a tooltip then (composerRowFit.ts).
      data-fit-title={currentMode?.name ?? label}
      data-fit-title-unit="access"
    >
      <Menu open={open} onOpenChange={setOpen}>
        <MenuButton
          className="acpmux-picker-button acpmux-access-trigger"
          label={label}
          /* tooltip-allow: the chip is its shield alone; the tooltip names the mode and what the control is */
          {...tooltipProps(tooltip, modeShortcut)}
          aria-haspopup="menu"
        >
          <ModeIcon modeId={value} icon={currentMode?.icon} />
          <span className="acpmux-mode-text" data-fit-part="access" data-fit-forms="full" data-widest={widest}>
            {currentMode?.name ?? label}
          </span>
          <ChevronIcon />
        </MenuButton>
        <MenuPopup
          side={newTab ? "bottom" : "top"}
          align="start"
          className="acpmux-access-menu"
          // ui-allow: 1 to 9 pick the mode in that place while the menu is open, as in Claude's mode menu.
          onKeyDown={(event) => {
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

/// A mode row before it is measured (a name, and a description under some).
const ACCESS_ROW_ESTIMATE = 36;

/// One mode row. Its props are values, so a row draws again only when its own mode changes.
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
  /// Claude Code's Recommended badge, on the recommended mode.
  badge?: string;
  /// The line under the name: why it is disabled, or the mode's description.
  detail?: string;
  disabled: boolean;
  shortcut?: string;
  iconless: boolean;
  /** In a windowed menu: the row's place among all the modes, and their count. */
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

/// The context ring's looks (experiment `context-ring-look`), in the ring's 14-unit viewBox.
const CONTEXT_RING_LOOKS: Record<
  "track" | "arc" | "percent" | "fill-quiet",
  { radius: number; width: number; trackOpacity: number; usedStroke: string; usedOpacity: number; roundEnds: boolean }
> = {
  // Shipped: the remaining share at half the used arc's ink, flat ends, so the circle is one gauge.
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

/// The composer's ring for `summary` as it is now: a usage update renders this ring alone, never
/// the composer around it (liveSummary.ts).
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

/// How much of the context window the session has used, as a neutral ring that fills. Resting the pointer
/// on it, or focusing it, shows the context card with no click (ContextCard.tsx; Leo 2026-10-21,
/// after Claude's and Codex's): the share and tokens used, the window as a stacked bar, and
/// Details ›, which opens Session Info's Context section. A click pins the card until a press
/// outside; Escape closes it however it opened. Tab from the ring moves into the card's buttons,
/// and Tab past them goes on to what follows the ring. The ring itself never takes a hover pill
/// (contextCard.css). With `plan` (`agentPane.composerRing` is "planUsage") and a limit the harness
/// reported, the ring draws the plan window closest to its cap instead and its card is the plan
/// usage popover (PlanUsageCard.tsx); with none reported it stays on the context, never a 0%.
/// A new reading eases the arc to it (useRingMotion); opening or switching to a chat shows its own.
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
  /// The chat the reading is of: a new chat's ring shows its value at once, with no ease from the last.
  chat?: string;
  used?: number;
  size?: number;
  /// Tokens the agent took before the conversation; the card splits it out when known.
  setup?: number;
  /// When the chat's prompt cache lapses (unix ms, from acpmux); the card counts down to it.
  cacheExpiresAt?: number;
  /// The clock the cache countdown reads (the gallery pins it).
  now?: () => number;
  /// Claude Code's /context (`summary.contextBreakdown`): its categories replace the bar and parts.
  breakdown?: unknown;
  /// Opens Session Info at its Context section; the card shows Details › only with it.
  onOpenDetails?(): void;
  /// Sends the agent's /compact; the card shows Compact conversation above Details only with it.
  onCompact?(): void;
  /// A turn or a compaction is running: the row stays in place, disabled.
  compactDisabled?: boolean;
  /// The ring shows the account's plan usage: its limits (acpmux `usageLimits`) and the chat's
  /// harness family, which names the usage page.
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
  // As Claude desktop's: a small ring with the share used drawn over its track as an arc from
  // twelve o'clock; never a pie and never a spinner. Leo (2026-11-03) read the faint-track arc at 68%
  // as a loading spinner, so the shipped look (`track`) draws the remaining share as a clearly visible
  // track with flat arc ends: the whole circle reads as one gauge with no gap. At rest the ring is
  // still; a new reading in the same chat eases the arc to it (useRingMotion).
  const look = experimentArm(contextRingLook);
  const ring = CONTEXT_RING_LOOKS[look];
  const arcRadius = ring.radius;
  const meter = useRingMotion(chat, planShown ? "plan" : contextKnown ? "context" : undefined, fraction);
  const counts = meter.motion !== "ease-number-jumps" && meter.motion !== "instant";
  const parked = useContext(ChatViewParked);
  useEffect(() => {
    // Keep the automation path truthful too: before the first usage report the ring is
    // intentionally inert, so opening it by label must not reveal an empty 0% card.
    if (parked) return;
    const unregister = registerPicker(t("context.title"), () => {
      if (known) setPinned(true);
    });
    return unregister;
  }, [known, t, parked]);
  useEffect(() => {
    // Usage can disappear when a session resets: no pinned card over a stale reading.
    if (!known) closeCard();
  }, [closeCard, known]);
  useEffect(() => {
    // Escape closes the card however it opened (hover, keyboard focus or a click), and takes the
    // press, so it doesn't also reach the composer.
    if (!shown) return;
    const onKey = (event: KeyboardEvent) => {
      if (event.key !== "Escape") return;
      event.preventDefault();
      event.stopPropagation();
      // Focus in the card goes back to the ring, before the card closes (the ring's focus would
      // open it again otherwise).
      if (card.current?.contains(document.activeElement)) trigger.current?.focus();
      closeCard();
    };
    document.addEventListener("keydown", onKey, true);
    return () => document.removeEventListener("keydown", onKey, true);
  }, [shown, closeCard]);
  useEffect(() => {
    // A pinned card goes on a press outside the ring and the card. The card is its outer element,
    // so a press on its padding is inside.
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
  /// Leaves the card forward: to whatever the page tabs to after the ring, and the card closes.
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
  // Tab inside the open card: Shift-Tab off its first button goes back to the ring, Tab off its
  // last goes on past the ring. A document listener, as Escape's, since the card is a portal.
  const tabFromCard = useRef<(event: KeyboardEvent) => void>(() => {});
  tabFromCard.current = (event) => {
    if (event.key !== "Tab") return;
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
  };
  useEffect(() => {
    if (!shown) return;
    const onKey = (event: KeyboardEvent) => tabFromCard.current(event);
    document.addEventListener("keydown", onKey, true);
    return () => document.removeEventListener("keydown", onKey, true);
  }, [shown]);
  return (
    // Before any usage the inert ring has no tooltip (Lucas 2026-11-11); once usage is known the card shows.
    <span ref={wrapper} className="acpmux-picker acpmux-context">
      <button
        ref={trigger}
        type="button"
        className="acpmux-context-ring"
        data-menu={t("context.title")}
        aria-label={label}
        // tooltip-allow: unknown usage has no hover card; explain the empty ring without inventing a percentage.
        {...(known ? {} : tooltipProps(label, ringShortcut))}
        aria-haspopup="dialog"
        aria-expanded={shown}
        // Before the first usage report there is nothing to show: the ring keeps its place, off.
        // aria-disabled, not disabled: a disabled button gets no contextmenu in WebKit, and its
        // right-click (UsageRingMenu) must still hide it or switch it to plan usage (Leo
        // 2026-11-04: "i want to be able to right click disable it"). The click stays inert.
        aria-disabled={known ? undefined : true}
        {...hover.trigger}
        onClick={() => {
          if (known) setPinned((was) => !was);
        }}
        onKeyDown={(event) => {
          // Tab goes into the open card (it sits in a portal, out of the page's tab order).
          if (event.key !== "Tab" || event.shiftKey || !shown) return;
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
              // Its dash is the share used, from the eased --acpmux-ring-used (contextRingMotion.css).
              pathLength={1}
              transform="rotate(-90 7 7)"
            />
          )}
        </svg>
      </button>
      {look === "percent" && known && (
        // The percent counts with the arc (the ::before reads the same eased number), except in the
        // arms that compare it jumping.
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
        anchor={shown ? trigger.current : null}
        // AnchoredCard makes it the shared glass hover card (ui-tooltip ui-card ui-glass).
        className={`acpmux-context-card acpmux-context-pop${planShown ? " acpmux-plan-pop" : breakdown ? " acpmux-context-pop--breakdown" : " acpmux-context-pop--compact"}`}
        side="top"
        interactive
        ariaLabel={planShown ? t("planUsage.title") : t("context.title")}
        popupRef={card}
        hoverBridgeId={hover.card["data-cmux-hover-bridge"]}
        // On the card's outer element, so its padding counts as inside the card.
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

/// The context ring's eased reading (Leo, 2026-11-07, of a compaction: "I feel like that should,
/// like, play a cute little, like, eased animation that goes down"). The share is one registered
/// number, --acpmux-ring-used, on the ring and its caption; a CSS transition eases it, so a reading
/// mid-way starts from what is drawn (contextRingMotion.css). The two are keyed by the chat and what the ring reads, and the
/// key turns to that pair only once it has a reading: opening a chat, switching to one, the first
/// report, or switching between context and plan usage mounts them at the value, with nothing to
/// ease from. A reading that goes away (a session reset) holds the last drawn share, so the next
/// one eases from there.
function useRingMotion(chat: string | undefined, source: "context" | "plan" | undefined, fraction: number) {
  const motion = experimentArm(contextRingMotion);
  const reading = source && `${chat ?? ""}:${source}`;
  const held = useRef<{ key: string; fraction: number } | undefined>(undefined);
  // During render, so the first render with a reading already carries its key and value.
  if (reading) held.current = { key: reading, fraction };
  else if (held.current && !held.current.key.startsWith(`${chat ?? ""}:`)) held.current = undefined;
  const key = held.current?.key ?? "none";
  const shown = held.current?.fraction ?? 0;
  const style = { "--acpmux-ring-used": shown } as React.CSSProperties;
  return { key, motion, style };
}

/// A pick that returns "keep" leaves the menu open (e.g. a row that expands the menu).
export type Section = { title?: string; choices: Choice[]; current?: string; onPick(id: string): void | "keep" };

/// The first section's current row, which a windowed menu opens at.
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

/// A button that opens a menu above the composer: a select-only combobox, so
/// focus stays on the button, which names the active option. Each section is
/// a group with a check on its current choice; arrows move, Enter, Space or a
/// click picks, and Escape, a click elsewhere or focus leaving the pane closes.
/// The Plan and Build toggle: a click, or its shortcut (Toggle Plan Mode, composerControls.ts),
/// flips it; the tooltip names the mode it is in and the key.
function PlanToggle({ planning, label, onToggle }: { planning: boolean; label: string; onToggle(): void }) {
  const shortcut = useShortcut(SHORTCUT_ACTIONS.composerTogglePlan);
  // An effect event always calls the latest onToggle, so the shortcut registers once per mount.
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
  /// The keycaps of the shortcut that opens it, shown after the tooltip (shortcuts.ts).
  shortcut?: string | undefined;
  onOpen?: () => void;
  /// The highlighted row ends in the Return keycap and its choice's `verb` (the + menu). Off: no hint.
  returnHint?: boolean;
  /// Where the menu opens: over the button (a composer's bar at the bottom of its pane), or under it (New Tab's +).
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
  // Past MENU_WINDOW_AT rows (the host's catalog rows are not bounded) only the rows near the
  // menu's viewport draw (menuWindow.ts).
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
  // One pick function for every row, so a row does not draw again when the menu's model rebuilds.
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
          // Pointer closes return to the opener (the prompt). If an action deliberately focuses a
          // different field, Menu's focusAfterClose detects that and leaves it there; keeping the
          // shared policy here also preserves prompt focus when a native capture is cancelled.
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

/// A + menu row before it is measured (one line of title and description).
const PICKER_ROW_ESTIMATE = 32;

/// A row draws again only when its own choice changes (by value: a rebuilt menu model makes new
/// choice objects, and new icon elements, for rows that did not change) or it becomes the current one.
type PickerRowProps = {
  choice: Choice;
  section: number;
  current: boolean;
  warnUnrestricted: boolean;
  returnHint: boolean;
  pick(section: number, id: string): void;
  /** In a windowed menu: the row's place among all its rows, and their count. */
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
        // Drawn on every row and shown on the highlighted one only (styles.css), so moving the
        // highlight re-renders nothing. Decoration: the row's name is what a screen reader reads.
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
  const keys = Object.keys(left);
  return keys.length === Object.keys(right).length && keys.every((key) => left[key] === right[key]);
}

// Composer icons (a 16px grid drawn at 18px, stroke in currentColor).
function Icon({
  children,
  size = 18,
  shield,
  modeIcon,
}: {
  children: React.ReactNode;
  size?: number;
  shield?: string;
  modeIcon?: ModeIconName;
}) {
  return (
    <svg
      className="acpmux-icon"
      data-shield={shield}
      data-mode-icon={modeIcon}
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
/** Full access: the shield with an exclamation mark, drawn in the warning color by its row. */
export const ShieldIcon = ({ shield, modeIcon }: { shield?: string; modeIcon?: ModeIconName }) => (
  <Icon shield={shield} modeIcon={modeIcon}>
    <path d={SHIELD} />
    <path d="M8 5.2v3.3" />
    <circle cx="8" cy="10.9" r=".35" fill="currentColor" />
  </Icon>
);
/** A mode that asks first (Claude's default and plan, Codex read-only): the shield with a check. */
const ShieldCheckIcon = ({ shield }: { shield?: string }) => (
  <Icon shield={shield}>
    <path d={SHIELD} />
    <path d="m5.9 8.1 1.5 1.5 2.8-2.9" />
  </Icon>
);
/** A mode that acts without asking within its limits (accept edits, Codex auto, Claude's don't
 * ask): the plain shield. */
const ShieldPlainIcon = ({ shield }: { shield?: string }) => (
  <Icon shield={shield}>
    <path d={SHIELD} />
  </Icon>
);
/** One shield family for the permission mode, the same on the trigger and in the menu: the mark
 * inside the shield carries the risk (compact-composer verdict, 2026-10-14). The svg itself
 * carries data-shield, with no wrapper: it stays the trigger's first child, as the lock was, so
 * the trailing-chevron rules (`.acpmux-icon:last-child`) never restyle it. */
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
/** Codex's approval icons (its own menu's): a raised hand for Ask for approval, a terminal prompt in
 * a shield for Approve for me, the shield with "!" for Full access. */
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
/** A mode's symbol: the harness's own icon for it when its menu draws one, else the shield family. */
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
export const ChevronRightIcon = () => (
  <Icon>
    <path d="m6.25 4.25 3.5 3.75-3.5 3.75" />
  </Icon>
);
/// 16px in the model menu's search; the + menu draws it at its items' 18px.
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
/** The folder menu's Use path row: the folder chip's own folder outline. */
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
/** Stop: a plain outline square with the mic's stroke, Claude Code desktop's, never a disc. */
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

/// Level names the pane writes itself, whatever the agent calls them ("Xhigh" reads Extra High).
/// The signed-out harnesses the picker blocks: never the one a started chat runs on, whose session
/// already signed in (a stale or wrong health row must not lock the person out of their chat).
function pickableSignedOut(
  signedOut: Readonly<Record<string, string>>,
  summary: AcpmuxSnapshot["summary"],
): Readonly<Record<string, string>> {
  const running = summary?.sessionId ? summary.harness : undefined;
  if (!running || !(running in signedOut)) return signedOut;
  const { [running]: _running, ...rest } = signedOut;
  return rest;
}

/// A level's short name in a narrow controls row: "Med" for Medium.
const SHORT_LEVEL_KEYS: Record<string, StringKey> = {
  low: "effort.short.low",
  medium: "effort.short.medium",
  high: "effort.short.high",
  xhigh: "effort.short.xhigh",
  max: "effort.short.max",
};

/// The short name of a level the pane names `name` ("Medium" -> "Med"); `name` when it is no level.
function shortLevelName(name: string, t: (key: StringKey) => string): string {
  const id = Object.keys(SHORT_LEVEL_KEYS).find((level) => LEVEL_KEYS[level] && t(LEVEL_KEYS[level]!) === name);
  return id ? t(SHORT_LEVEL_KEYS[id]!) : name;
}

/// The name of the level `value` when the running model's row does not list it: the pane's own name
/// for a level it knows, else the agent's. None for no value, the agent's default or Ultracode.
function levelName(
  options: readonly { value: string; name?: string | null }[],
  value: string | undefined,
  t: (key: StringKey) => string,
): string | undefined {
  if (!value || isDefaultChoice({ id: value }) || value === "ultracode" || value === "ultrathink") return undefined;
  const key = LEVEL_KEYS[value];
  return key ? t(key) : options.find((option) => option.value === value)?.name || undefined;
}

/// A level's short name for a narrow controls row, whole words only: its own ("Med" for Medium),
/// else, for a level of several words ("Medium Fast"), its first word's ("Med"). Undefined when the
/// level has none shorter than its name.
function shortLevel(choice: Choice, t: (key: StringKey) => string): string | undefined {
  const key = SHORT_LEVEL_KEYS[choice.id];
  if (key) return t(key);
  const first = choice.name.trim().split(/\s+/)[0] ?? "";
  if (first.length < 3 || first === choice.name.trim()) return undefined;
  return shortLevelName(first, t);
}

/// A setup's strip in the model menu and the name its chip draws while it runs.
function setupView(setup: HarnessSetup, t: ReturnType<typeof useT>): { strip: QuickSetup; chip: string } {
  const harness = setup.pick.name;
  const cancel = { label: t("picker.setup.cancel"), run: clearHarnessSetup };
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
          actions: [{ label: t("harnesses.signIn"), run: signInHarnessSetup }, cancel],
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
          // Plain words for a dropped network or a terminal-only hint ("--force"): first-run finding 6.
          detail: phase.reason
            ? (plainInstallFailure(phase.reason, t) ?? phase.reason)
            : t(phase.reasonKey ?? "harnesses.commandFailed"),
          busy: false,
          actions: [
            // retry-prompt-ok: runs the harness's install (and its sign-in) again, a command with side effects.
            { label: t("picker.tryAgain"), run: retryHarnessSetup },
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
            { label: t("picker.setup.dismiss"), run: clearHarnessSetup },
          ],
        },
        chip: text,
      };
    }
  }
}
