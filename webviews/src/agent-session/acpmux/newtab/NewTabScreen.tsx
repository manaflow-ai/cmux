import { SignInContext, isHarnessUnsigned, shortUnsignedBrand, useSignIn } from "../signIn";
import { openAccountsSwitcher, openAddAccount } from "../pickerOpeners";
import { openModelSettings } from "../links";
import { UnsignedTopStrip } from "../UnsignedTopStrip";
import { runResumed, submitResumed } from "../composer/resumedSend";
import type { ExtraFolderControl } from "../extraFolders";
import { authBlocksSend, authText, canSessionLogin, useSessionAuth, authLoginText, authParty } from "../sessionAuth";
import { useWebSwapHold } from "../../../pages/shared/useWebSwapHold";
import { WEB_SWAP_KEPT_TEXT } from "../../../pages/shared/webSwap";
import { agentKey } from "../../shared/agentKey";
import { watchFocusVisible } from "../focusVisibleMark";
import React, {
  startTransition,
  useCallback,
  useEffect,
  useEffectEvent,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  useSyncExternalStore,
  useInsertionEffect,
} from "react";
import { Button } from "../../../ui/Button";
import { Tooltip } from "../../../ui/Tooltip";
import { useScrollEdges } from "../../../ui/scrollEdges";
import { MODIFIER_KEYS, useKeyStyleSettings, useListKeys } from "../../../ui/useListKeys";
import type { ConnectKind } from "../environments";
import { githubFolder, githubFolderRepo, isCloneFolder } from "../githubRepos";
import { LocalCloneStart, type HeldCloneDraft } from "../localCloneStart";
import { useSendAfterCheckout } from "../sendAfterCheckout";
import { cloudRepositoryPick, cloudV2ChipFolder } from "../sourcePickerModel";
import type { CloudMachine } from "../cloudMachines";
import { cloudStartEnvironment } from "../cloudEnvironmentChoice";
import { CloudChatHint } from "../CloudChatHint";
import { isActive, type Dictation, type DictationField } from "../dictation";
import { FOCUS_LOCATION_EVENT } from "../newTabModel";
import { acpmuxPerf } from "../perf";
import type { AcpmuxSnapshot } from "../model";
import { EMPTY_OMNIBAR, stepSelection, type OmnibarContext } from "../omnibar";
import { ComposerContext } from "../ComposerContext";
import { OnNewTab } from "../newTabComposer";
import type { Project } from "../ProjectChooser";
import {
  firstProject,
  homePath,
  isAgentHome,
  projectLabel,
  sessionMark,
  isTemporaryFolder,
  SessionsBy,
  FolderRecency,
} from "../sessionList";
import { leaders } from "../leads";
import { WorktreeFailure } from "../startFolder";
import { NewProjectName, NewProjectFailure } from "./NewProjectName";
import { NewProjectUnsupported } from "./newProjectUnsupported";
import type { NewTabBootPendingSubmit } from "./boot";
import { emptyFolderLabel } from "../composerContextModel";
import { writeBootChromeCache } from "./bootChromeCache";
import { activeNewTabBoot, handOffNewTabBoot } from "./bootHandoff";
import {
  awaitProjectPreview,
  forgetProjectPreview,
  newProjectPrompt,
  projectNameFrom,
  projectSlug,
} from "./newProject";
import { BrowseFailure } from "../BrowseFailure";
import { browseFailureMessage } from "../browseFailureModel";
import { BROWSE_BUSY, type BrowseRequest, type BrowseResult } from "../browseProject";
import { errorMessage, isStartCancelled, knownRefusalText, startErrorMessage } from "../transportErrors";
import { logStartFailure, startFailureCause, startFailureCode } from "../startFailure";
import type { SavedEnvironment, SavedEnvironmentHost } from "../environments";
import { sandboxFailureKey, type RunMode, type RunModeRows } from "../sandboxRun";
import { SavedEnvironmentPanel } from "../SavedEnvironmentPanel";
import { useSavedEnvironments } from "./savedEnvironments";
import {
  inlineTokenIds,
  placeInline,
  withoutInlineTokens,
  type ComposerAttachment,
  type DroppedKind,
  type KnownPaths,
} from "../attachments";
import { composerCommand } from "../cmuxCommands";
import { shownResumeReference } from "../resumeCommand";
import { appTryMessage } from "../appTryCommand";
import { customizeMessage, newChatRunsElsewhere } from "../customizeCommand";
import type { UploadResult } from "../cloudUploads";
import { AttachmentStrip } from "../composer/attachmentIntake";
import { backspacedAttachment, useAttachmentIntake, useSendWhenAttached } from "../composer/attachmentIntakeModel";
import { usePastedChips } from "../composer/pastedChips";
import { DropOverlay } from "../composer/DropOverlay";
import { AllChatsList } from "./AllChatsList";
import { type LoadChatsPage } from "./allChatsListModel";
import { ChatCards } from "./ChatCards";
import { ClosedList } from "./ClosedList";
import { NowPlayingPlayer } from "./NowPlayingPlayer";
import { NewTabWidgets } from "./NewTabWidgets";
import { type NowPlayingCommand } from "./nowPlayingPlayerModel";
import { ArrowUpIcon } from "../ComposerPickers";
import { cloudV2On } from "../cloudV2";
import { includedAsk, useCloudInference } from "../cloudV2Inference";
import { Spinner } from "../conversation/icons";
import { useNewTabChipPick, useNewTabStart } from "./chipDefaults";
import { useChipPick } from "../lastPick";
import { holdCloudAgentPick } from "../cloudAgentPick";
import type { ChatStartPick } from "../chatStartPick";
import { useDeviceChats } from "./deviceChats";
import { listingWanted, omnibarFolders, omnibarFolder, pickedFolderPath } from "./launchRows";
import { type CompleteFolder, useFolderListing } from "./omnibarReads";
import { useRecentlyClosed } from "./recentlyClosed";
import { initialRecentProject } from "./recentProject";
import { startedProjectChoices, cloudPickChoices, rememberCloudPick, rememberStartedProject } from "./startedProject";
import { callNative } from "../callNative";
import {
  canonicalAddress,
  defaultSelection,
  isAddress,
  pairingLinkRefused,
  inlineCompletion,
  needsYouCards,
  profileRows,
  screenRows,
  searchWords,
  shellEntry,
  shortHost,
  type ScreenRow,
  pageChatCards,
  exactMatch,
  returnRow,
  attachedRows,
  commandRows,
} from "./screenModel";
import { SuggestionGlyph } from "./RowGlyph";
import { rowGlyphName } from "./rowGlyphNames";
import { Icon } from "../icons/Icon";
import { useNoEntryMotion } from "./noEntryMotion";
import { EnvironmentCard, SuggestionsCard } from "./StageCards";
import { type NewTabTranslate, useNt } from "./strings";
import { DEFAULT_NEW_TAB_TEMPLATE, screenSections, screenTemplate, type ScreenTemplate } from "./templates";
import { useT } from "../i18n";
import { sendsHeldForHost } from "../sendWhenReady";
import { composerPlusRegistry, composerPlusSearchExtensions } from "../composerPlusRegistry";
import { ComposerPlusMenu } from "../ComposerPlusMenu";
import { ChromeArea } from "../../../ui/HideableChrome";
import { Popover } from "../../../ui/Popover";
import { suggestionsAnchor } from "./suggestionsAnchor";
import { useComposerLift } from "./useComposerLift";
import { PromptFocusProvider } from "../promptFocus";
import { tabsToComposer } from "../composerFocus";
import { useComposerChrome } from "../composerChromeModel";
import { useComposerSettings } from "../composerSettings";
import { MarkdownField, type MarkdownFieldHandle } from "../MarkdownField";
import { useInlineAttachments } from "../composer/inlineAttachments";
import { ComposerFoot } from "../ComposerFoot";
import { useRowFit } from "../composerRowFit";
import { useMenuPressGuard } from "../menuPressGuard";
import { useMinuteClock } from "../clock";
import { usePasteAnywhere } from "../composer/pasteAnywhere";
import { focusRoute } from "../../../ui/focusRoute";
import { HelpSheet } from "../HelpSheet";
import { SlashMenu } from "../SlashMenu";
import { useEmojiCompletion } from "../composer/useEmojiCompletion";
import { fillPrompt, refreshSavedPrompts, savedPromptCommands, useSavedPrompts, wordEnd } from "../savedPrompts";
import { NEW_TAB_STASH } from "../composer/draftStash";
import { StashedChip } from "../composer/StashedChip";
import { isStashKey, useDraftStash } from "../composer/useDraftStash";
import { ComposerListAnchor, ComposerListLayer } from "../backdropLayer";
import { mentionQuery } from "../mentionMenuModel";
import { toolMentionsIn, slashMenuCommands } from "../toolMentions";
import { withFolderCommands, folderChats } from "./folderCommands";
import {
  applyCommand,
  insertsText,
  returnPicks,
  shownName,
  slashMatches,
  useSlashNames,
  withSkillDollars,
  type SlashCommand,
  type SlashTrigger,
  matchCommands,
  usesCommand,
} from "../slashCommands";
import { useNewTabCommand, type NewTabCommandActions } from "./useNewTabCommand";
import { useNewTabBarWrap } from "./barWrap";
import { useHarnessesListed } from "../catalog";
import { agentName } from "../agents";
import { type NewTabStartFailure, StartFailure } from "./StartFailure";
import { openHarnessesPage } from "../harnesses/harnessesPage";
import { openAppLink, settingsLink } from "../links";
import type { SuggestionOrder } from "./suggestionOrder";
import { newTabComposerTrailingGapArm } from "./composerGap.experiment";
import { newTabIconColumnArm } from "./iconColumn.experiment";
import { elementBox, reportToastAvoidance } from "../toastAvoidance";
import { reportInputReadyWhenFocused } from "./inputReady";
import { useSteadyRows } from "./useSteadyRows";
import { rememberNewChatPlace } from "../lastNewChatPlace";
import { KeyHint } from "../../../ui/KeyHint";
import type { EvacuateState } from "../place/placeModel";
import type { ComputerUsePlace } from "../computerUse/computerUseState";
import { useReleaseFlag } from "../../../experiments/releaseFlags";

/// A prompt stays in the page (the tab becomes the chat).
/// Browser picks navigate the page's own tab by default; `beside` opens a new tab where links go
/// (Option-Return, Option- or Cmd-click on a row, as in Chrome's omnibox).
export type NewTabOpenHow = { beside?: boolean };

export type NewTabScreenActions = NewTabCommandActions & {
  /// Setup can start the pending chat with its new harness, keeping this draft.
  onSetup?(continueWith: (harness: string) => void): void;
  /// Enter on a prompt: a chat with `harness` in `cwd` (the page's picked project).
  /// `model`: the chip's model. `noProject`: no folder picked.
  /// `attachments`: pasted or dropped files (composer/attachmentIntake.tsx), sent with the first prompt.
  /// `saved`: a saved environment; `cwd` is its folder, even if the tab's own; with `peer` (SSH machine) a folder there.
  onAsk(
    harness: string,
    text: string,
    cwd?: string,
    model?: string,
    noProject?: boolean,
    attachments?: ComposerAttachment[],
    saved?: { peer?: string; cloudEnvironment?: string },
  ): unknown;
  /// An address the field or a row opens. Without `how` it navigates this page's own tab (Return, as in a
  /// browser's new tab: Lawrence 2026-11-11); `how.beside` (Option-Return, Option- or Cmd-click) opens a new tab.
  onOpen(url: string, how?: NewTabOpenHow): void;
  /// Open in Profile…'s pick (Lawrence 2026-11-05): `url` in browser profile `id`.
  onOpenInProfile?(url: string, id: string, how?: NewTabOpenHow): void;
  /// Open in New Profile: `url` in a new profile named `name` (else the host's default).
  onOpenInNewProfile?(url: string, name?: string): void;
  /// A web search for `text`, placed like ``onOpen``.
  onSearch(text: string, how?: NewTabOpenHow): void;
  /// Enter in shell mode (`!` first): the page becomes a chat in its folder running `command`.
  onShell(command: string): void;
  /// True: `text` may not start a chat in `place` now (`@computer-use` while Computer Use is not ready,
  /// or a chat off this Mac: App.tsx `holdsForComputerUseSetup`); the pane opened setup or said why.
  /// Asked on the key press or click itself, before any wait or creation, so that gesture still opens
  /// setup and the prompt stays (CMUX-682).
  /// `late`: the send resumed after a wait: hold and say why only.
  holdsSend?(text: string, place: ComputerUsePlace, late?: boolean): boolean;
  /// A chat's last command list from acpmux (direct.ts `sessionCommands`): the `/` menu lists the
  /// newest chat's in its folder until its own deferred chat answers.
  readChatCommands?(sessionId: string): Promise<SlashCommand[]>;
  onJump(target: "tab" | "workspace" | "closed", id: string): void;
  /// A Commands palette action row (`omnibar.actions`): the host runs it as the palette would (`app.action`).
  onAction?(id: string): void;
  onOpenSession(sessionId: string): void;
  /// A device chat card (acpmux chat index): the host's Open Chat path.
  onOpenChat?(key: string): void | Promise<unknown>;
  /// Open in terminal from an All chats row's right-click menu.
  onOpenChatInTerminal?(key: string): void;
  /// Compress or Decompress Chat: acpmux's cold archive (`_acpmux/cold_archive`). Rejects with acpmux's
  /// refusal (chat under way), which the page shows.
  onColdArchive?(sessionId: string, archived: boolean): Promise<unknown>;
  /// The chat cards' place and Evacuate menu rows (newtab/ChatCards.tsx); omitted where the page can't ask the app.
  onPlace?(sessionId: string, mode: "local" | "cloud" | "auto"): void;
  onEvacuate?(sessions?: readonly string[]): void;
  /// The running Evacuate and its Cancel (place/EvacuateControl.tsx).
  evacuate?: EvacuateState;
  onCancelEvacuate?(): void;
  onBringBack?(sessions?: readonly string[]): void;
  onViewChat?(key: string): void;
  /// One page of All chats (`chats.page`); without it no All chats list.
  loadChatsPage?: LoadChatsPage;
  /// Host `folder.complete`: subfolders of a typed absolute folder.
  completeFolder?: CompleteFolder;
  onShowAll(): void;
  /// The + menu's Search chats and Search pages (PLUS_SEARCH_ACTIONS); rejects when the app refuses,
  /// and the page says so. Without it both rows are left out.
  onPlusCommand?(id: string): Promise<unknown>;
  onInputReady?(token: string): void;
  /// First user input reached the page (the host recycles only untouched pages, R81).
  onTouched?(): void;
  /// The host's name for the machine the page and its chat run on, for the location row.
  machineName?: string;
  /// Preview features on: the location row's computer is the environment picker (ComposerContext).
  environments?: boolean;
  /// The environment picker's New environment: the host's SSH and cmux Cloud connect flows.
  onConnect?(kind: ConnectKind): void;
  /// The machine list opened, and every few seconds while open: the host rereads acpmux's machines (`_acpmux/status`).
  onRefreshMachines?(): void;
  /// With `environments`, New Worktree: the host makes a worktree of `cwd`; resolves to the chat's
  /// start folder (startFolder.tsx newWorktree), rejects with the host's reason.
  onNewWorktree?(cwd: string, github?: { repo: string; candidates: string[] }): Promise<string | undefined>;
  onCloneRepository?(url: string): Promise<string>;
  /// With `environments`, the host's saved environments (`environment.list/save/remove`) for the
  /// picker and Create environment.
  savedEnvironments?: SavedEnvironmentHost;
  /// New terminal / New browser tab (cx-ag5.7): the host replaces this tab with a blank one.
  onCreate?(kind: "terminal" | "browser", folder?: string): unknown;
  /// Now Playing player controls (`nowPlaying.command`); without it no player.
  onNowPlaying?(command: NowPlayingCommand): void;
  /// With `environments`, Run as (Persistent or Sandboxed, hq#3367); in Sandboxed, Enter hands the
  /// prompt to `onSandbox` instead of starting a chat.
  runMode?: RunModeRows;
  /// True when the send started, false when nothing did (empty prompt, already sent), or a refusal
  /// code the page shows (attachments, an agent a sandbox can't run).
  onSandbox?(harness: string, text: string, attachments: ComposerAttachment[]): boolean | string;
  /// Cloud mode (cloudRun.ts): Enter hands prompt, folder and model to `onCloud`, which opens the chat
  /// on a Cloud machine; a string is a refusal shown over the box.
  onCloud?(
    harness: string,
    text: string,
    cwd: string | undefined,
    model: string | undefined,
    attachments: ComposerAttachment[],
  ): boolean | string;
  /// Cloud send status (CloudStartView), shown over the box while Cloud is the mode.
  cloudStatus?: React.ReactNode;
  /// A Cloud start is out: the box is inert until it ends, since the tab closes when the chat opens
  /// and later edits would be lost.
  cloudStarting?: boolean;
  /// The page leaves with an unsent draft: handed over so the replacing view keeps it (Sandboxed run's chat view).
  onLeaveDraft?(text: string, attachments: ComposerAttachment[]): void;
  /// The chat view's composer stood in while the host failed before its handshake: its typed text,
  /// taken once as this page's draft on return.
  takeDraft?(): { text: string; attachments: ComposerAttachment[] } | undefined;
  startNotice?: React.ReactNode;
  /// New Cloud Chat (palette) is pending: once Run as is offered, the page takes it (this call) and picks Cloud.
  cloudPick?(): void;
  /// The one-time Cloud hint (cloudChatHintModel.ts) is due: shown over the strip while Cloud isn't
  /// the mode; its Use Cloud is this page's Cloud pick.
  cloudHint?: { onClose(): void };
};

/// The agent's model, effort and speed chip (App's composer chips) for the prompt's agent and project.
export type NewTabChips = React.ComponentType<{
  snapshot: AcpmuxSnapshot;
  cwd?: string;
  onAddAgent?(): void;
}>;

type Props = NewTabScreenActions & {
  snapshot: AcpmuxSnapshot;
  omnibar?: OmnibarContext;
  /// The tab's origin (URL or folder): in the field, selected.
  location?: string;
  lastAgent?: string;
  home?: string;
  /// The host's project folders (`project.list` and the page's list), so a removed folder never becomes
  /// the start project. Absent or empty (not loaded): every local chat folder counts; `null`: none does.
  knownProjects?: readonly string[] | null;
  inputToken?: string;
  now?: number;
  /// The tab's inherited folder: where the project picker starts.
  cwd?: string;
  /// Where a prompt with no pick starts (the host's start folder, private in a fresh workspace); the
  /// chip names it, not the inherited `cwd` (nxdog91 F0).
  startCwd?: string;
  /// True until the host handshake answers: `startCwd` unknown, so the chip names the inherited project
  /// (where the handshake starts the chat), not none.
  startPending?: boolean;
  /// Prompt changed: `text` and what Enter would start (chip's agent in the chat's folder; no target for
  /// a saved environment, no project or a shell command). The pane warms that agent (newChatPrewarm.ts).
  onPromptTyped?(text: string, target?: { harness?: string; cwd?: string }): void;
  /// A Mac project was picked on the page (folder chip, widget card, Choose Folder, new worktree): handed
  /// to the host on that click so Cloud can copy it (cloud.startChat copies only the pane's own folders,
  /// AgentPaneHandOff); the sending Return keeps its own gesture.
  onProjectPicked?(cwd: string): void;
  /// The project the page shows now (none: no folder): the Cloud options are remembered per project.
  onProjectShown?(project: string | undefined): void;
  onCloudMachinePicked?(machine: CloudMachine | undefined, peer?: string | null): void;
  /// The machine acpmux lists that the person last picked for a new chat (lastNewChatPlace.ts, cmux#46019):
  /// the page starts there until a place is picked.
  startMachine?: string;
  /// The chat a split left (Cmd+D, Cmd+Shift+D; newTabModel `startAs`, chatStartPick.ts): the page starts on its
  /// agent, model and place, as that chat did, instead of the last pick. Never remembered.
  startAs?: ChatStartPick;
  /// True until this daemon connection has listed chats (`listedSessions`) while none is known: the recent
  /// project may still come, so the folder chip holds its place.
  chatsPending?: boolean;
  /// The app's copy of the last started chat's project (newtab/startedProject.ts; this run's copy wins):
  /// where a folderless tab starts, before the newest chat's folder (which agents move).
  startedProject?: string;
  /// Chats start on another machine (newTabModel `startsRemote`): a picked folder is that machine's,
  /// never this Mac's next default.
  startsRemote?: boolean;
  /// The app's copy of the last Cloud chat's folder (newtab/startedProject.ts; this run's copy wins):
  /// where a Cloud page starts, kept across launches.
  cloudStartedProject?: string;
  /// The projects the picker offers (App's newTabProjects).
  projects?: Project[];
  /// The host's folder panel; resolves with the folder picked, if any.
  onBrowseProject?(request?: BrowseRequest): Promise<BrowseResult>;
  /// New Project (newProject.ts): acpmux makes folder `name` with an empty git repo; resolves with it.
  onNewProject?(name: string): Promise<string>;
  initialNewProject?: boolean;
  /// The new chat's extra folders, in its folder menu (ComposerContext `extraFolders`).
  extraFolders?: ExtraFolderControl;
  chips?: NewTabChips;
  /// Lazily load the harness's real commands in a deferred chat.
  onCommands?(harness: string, cwd?: string): void;
  /// False: the field doesn't take the keyboard on appearing (Cmd-L gave it to the omnibar); Cmd-L still
  /// focuses it when the page shows no omnibar.
  focusField?: boolean;
  /// Screen template (newtab/templates.ts); Minimal when unset.
  template?: ScreenTemplate;
  /// Row ranking under the field (screenModel.ts SuggestionOrder); unset is default.
  suggestionOrder?: SuggestionOrder;
  /// False: Show All Chats on New Tab is off (`sidebar.showChats`): recent chats show where the template
  /// would list All chats.
  allChats?: boolean;
  /// An extension's slot over the composer (NewTabAppSlot.tsx, `tabs.newTabApp`), in its own room
  /// (screen.css `.nt-above-room`); never replaces or covers the composer.
  above?: React.ReactNode;
  /// Buttons before Send, such as the dictation mic (DictationMic).
  accessory?: React.ReactNode;
  /// Why dictation did not run (DictationNotice), under the field.
  notice?: React.ReactNode;
  /// Where dictation writes: the field, while the screen shows.
  dictationField?: React.MutableRefObject<DictationField | null>;
  /// A dictation session awaits words: the empty field reads "Listening…" in italic.
  dictating?: boolean;
  /// While dictating, Send (or Return) ends the session and sends once its last words land: the one send
  /// (Leo 2026-11-05: "The dictate button has its own send button. We don't need that.").
  dictation?: Dictation;
  /// On this Mac: paths of dropped or pasted files, so a folder or file no prompt block takes goes with
  /// the first prompt as a link (the page has no upload).
  localPaths?(kind: DroppedKind, files: File[], gestureAt?: number): Promise<KnownPaths | undefined>;
  /// Saves files from the plus menu when the session has no chat upload yet.
  upload?(files: File[]): Promise<UploadResult>;
  /// A start failed after the page became the chat (queued harness start, screenActions.ts): the page
  /// returns and shows the failure with Retry, as for a start failing while shown (App.tsx `startLeftNewTab`).
  startFailure?: Omit<NewTabStartFailure, "retry">;
};

/// `/`, `/Users`, a home folder: never a chat's start folder (AgentPaneStartFolders drops them).
function homeOrAbove(cwd: string | undefined): boolean {
  return !cwd || /^\/(?:(?:Users|home)(?:\/[^/]+)?)?\/?$/.test(cwd);
}

/// Writes a ref the component doesn't own: the React Compiler refuses direct writes to a prop or hook
/// value and leaves the component uncompiled.
function assignRef<T>(ref: { current: T }, value: T): void {
  ref.current = value;
}

/// Runs `send` with `ended` set, for a finished dictation session. Outside the component: a `try` with
/// no `catch` leaves it uncompiled by the React Compiler, and an uncompiled NewTabScreen rerendered
/// every child per key (typing lag, Lawrence 2026-11-19).
function withDictationEnded(ended: { current: boolean }, send: () => void): void {
  ended.current = true;
  try {
    send();
  } finally {
    ended.current = false;
  }
}

/// Host chips, redrawn only when props change: the screen renders per key, and the chips rendered with
/// it, about 2 ms a key on cmux21 (typing lag, Lawrence 2026-11-19).
const ChipsSlot = React.memo(function ChipsSlot({
  chips: Chips,
  ...chipProps
}: React.ComponentProps<NewTabChips> & { chips: NewTabChips }) {
  return <Chips {...chipProps} />;
});

/// How long the folder chip holds its place for a daemon that hasn't listed chats.
const RESERVE_MS = 2_000;
const NO_DEVICE_CHATS: ReturnType<typeof useDeviceChats> = [];
/// Stable empties for the composer's lists: a new `[]` per render rebuilt its machine and folder lists
/// from every listed chat.
const NO_PEERS: string[] = [];
const NO_PROJECTS: Project[] = [];

/// New tab screen, variant B (plans/cmux-next/new-tab.md): project and model pickers on top, then one
/// field that reads a `!` shell command, an address, or a prompt for the picked agent (R86). Address
/// and open-tab rows show only when relevant (cx-e2aa); recent chats are cards. Keys typed anywhere go to the field.
export function NewTabScreen(props: Props) {
  const nt = useNt();
  // Shown or opened content appears at once; exits keep their fades (noEntryMotion.ts).
  useNoEntryMotion();
  const { snapshot, omnibar = EMPTY_OMNIBAR, location, lastAgent, home, now, inputToken } = props;
  // NewTabPage resolves the host's unset template, but stay safe when mounted directly (gallery,
  // tests, embedders): the default is Minimal, not the retired stage.
  const template: ScreenTemplate = props.template ?? screenTemplate(DEFAULT_NEW_TAB_TEMPLATE);
  const sections = screenSections(template);
  // Minimal (Leo 2026-10-20: "only do the composer for the default") is the composer alone, near the
  // window's middle, no widgets (Lawrence 2026-11-09: "remove widgets completely"). Other layouts draw
  // the project card, quick actions and recent chats.
  const minimal = template === "minimal";
  // Claude Code desktop's new-session page (templates.ts stage): composer at the foot, environment and
  // suggestions cards above.
  const stage = sections.stage;
  const [carried] = useState(() => props.takeDraft?.());
  /// Return or Send was refused because the agent is signed out (first-run findings row 5: silent
  /// failure). The note over the field then leads with what to do first.
  const [signInAsked, setSignInAsked] = useState(false);
  // A host location is literal text, not Markdown (paths can contain `_`, `*`, `[`); a carried draft is
  // already serialized Markdown, attachment tokens included.
  const [untouchedText, setUntouchedText] = useState(() =>
    (location ?? "").replace(/[!-/:-@[-`{-~]/g, "\\$&").replace(/\r\n?|\n/g, "\\\n"),
  );
  const [text, setText] = useState(carried?.text || untouchedText);
  const textRef = useRef(text);
  // New Project chosen: the send creates the folder first (askInNewProject). `name` is what the person
  // typed, else the prompt's (projectNameFrom).
  const [newProject, setNewProject] = useState<{ name?: string } | undefined>(() =>
    props.initialNewProject ? {} : undefined,
  );
  const [newProjectError, setNewProjectError] = useState<{ reason?: string }>();
  const newProjectPending = useRef(false);
  const newProjectMade = useRef<{ name: string; folder: string }>(undefined);
  const originalLocation = useRef((location ?? "").replace(/\r\n?/g, "\n"));
  const [commandActive, setCommandActive] = useState(0);
  /// The `/word` where the arrows chose a row: Return picks it while word and list stay.
  const [commandArrowedAt, setCommandArrowedAt] = useState<string>();
  /// The `@word` at the prompt's caret (MarkdownField `mentionWord`, any paragraph) and the draft it was
  /// read on. For another draft (set from outside, or none read): the word the text ends in.
  const [promptMention, setPromptMention] = useState<{ text: string; query: string | undefined }>();
  const [commandDismissed, setCommandDismissed] = useState<string>();
  /// The `/word` the caret ends (MarkdownField `onSlash`), as in the chat composer.
  const [commandTrigger, setCommandTrigger] = useState<SlashTrigger>();
  const requestedCommands = useRef<string | undefined>(undefined);
  // The location stays a suggestion until edited: no rows.
  const [touched, setTouched] = useState(Boolean(carried?.text));
  // Highlighted row by rowKey (NO_ROW: none, so Enter is the prompt's). A key, not an index: host tabs
  // or pages can reorder rows under it.
  const [selected, setSelected] = useState<string | undefined>(undefined);
  /// Shell mode: the field holds a command (`!` shown as a glyph); Enter runs it in a chat.
  const [shell, setShell] = useState(false);
  /// Open in Profile…: the field searches browser profiles to open `url` in; `text` is restored when the
  /// search ends (Escape, or Backspace in an empty field).
  const [profilePick, setProfilePick] = useState<{ url: string; text: string }>();
  /// A dictation session runs: Send ends it and sends (submit).
  const listening = !shell && props.dictation !== undefined && isActive(props.dictation.state);
  const [seeded, setProject] = useState(props.cwd && !isAgentHome(props.cwd) ? props.cwd : undefined);
  // A tab with no project of its own (none, home, or a private agent-home folder) and no host start
  // folder starts on the most recent project (Leo 2026-10-18), until a pick.
  const [picked, setPicked] = useState(false);
  // No folder (Leo 2026-10-18): no project or start folder until a folder pick.
  const [none, setNone] = useState(false);
  // Another machine acpmux lists, picked in the location row: the chat starts there (screenActions
  // onAsk `peer`), in a folder on it once picked.
  const [machine, setMachine] = useState<{ peer: string; folder?: string }>();
  const [cloudFolderWaiting, setCloudFolderWaiting] = useState(false);
  const [localGitHubPick, setLocalGitHubPick] = useState<{ name: string; cwd?: string }>();
  // A GitHub repo picked with This Mac is only a chip choice until Return: its local checkout (cloned
  // if missing) starts then, never at the pick (cmux#53226). `deferredGitHub` keeps local folders whose
  // remote names it. `heldAsk` is the ask Return held for choice `choice` (`projectChoice`), replayed
  // unchanged (harness, model, words) in the folder `heldReady` names once the checkout lands; a newer
  // choice drops it.
  const deferredGitHub = useRef<{ repo: string; candidates: string[] }>(undefined);
  const heldAsk = useRef<{ choice: number; ask: (folder: string) => void }>(undefined);
  /// The held ask's prompt, shown with the clone as its first step while it waits (LocalCloneStart, cmux#76281): it
  /// left the composer on Return. A checkout that does not land puts it back (`giveBackClone`).
  const [heldClone, setHeldClone] = useState<HeldCloneDraft>();
  const heldCloneRef = useRef<HeldCloneDraft | undefined>(undefined);
  const showHeldClone = (draft: HeldCloneDraft | undefined) => {
    heldCloneRef.current = draft;
    setHeldClone(draft);
  };
  const giveBackClone = () => {
    const held = heldCloneRef.current;
    if (!held) return;
    showHeldClone(undefined);
    if (!(field.current?.value() ?? "").trim()) field.current?.type(held.text);
  };
  // Latest askChat, so the held ask runs with the page as it is after the checkout lands.
  const askChatRef = useRef<(agent: string, prompt: string, cwd?: string, model?: string) => boolean | void>(
    () => undefined,
  );
  const [heldReady, setHeldReady] = useState<string>();
  /// A place was picked on this page (machine, folder, New project, run mode): the last pick's or
  /// daemon default's machine (`startMachine`) no longer replaces it, even if acpmux updates later.
  const placePicked = useRef(false);
  const appliedStartMachine = useRef<string | undefined>(undefined);
  const pickPeerForCloud = (peer: string | undefined) =>
    props.onCloudMachinePicked?.(undefined, peer && snapshot.peerKinds?.[peer] === "ssh" ? null : peer);
  const pickInitialPeerForCloud = useEffectEvent(pickPeerForCloud);
  // A split from a chat starts where that chat runs (`startAs`), not on the last pick's machine.
  const startsAsPlaced = props.startAs?.place !== undefined;
  useEffect(() => {
    if (placePicked.current || startsAsPlaced) return;
    const next = props.startMachine;
    if (next === appliedStartMachine.current) return;
    appliedStartMachine.current = next;
    setMachine(next ? { peer: next } : undefined);
    pickInitialPeerForCloud(next);
  }, [props.startMachine, startsAsPlaced]);
  const folderless = !props.cwd || props.cwd === home || isAgentHome(props.cwd);
  // A temporary folder (tab beside a scratch chat or terminal in /tmp, also proposed as start folder)
  // yields to the last-used folder when known (cmux#49610). With none known it stays: a project can
  // live under /tmp.
  const temporary = !picked && (props.startCwd ? isTemporaryFolder(props.startCwd) : isTemporaryFolder(props.cwd));
  const mayStartRecent = !picked && (folderless || temporary) && (!props.startCwd || temporary);
  // This Mac's chat folders, newest first, maintained incrementally (sessionList.ts `FolderRecency`):
  // a working chat moves its folder up without re-sorting all chats.
  const [recency] = useState(() => new FolderRecency());
  const recentFolders = useMemo(() => recency.of(snapshot.sessions), [recency, snapshot.sessions]);
  const candidate = useMemo(
    () => (mayStartRecent ? firstProject(recentFolders, home, props.knownProjects) : undefined),
    [mayStartRecent, recentFolders, home, props.knownProjects],
  );
  // Decided once at mount (Leo 2026-10-19: the first frame showed "Choose folder", then flipped): the
  // newest in the chats the page has, else the newest a page of this run heard (newtab/recentProject.ts).
  // The first one found stays, so chats updating elsewhere don't move the chip while typing.
  const [latched, setLatched] = useState<string | undefined>(() =>
    mayStartRecent ? initialRecentProject(snapshot.sessions, home, props.knownProjects) : undefined,
  );
  // Before the host's project list lands a chat folder counts; after, one it doesn't list (removed,
  // deleted) gives way to the newest it lists.
  const known = props.knownProjects?.length ? props.knownProjects : undefined;
  // A dropped one gives way to the next known folder the list still has (a kept folder of this run,
  // cmux#51272), never a blank chip while chats are still to come.
  if (
    latched !== undefined &&
    (props.knownProjects === null || (known && !known.some((path) => path.replace(/(.)\/+$/, "$1") === latched)))
  )
    setLatched(initialRecentProject(snapshot.sessions, home, props.knownProjects));
  else if (latched === undefined && candidate !== undefined && (props.knownProjects === undefined || known))
    setLatched(candidate);
  // The project of the chat last picked and started beats the newest chat's folder (Leo 2026-10-21):
  // agent-started chats move that one. Not on another machine's page (no `home`), and only if the
  // host's project list still has it: this run's copy, else the app's (cmux#51272). Read once at mount.
  const [startedChoices] = useState(() => startedProjectChoices(props.startedProject));
  const started =
    mayStartRecent && home && startedChoices.length > 0
      ? firstProject(startedChoices, home, props.knownProjects)
      : undefined;
  const found = mayStartRecent ? (started ?? latched ?? candidate) : undefined;
  const startsRecent = mayStartRecent && (!temporary || found !== undefined);
  const recent = startsRecent ? found : undefined;
  // Nothing knows the recent project yet (first page of the run, daemon not yet listing chats): the chip
  // keeps its place but names nothing, not "Choose folder" then the project. After RESERVE_MS without a
  // daemon answer it shows as is.
  const pending = startsRecent && !none && recent === undefined && props.chatsPending === true;
  const [reserveOver, setReserveOver] = useState(false);
  useEffect(() => {
    if (!pending) return;
    const timer = setTimeout(() => setReserveOver(true), RESERVE_MS);
    return () => clearTimeout(timer);
  }, [pending]);
  const projectPending = pending && !reserveOver;
  const project = none ? undefined : (recent ?? seeded);
  const reportProject = useEffectEvent((shown: string | undefined) => props.onProjectShown?.(shown));
  useEffect(() => {
    reportProject(project);
  }, [project]);
  const field = useRef<MarkdownFieldHandle | null>(null);
  const shellEntryDraft = useRef<string | undefined>(undefined);
  useLayoutEffect(() => {
    const command = shellEntryDraft.current;
    if (command === undefined) return;
    shellEntryDraft.current = undefined;
    // A lone ! enters shell mode with the same empty controlled value. The editor already inserted !, so
    // its value effect doesn't run: remove the prefix after that edit, only on this transition, keeping
    // selection and undo history.
    if (field.current?.value() !== command) field.current?.reset(command);
  }, [shell]);
  // The field's handle once ready (`onReady`), kept as state: render must not read the `field` ref (that
  // keeps the screen out of the React Compiler).
  const [readyField, setReadyField] = useState<MarkdownFieldHandle | null>(null);
  const fieldReady = readyField !== null;
  const suppressAutoFocusOnce = useRef(false);
  const bootSwapEdited = useRef(false);
  const [pendingBootSubmit, setPendingBootSubmit] = useState<NewTabBootPendingSubmit | null>(null);
  const bootActionsRef = useRef({ edit: (_value: string) => {}, touch: () => {} });
  const fieldElement = () => field.current?.element() ?? null;
  const fieldText = () => {
    const fallback = textRef.current;
    return (
      field.current?.text() ?? {
        value: fallback,
        selectionStart: fallback.length,
        selectionEnd: fallback.length,
      }
    );
  };
  // Cmd-V anywhere outside a text field goes into the field, caret at the end, as in a chat
  // (composer/pasteAnywhere.ts; Leo 2026-10-22: "cmd v anywhere
  // in chat should put it in chat").
  usePasteAnywhere(() => {
    const input = field.current;
    if (!input || props.cloudStarting) return false;
    input.focus();
    input.setCaret(input.plainText().length);
    return true;
  });
  // A paste on the field (image, file, screenshot) and a file drop anywhere on the page stage
  // attachments, as in a chat composer (composer/attachmentIntake.tsx). `kind` (paste, drop, chooser)
  // decides whether they replace a selection (inlineAttachments.tsx `place`): only a paste does.
  const inlinePlace = useRef<
    | ((
        chips: readonly import("../composer/attachmentIntakeModel").PendingAttachment[],
        kind: DroppedKind | undefined,
      ) => void)
    | undefined
  >(undefined);
  const {
    attachments,
    setAttachments,
    pending: reading,
    originalFailures,
    originalUploads,
    unsettled,
    cancel,
    revive,
    attachError,
    drop,
    dropLanded,
    attach,
  } = useAttachmentIntake({
    place: (chips, kind) => inlinePlace.current?.(chips, kind),
    allowImages: snapshot.summary?.promptCapabilities?.image !== false,
    dropZone: () => fieldElement()?.closest(".acpmux-main") ?? null,
    dropTarget: () => fieldElement()?.closest(".nt-box") ?? null,
    dropField: () => field.current,
    locked: () => props.cloudStarting === true,
    // Shell mode is a terminal and takes no attachment: the paste stays text.
    pasteTarget: (target) => (!shell && fieldElement()?.contains(target) ? { uploads: false } : undefined),
    ...(props.upload ? { upload: props.upload } : {}),
    ...(props.localPaths ? { localPaths: props.localPaths } : {}),
  });
  const attachmentsRef = useRef<ComposerAttachment[]>(attachments);
  const pastedChips = usePastedChips(
    attachmentsRef,
    setAttachments,
    field,
    (file) => void attach([file], true, "paste"),
  );
  useEffect(() => {
    if (carried?.attachments.length) setAttachments(carried.attachments);
  }, [carried, setAttachments]);
  // Unlike a chat composer, the new tab waits for uploads too (#25191): the page goes when the chat
  // starts, so a streaming file has no next prompt. A video's read holds no send (Composer.tsx): the
  // chip goes as its path.
  const holdForAttachments = useSendWhenAttached(unsettled);
  /// Where the chat would start, as picked now (set below once every pick is read).
  const elsewhere = useRef(false);
  /// `/help`'s sheet, drawn where the `/` list draws (HelpSheet.tsx), as in the chat composer.
  const [helpOpen, setHelpOpen] = useState(false);
  const command = useNewTabCommand(
    text,
    setText,
    {
      ...props,
      onHelp: () => setHelpOpen(true),
      importSandboxed: props.importSandboxed || props.runMode?.mode === "sandboxed",
      startsElsewhere: () => elsewhere.current,
    },
    {
      attachments,
      setAttachments,
      pending: reading,
      cancel,
      cancelHeldSend: holdForAttachments.cancel,
    },
  );
  // Stash (composer/useDraftStash.ts), as in a chat composer: ⌃S sets the draft aside; on an empty
  // prompt it restores the newest. All New Tab pages share one stack that never enters a chat. The
  // opening location is a suggestion, never stashed.
  const stashChat = NEW_TAB_STASH;
  const readingRef = useRef(reading);
  const originalUploadsRef = useRef(originalUploads);
  const touchedRef = useRef(touched);
  // The committed render's, for the stash's callbacks (a ref written in render could hold one React discards).
  useLayoutEffect(() => {
    readingRef.current = reading;
    originalUploadsRef.current = originalUploads;
    touchedRef.current = touched;
  });
  const {
    stashed,
    unstash,
    toggle: toggleStash,
  } = useDraftStash(stashChat, {
    held: () => {
      const value = field.current?.value() ?? text;
      return { text: touchedRef.current ? value : "", attachments: attachmentsRef.current };
    },
    // A chip still loading, or an image original still uploading under its preview.
    loading: () => readingRef.current.length > 0 || originalUploadsRef.current.size > 0,
    clear: () => {
      if (!field.current?.type("")) setText("");
      attachmentsRef.current = [];
      setAttachments([]);
    },
    restore: (restoredText, restoredAttachments) => {
      touch();
      setTouched(true);
      const typed = field.current?.value() ?? text;
      const next = !typed.trim() || !touchedRef.current ? restoredText : `${restoredText}\n\n${typed}`;
      // The editor parses tokens as it takes the text: their chips are known first.
      attachmentsRef.current = [
        ...restoredAttachments,
        ...attachmentsRef.current.filter((chip) => !restoredAttachments.some((back) => back.id === chip.id)),
      ];
      setAttachments(attachmentsRef.current);
      if (!field.current?.type(next)) setText(next);
    },
    takeKeys: () => focusRoute(field.current, "person", "a stashed draft came back: the new chat field"),
  });
  // WEB-SWAP: a web update's reload would lose state-only data: the typed query (the location returns
  // with the page) and staged attachments (pages/shared/webSwap.ts).
  useWebSwapHold(
    text !== untouchedText || Boolean(carried?.text && text.trim())
      ? "newtab.draft"
      : attachments.length || reading.length
        ? "newtab.attachments"
        : null,
  );
  // The current draft, for `onLeaveDraft` when the page goes.
  const leaving = useRef({ text, attachments, typed: false, onLeaveDraft: props.onLeaveDraft });
  useEffect(
    () => () => {
      const draft = leaving.current;
      if ((draft.typed && draft.text.trim()) || draft.attachments.length)
        draft.onLeaveDraft?.(draft.text, draft.attachments);
    },
    [],
  );
  // The page a file drag covers with the drop overlay (composer/DropOverlay.tsx); drops land in the field.
  const [dropHost, setDropHost] = useState<Element | null>(null);
  useLayoutEffect(() => {
    const element = fieldElement();
    setDropHost(element ? (element.closest(".acpmux-main") ?? element.ownerDocument.body) : null);
  }, []);
  // The input card a file drag rings (composer/DropOverlay.tsx).
  const dropLandingTarget = () => fieldElement()?.closest(".nt-box") ?? null;
  const submitNow = useRef((_beside?: boolean, _heldForFiles?: boolean) => {});
  /// Cmd-Return: typed text goes to the agent whatever row leads. Declared before its layout-effect reader so React Compiler compiles NewTabScreen.
  const askNow = useRef(() => {});
  /// Set while the send a finished dictation session waited for goes (submit, below).
  const dictationEnded = useRef(false);
  /// Starts the chat on `harness` with the current draft (`model`: the chip's pick). Setup's
  /// continuation and a failed start's Retry: whatever began it (Return, New chat, Ask row), Retry asks
  /// the agent again, never re-routing the draft. A send resuming after a wait (`resumeSend`): its
  /// Computer Use hold only says why (`holdsSend`).
  const sendResuming = useRef(false);
  const resumeSend = <T,>(run: () => T): T => runResumed(sendResuming, run);
  /// retry-prompt-ok: a start's Retry resends the draft to the agent, a paid model request.
  const continueAfterSetup = useRef<(harness: string, model?: string, empty?: boolean) => void>(() => {});
  // One stable function for the screen's life: chips take it (Add harness); a new one per render
  // re-rendered them on each key. `onSetup` is read when it runs.
  const onSetup = useRef(props.onSetup);
  const openSetup = useCallback((empty = false) => {
    if (onSetup.current)
      onSetup.current((agent) => resumeSend(() => continueAfterSetup.current(agent, undefined, empty === true)));
    else if (!openHarnessesPage()) openAppLink(settingsLink("models"));
  }, []);
  const wholeSelection = useRef(false);
  const composing = useRef(false);
  const inputReported = useRef(false);
  const inputReadyReported = useRef<string | undefined>(undefined);
  // The App hands a new callback each render; the field must not retake the keyboard for it.
  const onInputReady = useRef(props.onInputReady);
  const focusOnShow = props.focusField !== false;
  const touch = () => {
    if (inputReported.current) return;
    inputReported.current = true;
    props.onTouched?.();
  };
  const agents = useMemo(
    () => snapshot.catalog.map((entry) => ({ id: entry.id, name: entry.name })),
    [snapshot.catalog],
  );
  // A saved environment picked names where the chat starts (askInEnvironment).
  // Saved Environments are cmux Cloud's: none while it is off by release flag.
  const cloudOn = useReleaseFlag("cloudRelease");
  const saved = useSavedEnvironments(props.environments && cloudOn ? props.savedEnvironments : undefined);
  const environment = saved.picked;
  // `/customize` changes this machine's cmux: refused when the chat starts elsewhere. Read when a
  // command runs, so the ref is written in an effect, never in render.
  const runsElsewhere = newChatRunsElsewhere({
    mode: props.runMode?.mode,
    machine: machine !== undefined,
    environmentKind: environment?.kind,
  });
  useLayoutEffect(() => {
    elsewhere.current = runsElsewhere;
  }, [runsElsewhere]);
  // WEB-SWAP: a reload also loses state-only picks: shell mode, folder or no folder, saved environment,
  // one being edited (pages/shared/webSwap.ts).
  const editingEnvironment = saved.on && saved.editing !== undefined;
  useWebSwapHold(shell || picked || none || environment || editingEnvironment || machine ? "newtab.choice" : null);
  // The project chip names the folder a prompt starts in (screenActions onAsk): a real pick, else the
  // host's start folder; never the inherited home ~ nor the private agent-home folder (cx-7fje0,
  // cx-nn3e). Before the host handshake names the start folder, a tab inheriting a project names it
  // (the handshake starts its chat there), so the first frame shows it.
  const cloudModeNow = props.runMode?.mode === "cloud";
  // A folder picked here is the pick even once the host made it the tab's own (`props.cwd`): with Cloud picked the
  // host grants the pick without moving the start folder, and the chip named the pick while the send took the
  // start folder of before (a click on "scratch" started the chat in the folder picked earlier).
  const localAskFolder = none
    ? undefined
    : project && (project !== props.cwd || (picked && cloudModeNow))
      ? project
      : (props.startCwd ?? (props.startPending && !folderless && !homeOrAbove(props.cwd) ? props.cwd : undefined));
  const cloudMode = props.runMode?.mode === "cloud";
  // A This Mac folder picked here goes to Cloud as itself (projected or copied, granted on pick), as
  // does a GitHub checkout (cmux#55104); never the tab's inherited folder (cmux#53226), which goes as
  // its GitHub repository if it is a checkout. A GitHub repo picked here stays that repo, checkout
  // included: Cloud clones it (cmux#53226).
  // With nothing picked, Cloud starts in the last pick as it was: Cloud's own last start, else the last
  // chat folder (`started`), a This Mac folder as itself, never its GitHub origin nor No folder
  // (cmux#53226). An unpicked inherited folder still goes as none: it once went as a 23 GB copy (#53186).
  // This run's copy, then the app's (`cloudStartedProject`).
  const [cloudRemembered] = useState(() => cloudPickChoices(props.cloudStartedProject));
  // A remembered This Mac folder counts only while the host's project list has it (removed or deleted
  // gives way to the next pick, then `started`, cmux#51272); a GitHub repo stays.
  const cloudKnown = cloudRemembered.find(
    (folder) => isCloneFolder(folder) || firstProject([folder], undefined, props.knownProjects) !== undefined,
  );
  const cloudDefault = !picked && !none ? (cloudKnown ?? started) : undefined;
  // The default is the earlier pick: the host grants it here too so the Cloud start can copy it.
  const grantDefault = useRef(props.onProjectPicked);
  useLayoutEffect(() => {
    grantDefault.current = props.onProjectPicked;
  });
  const cloudDefaultHere =
    cloudMode && cloudDefault !== undefined && !isCloneFolder(cloudDefault)
      ? cloudDefault
      : cloudMode && !picked && !none && !homeOrAbove(localAskFolder) && !isAgentHome(localAskFolder)
        ? cloudV2ChipFolder(cloudV2On(snapshot.catalog), localAskFolder)
        : undefined;
  // The host can grant only while Cloud is offered (PaneBody passes onProjectPicked then): a Cloud
  // offered after mount grants the default then.
  const canGrantDefault = props.onProjectPicked !== undefined;
  useEffect(() => {
    if (cloudDefaultHere && canGrantDefault) grantDefault.current?.(cloudDefaultHere);
  }, [cloudDefaultHere, canGrantDefault]);
  // This Mac's checkout of a picked GitHub repo (`localGitHubPick`) counts as that repo's pick: Cloud
  // clones the repo, never copies the checkout (cmux#53226).
  const checkedOutRepo = project !== undefined && localGitHubPick?.cwd === project;
  // The checkout a Cloud pick carried as its repository (pickRunMode), for the way back to This Mac.
  const cloudCarried = useRef<{ cwd: string; name: string }>(undefined);
  // This Mac's folder choice when Cloud was picked, and the folder Cloud started on (pickRunMode).
  const localBeforeCloud = useRef<{
    picked: boolean;
    none: boolean;
    seeded: string | undefined;
    cloud: string | undefined;
  }>(undefined);
  const pickedHereFolder =
    picked && project !== undefined && localAskFolder === project && !isCloneFolder(project) && !checkedOutRepo
      ? project
      : undefined;
  // Cloud v2: the chip's folder goes as itself with no pick here too (sourcePickerModel.ts cloudV2ChipFolder).
  const cloudChipFolder =
    !checkedOutRepo && !homeOrAbove(localAskFolder) && !isAgentHome(localAskFolder)
      ? cloudV2ChipFolder(cloudV2On(snapshot.catalog), localAskFolder)
      : undefined;
  const cloudFolder =
    cloudDefault ??
    pickedHereFolder ??
    cloudChipFolder ??
    cloudRepositoryPick(
      localAskFolder,
      (localGitHubPick?.cwd === localAskFolder ? localGitHubPick?.name : undefined) ??
        props.projects?.find((candidate) => candidate.cwd === localAskFolder)?.repo?.github,
    ) ??
    (picked && project !== undefined && localAskFolder === project ? project : undefined);
  const askFolder = cloudMode ? cloudFolder : isCloneFolder(localAskFolder) ? undefined : localAskFolder;
  // A GitHub repo picked with This Mac, not yet checked out: the chip names it, Return checks it out.
  const pendingGitHubFolder = !cloudMode && githubFolderRepo(localAskFolder) ? localAskFolder : undefined;
  // Where chip picks (harness, model, slash list) start the chat: a real pick, else the chip's folder.
  // Never the inherited folder alone: with No folder, a fresh workspace's `~` made a Codex pick start
  // in home, which the pane refuses ("This folder is outside the folders this pane may use",
  // cmux#40938). No folder sends none; the host uses its own start folder.
  const chatFolder = environment ? (environment.kind === "local" ? environment.folder : undefined) : askFolder;
  // The environment card checks the chip's folder, else the tab's own project (never home ~ or an
  // inherited private agent-home).
  const envFolder = none
    ? undefined
    : (askFolder ?? (props.cwd && !folderless && !homeOrAbove(props.cwd) ? props.cwd : undefined));
  // The start the folder chip shows (none, pending, or a folder), first frame to final (perf.ts
  // noteStartState, read by scripts/cmux-next/new-pane-start-state-bench.py).
  const startShown = none ? "none" : projectPending ? "pending" : (askFolder ?? "");
  // Every commit, a string compare: an adopt that keeps the screen mounted is measured again too.
  useEffect(() => acpmuxPerf.noteStartState(`newTab:${startShown}`), [startShown]);
  // Each folder choice takes a number; a worktree reply applies only while its choice is latest.
  const projectChoice = useRef(0);
  // A GitHub repository carries over to Cloud; a This Mac folder path cannot.
  /// `remember` false: the start a split took from its chat (`startAs`), not the person's pick.
  const pickRunMode = (mode: RunMode, remember = true): void => {
    placePicked.current = true;
    const carried = cloudCarried.current;
    cloudCarried.current = undefined;
    // This Mac's folder from before Cloud: read once, cleared on any pick but Cloud.
    const before = localBeforeCloud.current;
    if (mode !== "cloud") localBeforeCloud.current = undefined;
    if (mode !== props.runMode?.mode) {
      projectChoice.current += 1;
      setCloudFolderWaiting(false);
      // The picked repository's checkout goes to Cloud as the repository; back on This Mac it is the
      // chip's folder again (cmux#53226), never No folder.
      if (mode === "cloud" && checkedOutRepo && localGitHubPick?.cwd)
        cloudCarried.current = { cwd: localGitHubPick.cwd, name: localGitHubPick.name };
      setLocalGitHubPick(undefined);
    }
    // Cloud and Sandboxed start no chat in a folder of this Mac: New project ends.
    if (mode !== "persistent") {
      setNewProject(undefined);
      newProjectMade.current = undefined;
    }
    if (
      mode === "persistent" &&
      cloudMode &&
      carried &&
      githubFolderRepo(localAskFolder)?.toLowerCase() === carried.name.toLowerCase()
    ) {
      saved.pick(undefined);
      setMachine(undefined);
      setLocalGitHubPick(carried);
      setPicked(true);
      setNone(false);
      setProject(carried.cwd);
      props.runMode?.onMode(mode, remember ? undefined : { remember: false });
      return;
    }
    // Back on This Mac with Cloud's folder untouched (or a GitHub repo picked on Cloud): restore This
    // Mac's own earlier folder, never Cloud's pick nor No folder (cmux#53226). A folder picked on Cloud stays.
    if (mode === "persistent" && cloudMode && before && (project === before.cloud || isCloneFolder(project))) {
      saved.pick(undefined);
      setMachine(undefined);
      setPicked(before.picked);
      setNone(before.none);
      setProject(before.seeded);
      props.runMode?.onMode(mode, remember ? undefined : { remember: false });
      return;
    }
    if (mode === "cloud" || (cloudMode && isCloneFolder(localAskFolder))) {
      const next = mode === "cloud" ? cloudFolder : undefined;
      if (mode === "cloud" && !cloudMode) localBeforeCloud.current = { picked, none, seeded, cloud: next };
      saved.pick(undefined);
      setMachine(undefined);
      setPicked(true);
      setNone(!next);
      setProject(next);
      // The folder Cloud takes from this Mac: the host grants it on this click, as it does a folder picked here.
      if (mode === "cloud" && next && !isCloneFolder(next)) props.onProjectPicked?.(next);
    } else if (cloudMode) {
      setMachine(undefined);
    }
    props.runMode?.onMode(mode, remember ? undefined : { remember: false });
  };
  // New Cloud Chat: the page's own Cloud pick, as soon as Cloud is offered here.
  const takeCloudPick = props.cloudPick;
  const cloudOfferedHere = props.runMode !== undefined;
  const pickCloudNow = useEffectEvent(() => {
    if (props.runMode && props.runMode.mode !== "cloud") pickRunMode("cloud");
  });
  useEffect(() => {
    if (!takeCloudPick || !cloudOfferedHere) return;
    takeCloudPick();
    pickCloudNow();
  }, [takeCloudPick, cloudOfferedHere]);
  // A split from a chat starts where that chat runs (`startAs`): Cloud as the chat launched, with its
  // agent, model and level held for this page's Cloud start only; This Mac even when the last pick was
  // Cloud; another machine as a location pick. Once, when Cloud is offered (This Mac and a machine need
  // no Where menu); none of it is remembered for the next new chat.
  const startAs = props.startAs;
  const startedAs = useRef(false);
  const startAsNow = useEffectEvent(() => {
    if (!startAs || startedAs.current) return;
    if (startAs.place === "machine" && startAs.peer) {
      startedAs.current = true;
      placePicked.current = true;
      setMachine({ peer: startAs.peer });
      pickPeerForCloud(startAs.peer);
      return;
    }
    if (startAs.place === "cloud" && startAs.harness)
      holdCloudAgentPick(
        {
          harness: startAs.harness,
          ...(startAs.model ? { model: startAs.model } : {}),
          ...(startAs.effort ? { effort: startAs.effort } : {}),
          handed: true,
        },
        { remember: false },
      );
    if (!props.runMode) return;
    startedAs.current = true;
    if (startAs.place === "cloud") {
      if (props.runMode.mode !== "cloud") pickRunMode("cloud", false);
    } else if (startAs.place === "local" && props.runMode.mode !== "persistent") pickRunMode("persistent", false);
  });
  useEffect(() => {
    startAsNow();
  }, [startAs, cloudOfferedHere]);
  // A prompt's chat, in no project when that was the pick.
  // The images and files pasted or dropped on the page go with the first prompt.
  /// A Sandboxed send refused here (attachments, an agent a sandbox can't run): said over the box,
  /// and the prompt stays.
  const [sandboxRefusal, setSandboxRefusal] = useState<string>();
  // A refusal is about the send it answered: another mode or folder is a new pick, so it goes
  // (it stayed over every folder and team Leo then picked, 2026-11-10).
  const refusalPick = `${props.runMode?.mode ?? ""}\u0000${envFolder ?? ""}`;
  const [refusedPick, setRefusedPick] = useState(refusalPick);
  if (refusedPick !== refusalPick) {
    setRefusedPick(refusalPick);
    setSandboxRefusal(undefined);
  }
  const [startError, setStartError] = useState<NewTabStartFailure | undefined>(() => {
    const failure = props.startFailure;
    if (!failure) return undefined;
    const harness = failure.harness;
    // Retry asks the same agent again with the current draft, as a failure here does.
    return harness ? { ...failure, retry: () => continueAfterSetup.current(harness) } : failure;
  });
  /// The request in flight (its number), or 0: Return waits for it. Only that request's own end
  /// reopens the page, never an older late reply.
  const asking = useRef(0);
  const askCount = useRef(0);
  /// The agent whose chat is starting while the page still shows (another machine or no project
  /// leaves only once started): Send spins in its own box until the start answers (hidden live line
  /// "Starting Claude Code…"), so a slow start never looks like a no-op and nothing moves.
  const [starting, setStarting] = useState<string>();
  const requestChat = (...args: Parameters<NewTabScreenActions["onAsk"]>) => {
    if (asking.current) return;
    const request = ++askCount.current;
    asking.current = request;
    setStartError(undefined);
    setStarting(args[0]);
    const failed = (error: unknown) => {
      created.current = false;
      // A New project folder whose chat did not start opens no page for a later chat there.
      forgetProjectPreview(args[2]);
      // A cancelled start (Not now, a newer folder request, another chat taking the page) is no
      // failure: the draft stays, nothing is reported. A real refusal still says why.
      if (isStartCancelled(error)) return;
      const code = startFailureCode(error);
      const cause = startFailureCause(error);
      // A start HarnessSwitch failed is already logged (its prompts return `startCause`).
      if (!(error as { startCause?: unknown } | undefined)?.startCause) logStartFailure(args[0], undefined, cause);
      setStartError({
        harness: args[0],
        error: startErrorMessage(error) || t("switch.unknownError"),
        ...(code ? { code } : {}),
        ...(cause ? { cause } : {}),
        // A chat on another machine installs nothing here: its agent is set up there.
        local: !args[6]?.peer,
        // Retry asks the same agent again with the current draft (`continueAfterSetup`).
        // retry-prompt-ok: it re-sends the draft, a paid model request.
        retry: () => continueAfterSetup.current(args[0], args[3]),
      });
    };
    const done = () => {
      if (asking.current !== request) return;
      asking.current = 0;
      setStarting(undefined);
    };
    try {
      Promise.resolve(props.onAsk(...args))
        .catch(failed)
        .finally(done);
    } catch (error) {
      failed(error);
      done();
    }
  };
  /// False only when a Sandboxed send started nothing, so the caller's one-shot guards stay open.
  const askChat = (agent: string, prompt: string, cwd?: string, model?: string): boolean | void => {
    // Held for Computer Use before anything starts (an Ask row's click too): the prompt stays.
    // cmux's own commands go first (`/import @computer-use` opens its picker); an address is no prompt.
    if (command.intercept(prompt, agent, attachments.length, true)) return false;
    if (prompt && !isAddress(prompt, home, commandNames.leading) && holdsSend(prompt)) return false;
    // A Codex skill typed or picked as `/name` goes as `/$name` (slashCommands.ts withSkillDollars),
    // read against the asking harness's list: an Ask row for another harness has none.
    const listed = snapshot.summary?.sessionId ? snapshot.summary.harness : harness;
    // The list the menu showed (a kept chat's too), so a picked skill goes as Codex reads it.
    const skills = agent === listed ? slashCommands : undefined;
    const inText = placeInline(withSkillDollars(prompt, skills, pickedSkills.current), attachments, {
      dropped: (id) => reading.some((chip) => chip.id === id),
    });
    // As in chat, slash commands lead with their words and carry files after the command.
    const words = withoutInlineTokens(
      inText.text,
      (id) => attachments.some((chip) => chip.id === id) || reading.some((chip) => chip.id === id),
    ).trim();
    const slash = /^\/(\S+)/.exec(words)?.[1];
    const isCommand =
      slash !== undefined &&
      (composerCommand(words, agent) !== undefined || snapshot.commands?.some((item) => item.name === slash));
    // `/customize …` goes as the ask it stands for (customizeCommand.ts).
    const sent = isCommand
      ? {
          text: customizeMessage(words) ?? appTryMessage(words) ?? words,
          attachments: attachments.map(({ inline: _, ...attachment }) => attachment),
        }
      : inText;
    const sentAttachments = sent.attachments;
    // Only a verdict that already says signed out holds the prompt. A running check never does (Leo
    // 2026-10-30: "I should be always able to satrt new
    // CHATS"): it has no deadline and can take many seconds on a busy daemon; the turn reports a
    // missing sign-in itself.
    if (authBlocksSend(targetAuth) || healthUnsignedForSend) {
      setSignInAsked(true);
      openAddAccount();
      return false;
    }
    if (command.intercept(prompt, agent, attachments.length)) return false;
    if (cloudFolderWaiting || (localGitHubPick && !localGitHubPick.cwd)) return false;
    // A GitHub repository on the chip with This Mac picked: Return checks it out here, then sends.
    const checkoutRepo =
      !cloudMode && props.runMode?.mode !== "sandboxed" && !machine && !environment && !newProject
        ? githubFolderRepo(localAskFolder)
        : undefined;
    if (checkoutRepo && localAskFolder && props.onNewWorktree) {
      const github =
        deferredGitHub.current?.repo === checkoutRepo ? deferredGitHub.current : { repo: checkoutRepo, candidates: [] };
      const choice = newWorktreeHere(localAskFolder, github);
      if (choice !== undefined) {
        heldAsk.current = { choice, ask: (folder) => void askChatRef.current(agent, prompt, folder, model) };
        // The prompt shows as sent, with the clone as its step; files stay in the composer, so the prompt does too.
        if (prompt.trim() && attachments.length === 0 && reading.length === 0) {
          showHeldClone({ text: prompt, attachments: [], repo: checkoutRepo });
          field.current?.type("");
        }
      }
      return false;
    }
    if (cloudMode && !machine && props.onCloud) {
      const started = props.onCloud(agent, sent.text, askFolder, model, sentAttachments);
      setSandboxRefusal(typeof started === "string" ? started : undefined);
      if (started === true) rememberCloudPick(askFolder, callNative);
      return started === true;
    }
    if (props.runMode?.mode === "sandboxed" && props.onSandbox) {
      const started = props.onSandbox(agent, sent.text, sentAttachments);
      setSandboxRefusal(typeof started === "string" ? started : undefined);
      return started === true;
    }
    if (environment) return askInEnvironment(environment, agent, sent.text, model, sentAttachments);
    if (newProject && props.onNewProject) return askInNewProject(agent, sent.text, model, sentAttachments);
    if (machine)
      return requestChat(
        agent,
        sent.text,
        machine.folder,
        model,
        undefined,
        sentAttachments.length ? sentAttachments : undefined,
        {
          peer: machine.peer,
          ...(cloudMode
            ? {
                cloudEnvironment: cloudStartEnvironment(undefined, props.runMode?.environment?.current),
              }
            : {}),
        },
      );
    if (sentAttachments.length > 0)
      return requestChat(agent, sent.text, cwd, model, none || undefined, sentAttachments);
    return none ? requestChat(agent, sent.text, cwd, model, true) : requestChat(agent, sent.text, cwd, model);
  };
  // The agent Enter asks and the chip's model (newTabStart): the chip's pick, else the last pick.
  // Chip picks start no chat in a folder New project has not made yet.
  const chipFolder = newProject ? undefined : chatFolder;
  // The folder's own last pick until the person picks here: a folder pick never swaps the chips (cmux#47677).
  // A split from a chat names that chat's agent and model until the person picks here (`startAs`).
  const startAsLocal =
    startAs?.harness && startAs.place !== "cloud"
      ? { harness: startAs.harness, model: startAs.model ?? "default" }
      : undefined;
  const remembered = useChipPick(chatFolder, startAsLocal);
  const harnessesListed = useHarnessesListed();
  const { harness: localHarness, snapshot: chipSnapshot } = useNewTabStart(
    snapshot,
    agents,
    lastAgent,
    chatFolder,
    remembered,
    harnessesListed,
  );
  // The active agent and model drawn on the composer chip: Cloud's own pick when Cloud or Auto is
  // active, else This Mac's pick (useNewTabStart).
  const chipPick = useNewTabChipPick(chipSnapshot);
  const includedTiers = useCloudInference();
  const harness = chipPick.harness;
  const chipModel = chipPick.model;
  const inline = useInlineAttachments({
    field,
    text,
    attachments,
    attachmentsRef,
    setAttachments,
    pending: reading,
    cancel,
    revive,
    originalFailures,
    codex: harness === "codex",
    expand: (id) => {
      pastedChips.expand(id);
      field.current?.removeInline(id);
    },
    // Shell mode's command takes no attachment: a drop (its intake never asks pasteTarget) waits in
    // the strip and goes into the text once shell mode ends (inlineAttachments.tsx `placing`), as
    // the chat composer's shell field does.
    placing: () => attachmentView !== "strip" && !shell,
  });
  assignRef(pastedChips.opens, inline.expand);
  const parentSignIn = useSignIn();
  const offMachine =
    (cloudMode && !machine && props.onCloud) || (props.runMode?.mode === "sandboxed" && props.onSandbox);
  // Auth follows askChat's target precedence: a saved environment wins over a picked machine, so an
  // old machine verdict cannot block this environment's prompt.
  const targetHost = environment
    ? environment.kind === "ssh" && environment.host && snapshot.peers?.includes(environment.host)
      ? environment.host
      : undefined
    : machine?.peer;
  const remoteTarget = environment ? environment.kind === "ssh" : Boolean(machine?.peer);
  /// Where this page's chat runs, for `@computer-use` (`holdsSend`): only a chat on this Mac has
  /// cmux's Computer Use tools.
  const computerUsePlace = (): ComputerUsePlace =>
    props.runMode?.mode === "cloud" && props.onCloud
      ? "cloud"
      : (props.runMode?.mode === "sandboxed" && props.onSandbox) || remoteTarget || elsewhere.current
        ? "machine"
        : "here";
  const holdsSend = (prompt: string) =>
    props.holdsSend?.(prompt, computerUsePlace(), sendResuming.current || submitResumed()) === true;
  // Match screenActions: an inherited tab folder is not the host's chat start folder.
  const localChatCwd = none ? undefined : project && project !== props.cwd ? project : props.startCwd;
  const environmentCwd = environment?.kind === "local" ? (environment.folder ?? props.startCwd) : environment?.folder;
  const createsWorktree =
    environment?.kind === "local" && environment.worktree && environment.folder && props.onNewWorktree;
  // Its final directory (and project-local credentials) exists only after creation, like New
  // project's folder.
  const targetCwd =
    createsWorktree || newProject ? undefined : environment ? environmentCwd : machine ? machine.folder : localChatCwd;
  // Cloud and Sandbox allocate their own destination. Local credentials say nothing about it.
  const authQuery =
    localHarness && !offMachine && (!remoteTarget || targetHost)
      ? {
          target: {
            harness: localHarness,
            ...(targetHost ? { host: targetHost } : {}),
            ...(targetCwd?.startsWith("/") ? { cwd: targetCwd } : {}),
          },
        }
      : undefined;
  const {
    auth: targetAuth,
    drawn: drawnAuth,
    pending: targetAuthPending,
    recheck: recheckTarget,
  } = useSessionAuth(
    authQuery,
    parentSignIn?.readSessionAuth,
    parentSignIn?.authEpoch,
    parentSignIn?.authRefresh,
    parentSignIn?.authObservation,
  );
  const localHarnessFamily =
    snapshot.catalog.find((entry) => entry.id === localHarness)?.family ??
    chipPick.family ??
    (localHarness ? agentKey(localHarness) : undefined);
  const hasActiveFamilyRoute = Boolean(
    (localHarnessFamily && parentSignIn?.activeFamilyRoutes?.has(localHarnessFamily)) ||
    (localHarness && parentSignIn?.activeFamilyRoutes?.has(localHarness)),
  );
  const healthUnsignedForSend =
    !offMachine &&
    !remoteTarget &&
    Boolean(localHarness) &&
    isHarnessUnsigned(localHarness, targetAuth, parentSignIn?.harnessAuth, {
      ...(localHarnessFamily ? { accountFamily: localHarnessFamily } : {}),
      pending: targetAuthPending,
      hasActiveRoute: hasActiveFamilyRoute,
      local: true,
    });
  const healthUnsignedDrawn =
    !offMachine &&
    !remoteTarget &&
    Boolean(localHarness) &&
    isHarnessUnsigned(localHarness, drawnAuth, parentSignIn?.harnessAuth, {
      ...(localHarnessFamily ? { accountFamily: localHarnessFamily } : {}),
      pending: targetAuthPending,
      hasActiveRoute: hasActiveFamilyRoute,
      local: true,
    });

  // The Ask row names the agent Return asks and, once the catalog lists it, the chip's model —
  // following Cloud's own picker when Cloud or Auto is active so it always matches the model chip.
  // A chip-named harness always has the row: a last pick stands before the catalog lists it
  // (newTabStart); without it Return sent the prompt to web search.
  // A new Cloud chat on one of the plan's included models (cloudV2Inference.ts) names that model's provider and
  // draws its mark, as the chip and the picker do, though Claude Code runs it (Austin 2026-12-06, on "Ask Claude
  // Code" under a chip that read Particle-1: "it still says claude code for some reason").
  const askIncluded = includedAsk(includedTiers, chipPick.onCloud && cloudV2On(snapshot.catalog), harness, chipModel);
  const ask = harness
    ? askIncluded
      ? { harness, ...askIncluded }
      : {
          harness,
          agent: agentName(harness, chipPick.catalogAgentName),
          ...(chipPick.modelName ? { model: chipPick.modelName } : {}),
        }
    : undefined;
  // Shell mode's text is a command line, where `/` starts a path. `$word` is Codex's skill mark: it
  // opens the menu only for a Codex profile, by family (Lucas 2026-11-24), else it is a price or shell variable.
  const commandAt =
    shell || (commandTrigger?.mark === "$" && agentKey(chipPick.family ?? harness) !== "codex")
      ? undefined
      : commandTrigger;
  const commandQuery = commandAt?.query;
  // The `/` menu: the agent's, cmux's and extensions' commands. Computer use and browser use
  // (toolMentions.ts) are plugins, listed only after `@` (Lucas 2026-11-24).
  // Until the agent's deferred chat answers (can take seconds), use the list of the newest chat of
  // that agent in this folder, kept by acpmux (folderCommands.ts). Skills first, A to Z.
  const keptKey = `${harness ?? ""}\u0000${chatFolder ?? ""}`;
  const [keptRead, setKeptRead] = useState<{ key: string; commands: SlashCommand[] }>();
  const keptCommands = keptRead?.key === keptKey ? keptRead.commands : undefined;
  const snapshotCommands = snapshot.commands;
  const slashCommands = slashMenuCommands(withFolderCommands(snapshotCommands ?? [], keptCommands));
  // Names the field draws blue. A `/name` among them is the agent's, never a root file (screenModel
  // isAddress); shell mode has none, so `/usr/bin` stays a path.
  const commandNames = useSlashNames(shell ? undefined : slashCommands);
  // Saved prompts (savedPrompts.ts) first, as in the chat composer; re-read as the list opens.
  const commandOpening = commandAt !== undefined;
  const savedPrompts = useSavedPrompts(commandOpening);
  const menuCommands = [...savedPromptCommands(savedPrompts), ...slashCommands];
  useEffect(() => {
    if (commandOpening) void refreshSavedPrompts();
  }, [commandOpening]);
  // Read the kept list once per menu opening, from a ref, never on each chat-list change, so busy
  // chats cost nothing while it is open. Newest chats of that agent there go first; one with no list
  // yet (a deferred chat never started, this page's own included) yields to the next; an empty answer is never kept.
  const readChatCommands = props.readChatCommands;
  const keptReadFor = keptRead?.key;
  const sessionsNow = useRef(snapshot.sessions);
  useEffect(() => {
    if (!commandOpening || !readChatCommands || keptReadFor === keptKey) return;
    const chats = folderChats(sessionsNow.current, harness, chatFolder);
    if (chats.length === 0) return;
    let current = true;
    void (async () => {
      for (const chat of chats) {
        const commands = await readChatCommands(chat).catch(() => [] as SlashCommand[]);
        if (!current) return;
        if (commands.length > 0) return setKeptRead({ key: keptKey, commands });
      }
    })();
    return () => {
      current = false;
    };
  }, [commandOpening, readChatCommands, keptReadFor, keptKey, harness, chatFolder]);
  const commandMatches = commandAt ? slashMatches(menuCommands, commandAt) : [];
  // Escape (the person's, or the host's as its list closes, ui/popupHost.ts) hides the list for that
  // text only: any edit, a cleared draft too, forgets it, so retyping the word reopens the list, as
  // in the chat composer (Composer `edit`).
  if (commandDismissed !== undefined && commandDismissed !== text) setCommandDismissed(undefined);
  const slashOpen = commandAt !== undefined && commandDismissed !== text && commandMatches.length > 0;
  // A trailing `@word` lists plugins, as Codex's @ does (Lucas 2026-11-21: "@ is for
  // plugins"): computer use, browser use (toolMentions.ts) and extension commands, every row that
  // writes its own text. In the same menu as `/`, not the address rows below the field.
  const fieldMention = promptMention?.text === text ? promptMention : undefined;
  // An address (a path, a URL) is never a prompt: no plugin picker over `My @computer-use notes.md`.
  const atWord: { query: string; start?: number } | undefined =
    shell || commandAt || profilePick || isAddress(withoutInlineTokens(text).trim(), home, commandNames.leading)
      ? undefined
      : fieldMention
        ? fieldMention.query === undefined
          ? undefined
          : { query: fieldMention.query }
        : mentionQuery(text, text.length);
  const atMatches = atWord ? matchCommands((snapshot.commands ?? []).filter(insertsText), atWord.query, false) : [];
  const atOpen = !slashOpen && atWord !== undefined && commandDismissed !== text && atMatches.length > 0;
  const commandsOpen = slashOpen || atOpen;
  const menuMatches = atOpen ? atMatches : commandMatches;
  const menuQuery = atOpen ? atWord?.query : commandQuery;
  // The arrowed row holds only while its word and list stay: a new word, cleared draft or closed
  // list forgets it (adjusted while rendering, before any key reads it).
  // The word includes its mark: a row chosen at `/emil` is not chosen at `$emil`.
  const menuWord = menuQuery === undefined ? undefined : `${atOpen ? "@" : (commandAt?.mark ?? "/")}${menuQuery}`;
  if (commandArrowedAt !== undefined && (!commandsOpen || menuWord !== commandArrowedAt))
    setCommandArrowedAt(undefined);
  // The chat composer's `:` emoji list, same lifecycle (composer/useEmojiCompletion.tsx). Leo,
  // 2026-11-22: "for some reason i can't do :pleading_face: with the emoji here."
  const emoji = useEmojiCompletion({ field, off: shell || commandsOpen || profilePick !== undefined });
  // A later `/word` naming no command is the person's text (a path): the rows stay.
  const commandTyping = (commandAt !== undefined && (commandAt.leading || commandMatches.length > 0)) || atOpen;
  const commandIndex = Math.min(commandActive, Math.max(0, menuMatches.length - 1));
  /// The Codex skills picked into this draft, by shown name.
  const pickedSkills = useRef(new Set<string>());
  const onCommands = props.onCommands;
  const pickCommand = (command: SlashCommand) => {
    setCommandActive(0);
    // From the @ menu: its text replaces the whole `@word` at the caret (letters after it too), the
    // surrounding text kept, as one reported edit. The field keeps focus while the menu is open (a
    // row press never takes it); the caret lands just after the written text.
    if (atOpen && atWord && insertsText(command)) {
      if (field.current?.insertMention(command.insert)) return;
      // No editor yet: over the `@word` the draft ends in.
      if (atWord.start !== undefined) setText(text.slice(0, atWord.start) + command.insert);
      return;
    }
    // A saved prompt's text, variables filled, replaces the typed `/word`; the first open variable is
    // selected for typing.
    if (command.source === "saved") {
      const filled = fillPrompt(command.body ?? "", { cwd: chatFolder });
      const plain = field.current?.text();
      if (plain && commandAt) {
        const start = Math.max(0, plain.selectionStart - commandAt.length);
        const end = wordEnd(plain.value, plain.selectionStart);
        const [from, to] = filled.open ?? [filled.text.length, filled.text.length];
        field.current?.writeText(
          plain.value.slice(0, start) + filled.text + plain.value.slice(end),
          start + from,
          start + to,
        );
      } else setText(filled.text);
      requestAnimationFrame(() => focusRoute(field.current, "person", "a saved prompt was picked: the field"));
      return;
    }
    // A picked Codex skill goes as `/$name` even where a command shares its name (withSkillDollars).
    if (command.name.length > 1 && command.name.startsWith("$")) pickedSkills.current.add(shownName(command));
    // In place over the typed `/word`, surrounding text kept; the field reports the edit.
    if (field.current?.insertCommand(shownName(command), insertsText(command) ? command.insert : undefined)) {
      requestAnimationFrame(() => field.current?.focus());
      return;
    }
    const next = applyCommand(text, field.current?.caret() ?? text.length, command).text;
    setText(next);
    requestAnimationFrame(() => field.current?.focus());
  };
  // Load the list once the text holds any `/word`, not only while the caret ends one: a pasted
  // `use /emil-color now` reads its skill too (blue, `/$name` for Codex at send).
  // Never in shell mode: its `/word` is a path, and asking for the list starts the chat.
  const wantsCommands = useMemo(
    () => !shell && (commandQuery !== undefined || /(^|[\s\uFFFC])\/[^\s\uFFFC]/.test(text)),
    [shell, commandQuery, text],
  );
  useEffect(() => {
    if (!wantsCommands || chipPick.onCloud) {
      requestedCommands.current = undefined;
      return;
    }
    const key = `${localHarness}\u0000${chatFolder}`;
    if (localHarness && !snapshot.summary?.sessionId && requestedCommands.current !== key) {
      requestedCommands.current = key;
      onCommands?.(localHarness, chatFolder);
    }
  }, [wantsCommands, chipPick.onCloud, localHarness, chatFolder, snapshot.summary?.sessionId, onCommands]);
  // A dismiss (outside press, Escape, or the host's: another app, a resize) hides the rows until
  // the text changes or the field is pressed; the text stays (Leo 10-13).
  const [dismissed, setDismissed] = useState<string>();

  /// The field's value is Markdown, which escapes typed punctuation (`http\:`, `\*`, `\[`). The page
  /// acts on the text as typed, as the chat composer sends it (`agentText`).
  /// Parsed once per value change, not per render.
  const typed = useMemo(() => (readyField ? readyField.agentText(text) : text), [text, readyField]);
  const profiles = props.onOpenInProfile && props.onOpenInNewProfile ? omnibar.profiles : undefined;
  // The omnibar's agent sources (launchRows.ts): folders and agents it starts. A typed path's folder
  // listing answers later (omnibarReads.ts), never in the keystroke's turn.
  // A draft using a skill or command (blue) is for an agent: only Ask (``offered``), no folder read
  // for its `/name`. An address stays one (a wrapped URL line `/emil-color/docs`), as with a plugin.
  const usingCommand = usesCommand(typed, commandNames) && !isAddress(typed.trim(), home, commandNames.leading);
  const barText = touched && !shell && !commandTyping && !profilePick && !usingCommand ? typed : "";
  // Chats' folders newest first, kept as chats change (sessionList.ts `FolderRecency`): another
  // chat working sorts no chat again.
  const [barRecency] = useState(() => new FolderRecency(omnibarFolder));
  const barRecent = useMemo(() => barRecency.of(snapshot.sessions), [barRecency, snapshot.sessions]);
  const barFolders = useMemo(() => omnibarFolders(props.projects, barRecent), [props.projects, barRecent]);
  const barAgents = useMemo(
    () =>
      // A saved environment or New project picks where the chat starts (askChat), so a start in
      // another folder would not start there: no start rows.
      offMachine || remoteTarget || environment || newProject
        ? []
        : agents.map((agent) => ({ id: agent.id, name: agentName(agent.id, agent.name) })),
    [agents, offMachine, remoteTarget, environment, newProject],
  );
  const barListing = useFolderListing(
    barText ? listingWanted(barText, barAgents, home, harness) : undefined,
    props.completeFolder,
  );
  const computeRowsFor = (rawTyped: string, rawText: string, isTouched: boolean) => {
    const isUsingCmd = usesCommand(rawTyped, commandNames) && !isAddress(rawTyped.trim(), home, commandNames.leading);
    const nextSuggested = profilePick
      ? profileRows(rawTyped, profilePick.url, profiles ?? [])
      : isTouched && !shell && !commandTyping
        ? searchWords(
            screenRows(rawTyped, {
              omnibar: profiles ? omnibar : { ...omnibar, profiles: undefined },
              home,
              translate: nt,
              create: props.onCreate ? ["terminal", "browser", "chat"] : ["chat"],
              ...(ask ? { ask } : {}),
              folders: barFolders,
              agents: barAgents,
              ...(harness ? { defaultAgent: harness } : {}),
              ...(barListing ? { listing: barListing } : {}),
              ...(props.suggestionOrder ? { order: props.suggestionOrder } : {}),
            }),
            (words) => withoutInlineTokens(words),
          )
        : [];
    // A prompt naming a plugin (`@computer-use`, toolMentions.ts) is for an agent: only Ask rows stay,
    // no web search or address; a tab or workspace named exactly the typed text (`QA @computer-use`)
    // stays, so Return still goes there (read unescaped, full tab title too).
    // Return reads `offered` once rows are dismissed, so Escape never brings back a Run or search.
    const nextExactRow = exactMatch(rawTyped.trim(), nextSuggested, omnibar);
    // An address (a path, a URL) is never a prompt: its rows stay whatever the text names.
    // Staged or still-reading files go to an agent: only Ask rows stay (screenModel attachedRows).
    // So does a blue skill or command (`/emil-color`, `use /emil-color now`): screenModel commandRows.
    const nextOffered = profilePick
      ? nextSuggested
      : attachments.length > 0 || reading.length > 0
        ? attachedRows(nextSuggested)
        : isUsingCmd
          ? commandRows(nextSuggested)
          : toolMentionsIn(rawText).length > 0 && !isAddress(rawTyped.trim(), home, commandNames.leading)
            ? nextSuggested.filter((row) => row.type === "ask" || row === nextExactRow)
            : nextSuggested;
    return { suggested: nextSuggested, offeredNow: nextOffered };
  };
  const { suggested, offeredNow } = computeRowsFor(typed, text, touched);
  // The rows hold still while the text is the same (steadyRows.ts; Leo 2026-12-08: "the composer
  // search area seems to sometimes have these errant suggestions flicker in and out of suggestion"):
  // a row whose source drops it stays a second, and a new one comes in under the highlighted row.
  const steadyQuery = [
    typed,
    profilePick?.url ?? "",
    touched,
    shell,
    commandTyping,
    usingCommand,
    attachments.length,
    reading.length,
  ].join("\u0000");
  // The row the person highlighted, else the row Return takes among the rows shown.
  const offered = useSteadyRows(
    offeredNow,
    steadyQuery,
    rowKey,
    selected !== undefined && selected !== NO_ROW ? selected : steadyHighlight,
  );
  const rows = text !== dismissed ? offered : NO_ROWS;
  // New host tabs or pages can shorten the rows under a highlight.
  // A highlighted row that went away (tab closed) hands Return back to the top row.
  const kept = selected === undefined ? -1 : rows.findIndex((row) => rowKey(row) === selected);
  const current = selected === undefined || (kept < 0 && selected !== NO_ROW) ? defaultSelection(rows) : kept;
  // Where the pointer last moved over a suggestion. WebKit sends a same-spot mousemove when the list
  // opens or scrolls under a still pointer (an arrow key's keepInView), which must not retake the
  // selection. So a move selects only when the spot is known and changed; the first move records it.
  const pointerAt = useRef("");
  const pick = (index: number) => {
    const row = rows[index];
    setSelected(row ? rowKey(row) : NO_ROW);
  };
  // The chip's own agent prompt is the top row: "Ask Claude Code" says what Return does with plain
  // text (Lucas 2026-11-23).
  // What Return does otherwise (command, address, tab, search) is said beside Send before it is
  // pressed (David Beyer 2026-11-20 typed words that ran as a shell command); same row submit takes (screenModel returnRow).
  const returns = returnRow(rows, offered, current, {
    address: isAddress(typed.trim(), home, commandNames.leading),
    attachments: attachments.length,
  });
  const returnAction =
    !shell && !commandsOpen && returns.takes && returns.row && returns.row.type !== "ask" ? returns.row : undefined;
  const t = useT();
  // A send held while acpmux starts or reconnects stays in the prompt (sendWhenReady.ts).
  const heldForHost = useSyncExternalStore(sendsHeldForHost.subscribe, sendsHeldForHost.get);
  // What the page draws: while the start folder's check runs, the last verdict for this harness (sessionAuth.ts
  // `drawn`), so an adopted spare's first frame has its sign-in line. Only `targetAuth` holds a send.
  const targetAuthText = authText(drawnAuth, t);
  const signedOut = authBlocksSend(drawnAuth) || healthUnsignedDrawn;
  useEffect(() => {
    setSignInAsked(false);
  }, [localHarness, signedOut]);
  useEffect(() => {
    if (!signedOut) return;
    let last = 0;
    const onReturn = () => {
      if (document.visibilityState === "hidden") return;
      const now = Date.now();
      if (now - last < 1000) return;
      last = now;
      if (parentSignIn?.recheckAuth) parentSignIn.recheckAuth();
      else {
        recheckTarget();
        parentSignIn?.recheckHealth?.();
      }
    };
    window.addEventListener("focus", onReturn);
    document.addEventListener("visibilitychange", onReturn);
    return () => {
      window.removeEventListener("focus", onReturn);
      document.removeEventListener("visibilitychange", onReturn);
    };
  }, [signedOut, parentSignIn, recheckTarget]);
  /// Signed-out fix: the agent's own login in a terminal tab on this Mac (same as the model chip's Sign In),
  /// else the host's account sign-in; none for a chat elsewhere.
  const signedOutAgent = drawnAuth?.harness ?? localHarness;
  const signedOutLogin =
    drawnAuth?.login?.kind === "terminal" && !drawnAuth.login.host && !drawnAuth.host
      ? drawnAuth.login.command
      : signedOutAgent
        ? parentSignIn?.signedOut[signedOutAgent] || undefined
        : undefined;
  const signInNow =
    signedOutLogin && signedOutAgent
      ? () => parentSignIn?.logIn(signedOutAgent, signedOutLogin)
      : drawnAuth?.credential === "cmux" && parentSignIn?.loginSession
        ? () => parentSignIn.loginSession?.(drawnAuth)
        : undefined;
  const signInFirst = (() => {
    if (!drawnAuth) return undefined;
    const party = authParty(drawnAuth, t);
    return party.kind === "cmux"
      ? t("auth.signInFirst", { name: "cmux" })
      : party.kind === "login" && party.agent
        ? t("auth.signInFirst", { name: party.agent })
        : authLoginText(drawnAuth, t);
  })();
  const chrome = useComposerChrome();
  // Chat composer's footer look (composerSettings.ts plainFooter); the New Tab row draws the same chips (composerLocation.css).
  const { plainFooter, spellChecking, attachmentView } = useComposerSettings();
  // Labels step down with composer width, as in chat (composerRowFit.ts).
  const foot = useRef<HTMLDivElement>(null);
  const chatBox = props.chips !== undefined;
  const split = chatBox;
  const trailingGap = newTabComposerTrailingGapArm();
  const iconColumn = newTabIconColumnArm();
  // Footer look and template can change while mounted.
  useRowFit(foot, `${split}:${plainFooter}`);
  // Narrower still, the quiet row takes a line of its own under the bar, never past the card's edge (barWrap.ts).
  useNewTabBarWrap(foot, `${split}:${plainFooter}`);
  // An outside press only closes an open chip menu (menuPressGuard.ts).
  useMenuPressGuard();
  // Until the daemon lists chats, device chats wait (at most RESERVE_MS), so a cold page fills its list once.
  const [chatsReserveOver, setChatsReserveOver] = useState(false);
  const holdChats = props.chatsPending === true && !chatsReserveOver;
  useEffect(() => {
    if (!holdChats) return;
    const timer = setTimeout(() => setChatsReserveOver(true), RESERVE_MS);
    return () => clearTimeout(timer);
  }, [holdChats]);
  // Newest device chats, for the cards under the field.
  const pushed = useDeviceChats();
  const device = holdChats ? NO_DEVICE_CHATS : pushed;
  const closed = useRecentlyClosed();
  // Ages read the shared clock (clock.ts), so every page agrees.
  const clock = useMinuteClock();
  const at = now ?? clock;
  const cards = pageChatCards(sections, snapshot.sessions, at, t, device);
  // With All chats on the page (host answers `chats.page`), cards keep only running or needs-user chats.
  // Show All Chats off (`sidebar.showChats`) keeps recent chats instead.
  const allChats =
    !minimal && sections.allChats && props.allChats !== false && !!props.loadChatsPage && !!props.onOpenChat;
  const activeCards = cards.filter((card) => card.state !== "idle");
  // Every leader, once: live chats others report to (leads.ts).
  const leads = allChats
    ? leaders(snapshot.sessions).map(({ entry, reports }) => ({
        id: entry.sessionId,
        title: entry.displayTitle ?? entry.name ?? entry.sessionId,
        ...(entry.harness ? { harness: entry.harness } : {}),
        ...(entry.icon ? { icon: entry.icon } : {}),
        state: entry.indicator === "failed" ? ("failed" as const) : (sessionMark(entry, false) ?? ("idle" as const)),
        label: nt("leads.reports", { count: String(reports.length) }),
      }))
    : [];
  // Stage suggestions start with chats waiting on the user (input, error, lost agent), picked from all chats, not the trimmed recent cards (needsYouCards).
  const needsYou = stage ? needsYouCards(snapshot.sessions, at, t) : [];
  const openCard = (id: string) => {
    const key = cards.find((card) => card.sessionId === id)?.chatKey;
    if (key && props.onOpenChat) {
      // A native open can fail without navigating; keep the refusal on New Tab.
      try {
        void Promise.resolve(props.onOpenChat(key)).catch((error: unknown) => {
          setStartError({
            error: errorMessage(error) || t("switch.unknownError"),
            local: true,
            // retry-prompt-ok: an open moves the person to the chat's workspace; only their click may retry it.
            retry: () => (setStartError(undefined), openCard(id)),
          });
        });
      } catch (error) {
        setStartError({
          error: errorMessage(error) || t("switch.unknownError"),
          local: true,
          // retry-prompt-ok: an open moves the person to the chat's workspace (as above).
          retry: () => (setStartError(undefined), openCard(id)),
        });
      }
      return;
    }
    props.onOpenSession(id);
  };
  // A card's Open in Terminal, by chat key, as All chats does (only cards with a key).
  const openCardInTerminal = (id: string) => {
    const key = cards.find((card) => card.sessionId === id)?.chatKey;
    if (key) props.onOpenChatInTerminal?.(key);
  };
  // A card's Compress/Decompress Chat; acpmux's refusal stays on the page.
  const coldArchiveCard = (id: string, archived: boolean) => {
    void props.onColdArchive?.(id, archived).catch((error: unknown) => {
      setStartError({
        error: errorMessage(error) || t("switch.unknownError"),
        local: true,
        // retry-prompt-ok: Compress/Decompress changes the chat; the person reruns it.
        retry: () => {
          setStartError(undefined);
          coldArchiveCard(id, archived);
        },
      });
    });
  };
  const list = useRef<HTMLDivElement>(null);
  // Rows stay in the page, not the native popup host: it draws text only, so a list with no room lost glyphs, Return hint and create strip (2026-11-16). Short of room, the list scrolls (screen.css --available-height).
  const listEdges = useScrollEdges();
  // The suggestions' popover (Leo 2026-10-12) hangs under the composer box on the popup layer, floating over all sections without moving the page.
  const [box, setBox] = useState<HTMLDivElement | null>(null);
  // Emoji table loads on first focus (idle), so a first paste converts.
  const requestEmoji = emoji.request;
  useEffect(() => {
    if (!box) return;
    box.addEventListener("focusin", requestEmoji);
    return () => box.removeEventListener("focusin", requestEmoji);
  }, [box, requestEmoji]);
  // Focus-visible state lives on the box (focusVisibleMark.ts): box, composer and popover read `data-focused` (popover: `nt-popover-focused` class, as Popover takes no attributes), not a `body:has(.nt-box :focus-visible)` rechecked per inserted node (transcript-motion-model step 7). Set on focus changes only.
  const [boxFocused, setBoxFocused] = useState(false);
  useLayoutEffect(() => (box ? watchFocusVisible(box, setBoxFocused) : undefined), [box]);
  // With the split, mode/model/effort sit in the quiet row, so rows hang under the whole composer and never cover them.
  const [composer, setComposer] = useState<HTMLDivElement | null>(null);
  const [screenEl, setScreenEl] = useState<HTMLDivElement | null>(null);
  const composerLift = useComposerLift(screenEl, composer, minimal || template === "composer");
  const attachList = useCallback(
    (node: HTMLDivElement | null) => {
      list.current = node;
      listEdges(node);
      composerLift.attachPopover(node ? node.closest<HTMLElement>(".nt-popover") : null);
      // A reopened list may sit under a moved pointer: spot unknown.
      pointerAt.current = "";
    },
    [listEdges, composerLift],
  );
  // At the page's foot (stage) toasts lift above the composer card (toastAvoidance.ts); elsewhere it is clear of them.
  useEffect(() => (stage && composer ? reportToastAvoidance(composer, elementBox) : undefined), [stage, composer]);
  const anchor = useMemo(
    () => (split && composer && box ? suggestionsAnchor(composer, box, composerLift) : split ? (composer ?? box) : box),
    [split, composer, box, composerLift],
  );
  const suggesting = rows.length > 0;
  useEffect(() => {
    if (!suggesting || !box) return;
    const document = box.ownerDocument;
    // A press in the box, its `/` list (backdropLayer.tsx), or with the split the quiet row keeps the rows.
    const press = (event: Event) => {
      const target = event.target as Element | null;
      if (target && (box.contains(target) || target.closest?.(".nt-popover, .nt-foot, .acpmux-composer-list-layer")))
        return;
      setDismissed(textRef.current);
    };
    document.addEventListener("pointerdown", press, true);
    document.addEventListener("mousedown", press, true);
    return () => {
      document.removeEventListener("pointerdown", press, true);
      document.removeEventListener("mousedown", press, true);
    };
  }, [suggesting, box]);
  // The selected row stays in view by scrolling only the box, not the screen (unlike scrollIntoView). Callback ref: runs when a row becomes selected.
  const keepInView = useCallback((row: HTMLElement | null) => {
    const box = list.current;
    if (!box || !row) return;
    if (box.scrollTop === 0 && row === box.firstElementChild) return;
    const inner = box.getBoundingClientRect();
    const at = row.getBoundingClientRect();
    // Rects include the composer's density zoom; scrollTop is in the list's own CSS pixels.
    const zoom = box.offsetHeight > 0 ? inner.height / box.offsetHeight : 1;
    if (at.top < inner.top) box.scrollTop -= (inner.top - at.top) / zoom;
    else if (at.bottom > inner.bottom) box.scrollTop += (at.bottom - inner.bottom) / zoom;
  }, []);

  // Atomic, IME-safe handoff from prerendered `#nt-boot` into hydrated `MarkdownField` (CMUX-2279).
  useLayoutEffect(() => {
    suppressAutoFocusOnce.current = false;
    if (!readyField) return;
    const view = readyField.element()?.ownerDocument.defaultView;
    const boot = activeNewTabBoot(view);
    if (!boot) return;
    if (boot.inputReadyToken && boot.inputReadyToken === inputToken) {
      inputReadyReported.current = inputToken;
    }
    return handOffNewTabBoot(
      readyField,
      {
        onBeforeSwap: (_state, plan) => {
          suppressAutoFocusOnce.current = plan.willFocus;
          bootSwapEdited.current = false;
        },
        onText: (value) => {
          if (!bootSwapEdited.current) bootActionsRef.current.edit(value);
        },
        onTouch: () => bootActionsRef.current.touch(),
        onSubmit: (pending) => setPendingBootSubmit(pending),
      },
      view,
    );
  }, [readyField, inputToken]);

  // Flush queued `#nt-boot` Enter submits before paint so confirming a prompt during cold boot
  // transitions straight to the chat view without flashing hydrated `NewTabScreen` for a frame.
  useLayoutEffect(() => {
    if (!pendingBootSubmit) return;
    const pending = pendingBootSubmit;
    setPendingBootSubmit(null);
    if (pending.cmd) askNow.current();
    else submitNow.current(pending.alt);
  }, [pendingBootSubmit]);

  // MarkdownField owns the contenteditable's sizing and scroll; `.nt-field` gives the geometry.
  // Focus on screen appearance (in the commit, so an adopted spare has focus before the next key) and Cmd-L (FOCUS_LOCATION_EVENT) only, so updates or clicks never move the caret or restart its blink.
  useLayoutEffect(() => {
    const focus = () => {
      field.current?.focus();
      // AllSelection in an empty document selects the root, outside its paragraph: attachments then have no inline parent and menus see a noncollapsed selection.
      if (field.current?.plainText().trim()) field.current.selectAll();
      else field.current?.setCaret(0);
    };
    const view = fieldElement()?.ownerDocument.defaultView;
    const boot = activeNewTabBoot(view);
    // One-shot suppression right after boot handoff focused & restored exact caret/selection so the
    // initial layout pass doesn't run `selectAll()`, while subsequent opens/adoptions still focus.
    const suppressAutoFocus = suppressAutoFocusOnce.current;
    suppressAutoFocusOnce.current = false;
    // Not again once the field has focus or while `#nt-boot` is still active (e.g. deferred during IME
    // composition): the token changes after readiness, and a second focus selected typed keys, which
    // the next key replaced (Lawrence 2026-11-19).
    if (fieldReady && focusOnShow && !boot && !suppressAutoFocus && !field.current?.focused()) focus();
    if (boot?.inputReadyToken && boot.inputReadyToken === inputToken) {
      inputReadyReported.current = inputToken;
    }
    // The app replays keys typed after Cmd-T at this readiness; it waits for page focus or an unfocused page loses them (reportInputReadyWhenFocused).
    let cancelReady = () => {};
    if (fieldReady && inputToken && inputReadyReported.current !== inputToken) {
      cancelReady = reportInputReadyWhenFocused(view, () => {
        inputReadyReported.current = inputToken;
        onInputReady.current?.(inputToken);
      });
    }
    view?.addEventListener(FOCUS_LOCATION_EVENT, focus);
    // When the page regains the keyboard (tab/pane switch back) with nothing focused, the field takes it, as the chat composer does (composerFocus.ts), keeping caret and scroll. A focused field, menu or button keeps it.
    const reclaim = () => {
      const active = fieldElement()?.ownerDocument.activeElement;
      if (!active || active === fieldElement()?.ownerDocument.body) field.current?.focus();
    };
    if (focusOnShow) view?.addEventListener("focus", reclaim);
    // Tab with nothing focused goes to the field, skipping the project and machine chips (Leo 2026-10-20); Shift-Tab still reaches them.
    const doc = fieldElement()?.ownerDocument;
    const tab = (event: KeyboardEvent) => {
      if (!doc || !field.current || !tabsToComposer(event, doc)) return;
      event.preventDefault();
      field.current.focus();
    };
    if (focusOnShow) doc?.addEventListener("keydown", tab);
    return () => {
      cancelReady();
      view?.removeEventListener(FOCUS_LOCATION_EVENT, focus);
      view?.removeEventListener("focus", reclaim);
      doc?.removeEventListener("keydown", tab);
    };
  }, [inputToken, focusOnShow, fieldReady]);

  /// Runs `row`; `beside` (Option-Return, modified click) opens a browser pick in a new tab.
  const activate = (row: ScreenRow, beside = false) => {
    const how = beside ? { beside: true } : undefined;
    switch (row.type) {
      case "search":
        return props.onSearch(row.text, how);
      case "open":
        return props.onOpen(row.url, how);
      case "history":
        return props.onOpen(row.url, how);
      case "tab":
        return props.onJump("tab", row.id);
      case "workspace":
        return props.onJump("workspace", row.id);
      case "ask":
        return askChat(row.harness, row.text, project, row.harness === harness ? chipModel : undefined);
      case "create":
        return row.kind === "chat" ? startChat() : void create(row.kind);
      case "action":
        return props.onAction?.(row.id);
      case "inProfile":
        return enterProfilePick(row.url, row.text);
      case "profile":
        return props.onOpenInProfile?.(row.url, row.id, how);
      case "newProfile":
        return props.onOpenInNewProfile?.(row.url, row.name);
      case "launch":
        return launch(row.harness, row.folder);
      case "run":
        touch();
        return props.onShell(row.command);
      case "resume":
        // The chat composer's `/resume <ref>` (resumeCommand.ts): its refusal shows under the field.
        touch();
        return void command.intercept(`/resume ${row.ref}`, harness);
    }
  };
  /// Open in Profile…: the field empties to search profiles; rows list them all.
  const enterProfilePick = (url: string, typedText: string) => {
    setProfilePick({ url, text: text || typedText });
    setText("");
    setSelected(undefined);
    setDismissed(undefined);
    requestAnimationFrame(() => field.current?.focus());
  };
  /// Back from profile search to the address as typed.
  const leaveProfilePick = () => {
    if (!profilePick) return;
    const restored = profilePick.text;
    setProfilePick(undefined);
    setText(restored);
    setSelected(undefined);
    requestAnimationFrame(() => {
      field.current?.focus();
      field.current?.setCaret(field.current.plainText().length);
    });
  };
  const edit = (next: string) => {
    touch();
    emoji.request();
    const prevText = textRef.current;
    // Profile search text names a profile: no shell mode, no agent to warm.
    if (profilePick) {
      textRef.current = next;
      touchedRef.current = true;
      leaving.current.text = next;
      leaving.current.typed = true;
      startTransition(() => {
        setTouched(true);
        setText(next);
        setSelected(undefined);
      });
      return;
    }
    const entry =
      composing.current || shell
        ? undefined
        : shellEntry(prevText, next, wholeSelection.current, attachments.length > 0 || reading.length > 0);
    wholeSelection.current = false;
    if (entry) {
      shellEntryDraft.current = entry.command;
      textRef.current = entry.command;
      touchedRef.current = true;
      leaving.current.text = entry.command;
      leaving.current.typed = true;
      setTouched(true);
      setShell(true);
      setText(entry.command);
      props.onPromptTyped?.("");
      return;
    }
    textRef.current = next;
    touchedRef.current = true;
    leaving.current.text = next;
    leaving.current.typed = true;
    // Defer the full New Tab screen + suggestion popover commit into a transition so the browser
    // paints the ProseMirror keystroke first instead of blocking on suggestion ranking and layout.
    startTransition(() => {
      setTouched(true);
      setText(next);
      setSelected(undefined);
    });
    // A shell command, saved environment or no project has no local agent to warm; an address typed releases it once cleared.
    props.onPromptTyped?.(
      shell ? "" : next,
      environment || newProject || !askFolder || !harness ? undefined : { harness, cwd: askFolder },
    );
  };
  /// Return on the field; `beside` is Option-Return (new tab).
  /// `heldForFiles`: a send that waited for files still reading.
  const submit = (beside = false, heldForFiles = false) => {
    // Return while files read saw only the Ask rows (attachedRows). If files are removed before settling, the full rows' top may be a command or address: drop that send, keep the draft.
    if (heldForFiles && attachments.length === 0 && reading.length === 0) return;
    // A running dictation ends first, keeping its words; this send goes once they land.
    if (listening && props.dictation && !dictationEnded.current) {
      // The session is over even if this render hasn't heard.
      props.dictation.finish(() =>
        withDictationEnded(dictationEnded, () => resumeSend(() => submitNow.current(beside))),
      );
      return;
    }
    const liveText = field.current?.value() ?? textRef.current;
    const textPending = liveText !== text;
    const liveTyped = textPending ? (field.current ? field.current.agentText(liveText) : liveText) : typed;
    const liveComputed = textPending ? computeRowsFor(liveTyped, liveText, touchedRef.current) : undefined;
    const liveSuggested = liveComputed ? liveComputed.suggested : suggested;
    const liveOffered = liveComputed ? liveComputed.offeredNow : offered;
    const liveRows = textPending ? (liveText !== dismissed ? liveOffered : NO_ROWS) : rows;
    const liveCurrent = textPending ? defaultSelection(liveRows) : current;
    // Profile search: Return opens the address in the highlighted (first) profile.
    if (profilePick) {
      const row = liveRows[liveCurrent] ?? liveSuggested[defaultSelection(liveSuggested)];
      if (row) activate(row, beside);
      return;
    }
    const prompt = liveTyped.trim();
    if (command.intercept(prompt, harness, attachments.length, true)) return;
    // Held for Computer Use before anything waits or spends the gesture, when Return asks an agent (not a named tab or workspace): the prompt stays.
    const navigates = (() => {
      const chosen = returnRow(liveRows, liveOffered, liveCurrent, {
        address: isAddress(prompt, home, commandNames.leading),
        attachments: attachments.length,
      });
      return (
        (chosen.takes && chosen.row !== undefined && chosen.row.type !== "ask") ||
        isAddress(prompt, home, commandNames.leading)
      );
    })();
    // A pairing link (room secret) is never searched, asked or opened: the host refuses it with the address bar's word and the page keeps the text.
    if (!shell && pairingLinkRefused(liveTyped)) return props.onOpen(prompt);
    if (!shell && !navigates && holdsSend(prompt)) return;
    // A just-pasted screenshot is still being read: Return goes once its chip is ready.
    if (holdForAttachments(() => resumeSend(() => submitNow.current(beside, true)))) return;
    if (command.intercept(prompt, harness, attachments.length)) return;
    // Closed suggestions still answer Return with their top row ("reddit" opens reddit.com), as does an address with no row selected (no prompt to send).
    // Navigation keeps staged files in chat; an explicit creation command keeps its own action.
    const { row, takes: keeps } = returnRow(liveRows, liveOffered, liveCurrent, {
      address: isAddress(prompt, home, commandNames.leading),
      attachments: attachments.length,
    });
    // With no harness, a default text suggestion would search before setup opens. Keyboard-selected rows and navigation matches keep their actions.
    if (
      !harness &&
      prompt &&
      !isAddress(prompt, home, commandNames.leading) &&
      row?.type === "search" &&
      (textPending || selected === undefined)
    ) {
      openSetup();
      return;
    }
    if (row && keeps) return activate(row, beside);
    // Pasted or dropped attachments alone are a prompt, as in chat.
    if (attachments.length === 0 && (!prompt || isAddress(prompt, home, commandNames.leading))) {
      // A fresh install has no harness: Return on the empty composer opens the same setup as the Add harness chip; addresses follow the normal path above.
      if (!prompt && !harness) openSetup();
      return;
    }
    // No agent: the chip says Add harness (ComposerPickers). Keep the draft while Harnesses opens so setup can continue this intent.
    if (!harness) {
      openSetup();
      return;
    }
    askChat(harness, prompt, project, chipModel);
  };
  /// Cmd-Return: typed text goes to the agent whatever row leads. The one key back to Ask when the page guessed wrong ("reddit", an exact tab name).
  const askTyped = () => {
    if (listening && props.dictation && !dictationEnded.current) {
      props.dictation.finish(() => withDictationEnded(dictationEnded, () => resumeSend(() => askNow.current())));
      return;
    }
    // Shell mode: Cmd-Return runs the command, as Return does.
    if (shell) return send();
    const liveText = field.current?.value() ?? textRef.current;
    const liveTyped = liveText !== text ? (field.current ? field.current.agentText(liveText) : liveText) : typed;
    const prompt = liveTyped.trim();
    if (!prompt && attachments.length === 0) return;
    if (command.intercept(prompt, harness, attachments.length, true)) return;
    if (pairingLinkRefused(liveTyped)) return props.onOpen(prompt);
    if (holdsSend(prompt)) return;
    if (holdForAttachments(() => resumeSend(() => askNow.current()))) return;
    if (command.intercept(prompt, harness, attachments.length)) return;
    if (!harness) {
      openSetup();
      return;
    }
    askChat(harness, prompt, project, chipModel);
  };
  const created = useRef(false);
  const create = async (kind: "terminal" | "browser", blankPage = false) => {
    touch();
    if (created.current) return;
    created.current = true;
    try {
      await props.onCreate?.(kind, blankPage ? chatFolder : undefined);
      // tab.open acknowledges dispatch. If the daemon later refuses the shell, this page
      // stays open. The host guards duplicate replacements until the daemon answers.
      if (blankPage) created.current = false;
    } catch {
      created.current = false;
    }
  };
  // New chat starts an empty chat with the selected model and environment.
  const startChat = () => {
    touch();
    edit("");
    // Empty New chat is a first-run entry: open setup when no harness is installed rather than an inert page.
    if (!harness) {
      openSetup(true);
      return;
    }
    if (created.current) return;
    created.current = true;
    const asked = askChat(harness, "", project, chipModel);
    // A Sandboxed New chat that started nothing (no prompt, a refusal) reopens the page's creates.
    if (asked === false) created.current = false;
  };
  /// A launch row ("Codex in ~/fun/cmux"): starts that agent's chat in that folder with no prompt, as New chat does; the host asks about untrusted folders.
  const launch = (agent: string, folder: string) => {
    touch();
    if (created.current) return;
    created.current = true;
    // An empty chat in that folder, never via askChat, whose staged files and picked place belong to the prompt. Files stay in the field.
    if (authBlocksSend(targetAuth) || healthUnsignedForSend) {
      created.current = false;
      setSignInAsked(true);
      return;
    }
    requestChat(agent, "", folder, agent === harness ? chipModel : undefined);
  };
  const continueAfterSetupNow = (agent: string, model?: string, empty = false): void => {
    // Setup may finish while an attachment loads: resume the same draft once files are ready, reading latest state, not the setup-time snapshot.
    if (holdForAttachments(() => resumeSend(() => continueAfterSetup.current(agent, model, empty))) || created.current)
      return;
    created.current = true;
    const prompt = empty || shell ? "" : typed.trim();
    const asked = askChat(
      agent,
      prompt && !isAddress(prompt, home, commandNames.leading) && !pairingLinkRefused(prompt) ? prompt : "",
      project,
      model,
    );
    if (asked === false) created.current = false;
  };
  const send = () => {
    touch();
    if (!shell) return submit();
    const liveText = field.current?.value() ?? textRef.current;
    const liveTyped = liveText !== text ? (field.current ? field.current.agentText(liveText) : liveText) : typed;
    const command = liveTyped.trim();
    if (command) props.onShell(command);
  };
  const sendRef = useRef(send);
  // Return checked a GitHub repository out first (askChat): the held ask goes once its folder is the pick.
  useSendAfterCheckout(heldReady !== undefined && localGitHubPick?.cwd === heldReady, () => {
    const folder = heldReady;
    const held = heldAsk.current;
    setHeldReady(undefined);
    heldAsk.current = undefined;
    showHeldClone(undefined);
    if (folder) held?.ask(folder);
  });
  /// A Cloud start is out (`cloudStarting`): dictation writes nothing, as typing doesn't.
  const cloudStartingRef = useRef(false);
  const { dictationField } = props;
  useLayoutEffect(() => {
    if (!dictationField) return undefined;
    assignRef(dictationField, {
      focus: () => field.current?.focus(),
      focused: () => field.current?.focused() ?? false,
      element: () => field.current?.element() ?? null,
      text: () => fieldText(),
      writeText: (value, selectionStart, selectionEnd) => {
        if (cloudStartingRef.current) return;
        field.current?.writeText(value, selectionStart, selectionEnd);
      },
      submit: () => sendRef.current(),
    });
    return () => {
      assignRef(dictationField, null);
    };
  }, [dictationField]);
  // A key typed anywhere goes into the field, first key kept (Lawrence 2026-10-09: "if i just start typing it needs to automatically start typing"). Other fields, menus with own keys, chords and IME keep theirs.
  const typeAnywhere = useRef<(event: KeyboardEvent) => void>(() => undefined);
  const typeAnywhereNow = (event: KeyboardEvent): void => {
    const input = field.current;
    const editor = fieldElement();
    // During a Cloud start (`cloudStarting`) the box takes nothing.
    if (props.cloudStarting) return;
    if (!input || event.defaultPrevented || event.isComposing) return;
    if (event.metaKey || event.ctrlKey || event.altKey || event.key.length !== 1) return;
    const target = event.target as Element | null;
    const element = target && typeof target.closest === "function" ? target : undefined;
    if (target === editor || (element && ownsKeys(element))) return;
    // Space on a focused button presses it.
    if (event.key === " " && element?.closest('button, a, summary, [role="button"]')) return;
    event.preventDefault();
    input.focus();
    // A page-set location still selected is replaced like a typed key.
    const state = fieldText();
    const whole = state.value !== "" && state.selectionStart === 0 && state.selectionEnd === state.value.length;
    wholeSelection.current = whole;
    if (whole) input.writeText(event.key, 1, 1);
    else input.insertTyped(event.key);
  };
  const screen = useCallback((node: HTMLDivElement | null) => {
    setScreenEl(node);
    const document = node?.ownerDocument;
    if (!document) return;
    const listener = (event: KeyboardEvent) => typeAnywhere.current(event);
    // ui-allow: type-to-field needs every key no control takes.
    document.addEventListener("keydown", listener);
    return () => document.removeEventListener("keydown", listener);
  }, []);
  const focusFromRow = (event: React.MouseEvent<HTMLElement>) => {
    const input = field.current;
    if (!input || event.button !== 0 || fieldElement()?.contains(event.target as Node)) return;
    // A press in a chip's portaled menu (React bubbles it here) is the menu's, not the row's.
    if (!event.currentTarget.contains(event.target as Node)) return;
    // Row controls (+, chips, mic, Send) keep their press; gaps focus the field.
    if (
      event.target instanceof Element &&
      event.target.closest("button, [role='button'], [aria-haspopup], a, input, select, .acpmux-newtab-plus")
    )
      return;
    // Don't let the press move focus to the row; an unfocused field gets the caret at the end, a focused one keeps caret and selection.
    event.preventDefault();
    if (input.focused()) return;
    input.focus();
    input.setCaret(input.plainText().length);
  };
  const defaultPlaceholder = nt("placeholder");
  const placeholder = profilePick
    ? nt("profile.placeholder", { site: shortHost(profilePick.url) })
    : defaultPlaceholder;
  // Keep lightweight non-sensitive chrome labels cached so the next cold `#nt-boot` frame draws
  // the localized placeholder and already-known model/agent labels immediately at t~0ms.
  useEffect(() => {
    const modelLabels: Record<string, string> = {};
    const harnessLabels: Record<string, string> = {};
    for (const entry of snapshot.catalog) {
      harnessLabels[entry.id] = agentName(entry.id, entry.name);
      for (const item of entry.models ?? []) {
        const label = item.shortName || item.name;
        if (label) modelLabels[item.id] = label;
      }
    }
    writeBootChromeCache({
      placeholder: defaultPlaceholder,
      noFolder: t(emptyFolderLabel),
      localMachine: t("composer.thisMac"),
      cloudMachine: t("composer.cloud"),
      ...(Object.keys(modelLabels).length > 0 ? { modelLabels } : {}),
      ...(Object.keys(harnessLabels).length > 0 ? { harnessLabels } : {}),
    });
  }, [defaultPlaceholder, snapshot.catalog, t]);
  // A dictation awaiting words shows it in the empty field, italic (dictation.css).
  const dictating = props.dictating === true;
  // `app.keyStyle`. The prompt keeps its typing (Emacs' Ctrl-N/P are already listStep's arrows); Vim's Esc (Emacs' Ctrl-G) on open suggestions gives them the keyboard (j/k, gg/G, l/Return step and run; / returns to the prompt). Keys the rows take never reach `typeAnywhere` (prevented; listbox owns them).
  const rowsTakeKeys = useKeyStyleSettings().keyStyle !== "standard";
  const fieldKeys = useListKeys({
    onCommand: (command) => {
      if (command !== "list.leave" || !rows.length || !list.current) return false;
      focusRoute(list.current, "person", "key style list key", { preventScroll: true });
    },
  });
  const rowKeys = useListKeys({
    onCommand: (command) => {
      if (!rows.length) return false;
      switch (command) {
        case "list.next":
          pick(stepSelection(current, 1, rows.length));
          return;
        case "list.previous":
          pick(stepSelection(current, -1, rows.length));
          return;
        case "list.first":
          return pick(0);
        case "list.last":
          return pick(rows.length - 1);
        case "list.open":
          return void submit();
        case "list.search":
          return void focusRoute(field.current, "person", "key style list key");
        case "list.leave":
          // First Escape: suggestions close, the prompt has the keyboard.
          setDismissed(text);
          return void focusRoute(field.current, "person", "key style list key");
        default:
          return false;
      }
    },
  });
  const rowsKeyDown = (event: React.KeyboardEvent<HTMLDivElement>) => {
    rowKeys(event);
    const plain = !event.shiftKey && !event.altKey && !event.metaKey && !event.ctrlKey;
    if (event.defaultPrevented || event.key !== "Enter" || !plain || event.nativeEvent.isComposing) return;
    event.preventDefault();
    submit();
  };
  const keyDown = (event: KeyboardEvent) => {
    // Showing shortcut hints isn't input: the host refreshes lists at first use.
    if (MODIFIER_KEYS.has(event.key)) return;
    touch();
    if (composing.current || event.isComposing || event.keyCode === 229) return;
    const input = field.current;
    const state = fieldText();
    if (!input) return;
    // Profile search, command list and shell mode keep their own Escape.
    if (!profilePick && !commandsOpen && !shell) {
      fieldKeys(event);
      if (event.defaultPrevented) return;
    }
    if (profilePick) {
      // Profile search keeps the rows' keys; Escape, or Backspace in an empty field, goes back.
      if (event.key === "Escape" || (event.key === "Backspace" && !state.value)) {
        event.preventDefault();
        leaveProfilePick();
        return;
      }
      const step = listStep(event) ?? (event.key === "Tab" && !event.shiftKey ? 1 : undefined);
      if (step && rows.length) {
        event.preventDefault();
        pick(stepSelection(current < 0 ? 0 : current, step, rows.length));
      } else if (event.key === "Enter") {
        event.preventDefault();
        submit();
      }
      return;
    }
    if (commandsOpen) {
      if (event.key === "Escape") {
        event.preventDefault();
        setCommandDismissed(text);
        return;
      }
      if (event.key === "ArrowDown" || event.key === "ArrowUp") {
        event.preventDefault();
        setCommandActive(
          (commandIndex + (event.key === "ArrowDown" ? 1 : menuMatches.length - 1)) % menuMatches.length,
        );
        setCommandArrowedAt(menuWord);
        return;
      }
      // As in chat (slashCommands.ts returnPicks): Tab and plain Return pick the highlighted row (Return runs a no-argument command name). Shift-/Cmd-/other Return keep their meaning.
      const plain = !event.shiftKey && !event.altKey && !event.metaKey && !event.ctrlKey;
      const match = menuMatches[commandIndex];
      if (
        plain &&
        (event.key === "Tab" ||
          (event.key === "Enter" &&
            returnPicks(match, menuQuery ?? "", commandArrowedAt !== undefined, atOpen ? undefined : commandAt?.mark)))
      ) {
        event.preventDefault();
        pickCommand(match!.command);
        return;
      }
    }
    // The emoji list owns arrows, Return, Tab and Esc while shown, as in chat.
    if (emoji.keyDown(event)) return;
    if (isStashKey(event) && !shell) {
      event.preventDefault();
      toggleStash();
      return;
    }
    if (shell) {
      if (event.key === "Enter") {
        event.preventDefault();
        const liveText = input.value();
        const liveTyped = liveText !== text ? input.agentText(liveText) : typed;
        const command = liveTyped.trim();
        if (command) props.onShell(command);
      } else if (event.key === "Escape" || (event.key === "Backspace" && state.selectionEnd === 0)) {
        // Leaves shell mode; what was typed stays in the field.
        event.preventDefault();
        setShell(false);
      }
      return;
    }
    // Inline view only: strip attachments go by their × (ComposerBox's Backspace).
    const placed = attachmentView === "strip" ? undefined : new Set(input.inlineIds());
    const backspaced = placed
      ? backspacedAttachment(
          event,
          input.atStart(),
          attachments.filter((chip) => !placed.has(chip.id)),
        )
      : undefined;
    if (backspaced) {
      event.preventDefault();
      inline.remove(backspaced.id);
      return;
    }
    wholeSelection.current =
      state.value !== "" && state.selectionStart === 0 && state.selectionEnd === state.value.length;
    const plain = !event.ctrlKey && !event.metaKey && !event.altKey && !event.shiftKey;
    const rowsCurrent = input.value() === text;
    const completion =
      rowsCurrent && plain && state.selectionStart === state.value.length && state.selectionEnd === state.value.length
        ? inlineCompletion(typed, rows)
        : undefined;
    if ((event.key === "ArrowRight" || event.key === "End") && completion) {
      event.preventDefault();
      input.writeText(completion, completion.length, completion.length);
      return;
    }
    // ← and → on an arrow-picked row return to the text, moving the caret at once (default action,
    // no preventDefault). Return then sends the prompt. The top row typing selects stays, so ← to fix
    // an address typo keeps Return opening it.
    if (plain && kept >= 0 && rows.length && (event.key === "ArrowLeft" || event.key === "ArrowRight")) {
      pick(-1);
      return;
    }
    // A launch row's folder completes like a shell (Tab, → and End): the field takes the folder and a
    // slash, then lists subfolders (launchRows.ts `fill`). Only the row typing lit fills; on a row
    // stepped to, Tab steps on.
    const fillRow = rowsCurrent && kept < 0 ? rows[current >= 0 ? current : defaultSelection(rows)] : undefined;
    const fill = fillRow?.type === "launch" ? fillRow.fill : undefined;
    if (
      event.key === "Tab" &&
      plain &&
      fill &&
      fill !== typed &&
      state.selectionStart === state.value.length &&
      state.selectionEnd === state.value.length
    ) {
      event.preventDefault();
      input.writeText(fill, fill.length, fill.length);
      return;
    }
    if (event.key === "Tab" && plain && rows.length && current < rows.length - 1) {
      // Tab steps the open suggestions, as in Chrome's omnibox; Enter still acts. From the last row
      // with none open, and always for Shift-Tab, focus moves on so the keyboard can leave the field.
      event.preventDefault();
      pick(stepSelection(current, 1, rows.length));
      return;
    }
    // Until the arrows pick a row (the top row typing lights is not a pick), a multi-line or wrapped
    // prompt keeps ↑ and ↓ for the caret, as in the chat composer; rows get them from the first (↑)
    // or last (↓) line. Once a row is picked, the arrows step rows.
    const step = kept < 0 && movesCaretInPrompt(event, state, input) ? undefined : listStep(event);
    if (step && rows.length) {
      event.preventDefault();
      pick(stepSelection(current, step, rows.length));
    } else if (step && dismissed !== undefined && text) {
      // Down or Up on closed suggestions opens them again.
      event.preventDefault();
      setDismissed(undefined);
    } else if (event.key === "Enter" && event.shiftKey && !event.metaKey && !event.ctrlKey && !event.altKey) {
      // Shift-Return adds a line, as in the chat composer: the field keeps its own newline.
    } else if (event.key === "Enter" && event.metaKey && !event.shiftKey && !event.ctrlKey && !event.altKey) {
      event.preventDefault();
      askTyped();
    } else if (event.key === "Enter" && event.altKey && !event.metaKey && !event.ctrlKey && !event.shiftKey) {
      // Option-Return, as in Chrome's omnibox: an address or search opens as a new tab; plain Return
      // navigates this tab.
      event.preventDefault();
      submit(true);
    } else if (event.key === "Enter") {
      event.preventDefault();
      submit();
    } else if (event.key === "Escape") {
      // First Escape closes the suggestions, the next leaves the field; text stays.
      event.preventDefault();
      if (rows.length) setDismissed(input.value());
      else fieldElement()?.querySelector<HTMLElement>(".ProseMirror")?.blur();
    }
  };
  const browsePending = useRef(false);
  const browseAlive = useRef(true);
  useEffect(() => {
    browseAlive.current = true;
    return () => {
      browseAlive.current = false;
      projectChoice.current += 1;
      browsePending.current = false;
    };
  }, []);
  const [browseError, setBrowseError] = useState<string>();
  const chooseNewProject = () => {
    placePicked.current = true;
    setLocalGitHubPick(undefined);
    // A new folder is this Mac's: the next new chat starts on This Mac too (lastNewChatPlace.ts).
    if (machine) rememberNewChatPlace({ kind: "local" });
    projectChoice.current += 1;
    setBrowseError(undefined);
    setNewProjectError(undefined);
    props.onCloudMachinePicked?.(undefined);
    saved.pick(undefined);
    setMachine(undefined);
    touch();
    setNone(false);
    // A new folder is this Mac's: a Cloud or Sandboxed pick reverts to this Mac.
    if (props.runMode && props.runMode.mode !== "persistent") pickRunMode("persistent");
    // A folder kept from a failed start belongs to that choice; a new choice makes its own.
    newProjectMade.current = undefined;
    setNewProject((before) => before ?? {});
    requestAnimationFrame(() => field.current?.focus());
  };
  /// A person-picked folder (chip, Add folder…, widget card) becomes the next New Tab's default, like
  /// a started chat's folder (newtab/startedProject.ts). New Worktree results, No folder and GitHub
  /// repos are no default (rememberStartedProject keeps only this Mac's project folders).
  const rememberPick = (cwd: string) => {
    // Only this Mac's pages: other machines' folders (SSH or Cloud tab pages) are never its default.
    if (props.startsRemote || (snapshot.origin !== undefined && snapshot.origin !== "local")) return;
    if (!githubFolderRepo(cwd)) rememberStartedProject(cwd, callNative);
  };
  const pickProjectByPerson = (typedCwd?: string) => {
    const cwd = typedCwd === undefined ? undefined : pickedFolderPath(typedCwd, home);
    pickProject(cwd);
    if (cwd) rememberPick(cwd);
  };
  const pickProject = (typedCwd?: string, repository?: string) => {
    // A typed `~/…` (the folder menu's "Use ~/…" row) is the folder under this Mac's home: This Mac's start has
    // the host expand it, but a Cloud start names only an absolute path (sourcePickerModel.ts cloudV2ChipFolder),
    // so the chip read the folder and the Cloud chat started in none.
    const cwd = typedCwd === undefined ? undefined : pickedFolderPath(typedCwd, home);
    placePicked.current = true;
    if (!repository && heldAsk.current) {
      heldAsk.current = undefined;
      giveBackClone();
    }
    setLocalGitHubPick(cwd && repository ? { cwd, name: repository } : undefined);
    // A folder here moves the chat off another machine onto This Mac, for the next new chat too.
    if (machine) rememberNewChatPlace({ kind: "local" });
    projectChoice.current += 1;
    setBrowseError(undefined);
    setNewProject(undefined);
    // A folder made for a failed start is New project's only while it stays the choice.
    newProjectMade.current = undefined;
    // A folder choice starts this draft on this Mac; drop any earlier Cloud target so the next
    // keystroke cannot wake that stale machine.
    props.onCloudMachinePicked?.(undefined);
    // A folder picked anywhere (a widget card's project) replaces a saved environment and is on this Mac.
    saved.pick(undefined);
    setMachine(undefined);
    touch();
    setPicked(true);
    setNone(cwd === undefined);
    setProject(cwd);
    // With Cloud picked too: the host grants it on this click so the Cloud start can copy it (cmux#53226).
    if (cwd && !isCloneFolder(cwd)) props.onProjectPicked?.(cwd);
    if (!cwd) setCloudFolderWaiting(false);
    field.current?.focus();
    // The folder menu returns focus to its button as it closes; the field takes it after, so Return
    // sends instead of reopening the menu.
    requestAnimationFrame(() => field.current?.focus());
  };
  // A machine picked in the location row starts the chat there; the prompt retakes the keyboard, as
  // after a folder pick (the picker returns no focus itself).
  const pickMachine = (next?: { peer: string; folder?: string }) => {
    placePicked.current = true;
    if (heldAsk.current) {
      heldAsk.current = undefined;
      giveBackClone();
    }
    setLocalGitHubPick(undefined);
    // The next new chat, here or in a new workspace, starts on this machine too (cmux#46019).
    rememberNewChatPlace(next ? { kind: "machine", peer: next.peer } : { kind: "local" });
    // Newer than any worktree still on its way (`projectChoice`).
    projectChoice.current += 1;
    setBrowseError(undefined);
    setNewProject(undefined);
    // A folder made for a failed start is New project's only while it stays the choice.
    newProjectMade.current = undefined;
    pickPeerForCloud(next?.peer);
    saved.pick(undefined);
    touch();
    // A machine picked with a folder (the location row picks its first known one) is a project pick:
    // the chat starts there, so No folder ends. A machine alone keeps the choice.
    if (next?.folder) setNone(false);
    setMachine(next);
    field.current?.focus();
    requestAnimationFrame(() => field.current?.focus());
  };
  // This Mac's chats plus chats on acpmux's machines (their folders there); a Cloud host acpmux
  // does not list is no place to start from this page. Refiltered only when where a chat runs
  // changes (`SessionsBy`), so another chat's status or title doesn't re-read the composer's lists.
  const [startablePlaces] = useState(
    () => new SessionsBy((session) => [session.cwd, session.peer, session.hostKind, session.host]),
  );
  const placedChats = useMemo(() => startablePlaces.of(snapshot.sessions), [startablePlaces, snapshot.sessions]);
  const startableSessions = useMemo(
    () => placedChats.filter((session) => session.peer || session.hostKind !== "cloud"),
    [placedChats],
  );
  /// A failed New Worktree; `retry` is set when the notice can resend the same ask (a saved
  /// environment's send resends from the field, which keeps its prompt).
  const [worktreeError, setWorktreeError] = useState<{ retry?: () => void }>();
  // A saved environment's chat: on its machine, in its folder there, or on this computer in a new
  // worktree of its folder (host makes it first; a refusal shows above the card, prompt stays).
  const worktreePending = useRef(false);
  function askInEnvironment(
    picked: SavedEnvironment,
    agent: string,
    prompt: string,
    model?: string,
    sentAttachments?: ComposerAttachment[],
  ) {
    const extra = sentAttachments?.length ? sentAttachments : undefined;
    if (picked.kind === "ssh")
      return requestChat(agent, prompt, picked.folder, model, undefined, extra, {
        peer: picked.host,
      });
    if (!picked.worktree || !picked.folder || !props.onNewWorktree)
      return requestChat(agent, prompt, picked.folder, model, undefined, extra, {});
    if (worktreePending.current) return;
    worktreePending.current = true;
    setWorktreeError(undefined);
    // No chat started: the create buttons work again (startChat set `created`).
    const unstarted = () => {
      worktreePending.current = false;
      created.current = false;
    };
    void props.onNewWorktree(picked.folder).then(
      (folder) => {
        if (!folder) return unstarted();
        worktreePending.current = false;
        requestChat(agent, prompt, folder, model, undefined, extra, {});
      },
      (error: unknown) => {
        unstarted();
        console.warn("agent pane: New Worktree failed", error);
        setWorktreeError({});
      },
    );
  }
  // New Project's chat: acpmux makes the folder and repository, then the chat starts there as in a
  // picked folder, asked to serve what it builds; its first local page opens beside it (App.tsx
  // takeProjectPreview). A refusal shows above the card, prompt stays. A resend after a failed start
  // reuses the folder made for that name, never `name-2`.
  function askInNewProject(agent: string, prompt: string, model?: string, sentAttachments?: ComposerAttachment[]) {
    if (newProjectPending.current || !props.onNewProject) return;
    newProjectPending.current = true;
    setNewProjectError(undefined);
    const extra = sentAttachments?.length ? sentAttachments : undefined;
    const name = projectSlug(newProject?.name ?? "") || projectNameFrom(prompt);
    const made = newProjectMade.current?.name === name ? newProjectMade.current.folder : undefined;
    // The choice this send belongs to: a folder picked, or the page gone, while acpmux makes the
    // folder starts no chat there (as a worktree's late reply, `projectChoice`).
    const choice = projectChoice.current;
    const current = () => browseAlive.current && choice === projectChoice.current;
    void (made ? Promise.resolve(made) : props.onNewProject(name)).then(
      (folder) => {
        newProjectPending.current = false;
        if (!current()) {
          created.current = false;
          return;
        }
        newProjectMade.current = { name, folder };
        awaitProjectPreview(folder);
        requestChat(agent, newProjectPrompt(prompt), folder, model, undefined, extra, {});
      },
      (error: unknown) => {
        newProjectPending.current = false;
        created.current = false;
        console.warn("agent pane: New Project failed", error);
        const reason = error instanceof NewProjectUnsupported ? error.message : knownRefusalText(error);
        if (current()) setNewProjectError(reason ? { reason } : {});
      },
    );
  }
  /// Returns the checkout's choice number (`projectChoice`) a held ask waits on.
  const newWorktreeHere = (cwd: string, github?: { repo: string; candidates: string[] }): number | undefined => {
    const onNewWorktree = props.onNewWorktree;
    if (!onNewWorktree) return undefined;
    setWorktreeError(undefined);
    const choice = ++projectChoice.current;
    if (github) setLocalGitHubPick({ name: github.repo });
    // A later choice replaced this checkout: drop its pick still awaiting a folder, so Send never
    // stays held behind an unwanted checkout (e.g. a saved environment chosen meanwhile).
    const dropReplaced = () => {
      if (held()) giveBackClone();
      setLocalGitHubPick((pick) => (pick && !pick.cwd && pick.name === github?.repo ? undefined : pick));
    };
    // The ask Return held for this checkout, if still the held one.
    const held = () => heldAsk.current?.choice === choice;
    void onNewWorktree(cwd, github).then(
      (folder) => {
        if (choice !== projectChoice.current) return dropReplaced();
        if (folder) {
          pickProject(folder, github?.repo);
          if (held()) setHeldReady(folder);
        } else {
          if (held()) {
            heldAsk.current = undefined;
            giveBackClone();
          }
          setLocalGitHubPick(undefined);
        }
      },
      (error: unknown) => {
        console.warn("agent pane: New Worktree failed", error);
        if (choice !== projectChoice.current) return dropReplaced();
        if (held()) {
          heldAsk.current = undefined;
          giveBackClone();
        }
        setLocalGitHubPick(undefined);
        // retry-prompt-ok: New Worktree makes a git worktree and branch on disk; the person chooses to again.
        setWorktreeError({ retry: () => void newWorktreeHere(cwd, github) });
      },
    );
    return choice;
  };
  const browseProject = (request?: BrowseRequest) => {
    if (!browseAlive.current) return Promise.resolve(undefined);
    if (browsePending.current) return Promise.resolve(BROWSE_BUSY);
    const choice = ++projectChoice.current;
    browsePending.current = true;
    setBrowseError(undefined);
    return Promise.resolve()
      .then(() => props.onBrowseProject?.(request))
      .then((cwd) => {
        if (choice !== projectChoice.current) return undefined;
        if (typeof cwd !== "string" || cwd.length === 0) return cwd;
        if (request?.deferPick) return cwd;
        pickProjectByPerson(cwd);
        return cwd;
      })
      .then(undefined, (error: unknown) => {
        if (choice !== projectChoice.current) return undefined;
        if (request?.deferPick) throw error;
        setBrowseError(browseFailureMessage(error));
        return undefined;
      })
      .finally(() => {
        browsePending.current = false;
      });
  };
  // A saved environment owns its draft and browse failure state; a folder chosen there must not
  // replace the New Tab project until the environment is saved.
  const browseSavedEnvironment = (request?: BrowseRequest) => browseProject({ ...request, deferPick: true });
  const Chips = props.chips;
  const chooser = useRef<HTMLInputElement>(null);
  /// The Cards template (u2851): the field is its own pill, chips under it. The chat composer's box
  /// replaces it.
  const pill = template === "cards" && !chatBox;

  const onPlusCommand = props.onPlusCommand;
  const plusSearchRows = composerPlusSearchExtensions(t);
  /// The + search the app refused (off, or not for this tab), shown over the composer until the next
  /// pick or prompt edit.
  const [plusRefusal, setPlusRefusal] = useState<{ action: string; text: string }>();
  const plusRefused = plusRefusal && plusRefusal.text === text ? plusRefusal.action : undefined;
  const runPlusSearch = (id: string) => {
    setPlusRefusal(undefined);
    const action = plusSearchRows.find((row) => row.id === id)?.name ?? id;
    const asked = textRef.current;
    void onPlusCommand?.(id).catch(() => setPlusRefusal({ action, text: asked }));
  };
  const attachmentPicker = (
    <>
      <input
        ref={chooser}
        className="acpmux-attach-input"
        type="file"
        multiple
        hidden
        aria-label={t("composer.attach")}
        onChange={(event) => {
          const files = [...(event.currentTarget.files ?? [])];
          // Clear the chooser so picking the same file again still fires change.
          event.currentTarget.value = "";
          // The host says where each came from, as for the chat composer's chooser.
          void attach(files, true, "choose");
        }}
      />
      {/* The chat composer's + (ComposerPlusMenu): Attach files or images, then Search chats and
          Search pages. The page has no folder to search files in, no capture host, no @ and no
          slash list behind +, so it offers those rows of the registry only. */}
      <ComposerPlusMenu
        className={`acpmux-newtab-plus${split ? " nt-split-plus" : ""}`}
        // The card's + is in the bar under the field: its menu opens down over the page, not the field.
        {...(split ? { menuSide: "bottom" as const } : {})}
        entries={composerPlusRegistry({
          translate: t,
          canCapture: false,
          ...(onPlusCommand ? { extensions: plusSearchRows } : {}),
        }).filter((entry) => entry.id === "add.files" || (entry.section === "files" && entry.id !== "files.search"))}
        onCommand={(id) => {
          if (id === "composer.attachFiles") chooser.current?.click();
        }}
        onExtension={runPlusSearch}
        onSlash={() => {}}
      />
    </>
  );
  // A blank local page can become a shell in place. Never replace a draft or
  // substitute a local shell for a remote, sandbox or pending project.
  const offerTerminal =
    props.onCreate &&
    !text &&
    !attachments.length &&
    !reading.length &&
    !listening &&
    !shell &&
    starting === undefined &&
    !props.cloudStarting &&
    !runsElsewhere &&
    !newProject &&
    !pendingGitHubFolder &&
    !projectPending;
  // Where the chat starts: the folder Enter asks in (askFolder), picked as in the agent composer's
  // location strip; never the inherited home ~ (cx-7fje0).
  const newProjectDerived = newProject ? projectNameFrom(text) : "";
  const folderStrip = (
    <div className="nt-location" data-project-pending={projectPending || undefined} onPointerDownCapture={touch}>
      <ComposerContext
        trailing={
          offerTerminal && (
            <Tooltip label={nt("create.terminal")}>
              <Button
                className="nt-open-terminal"
                variant="ghost"
                size="sm"
                aria-label={nt("create.terminal")}
                onClick={(event) => {
                  if (event.detail < 2) void create("terminal", true);
                }}
              >
                <Icon name="terminal" size={14} />
                <span>{nt("create.terminal")}</span>
              </Button>
            </Tooltip>
          )
        }
        // As the chat composer says it (Composer.tsx): without it the New Tab page's strip never listed Cloud v2's
        // machines under Add project ("None yet") and never read their list for a Cloud draft.
        cloudV2={cloudV2On(snapshot.catalog)}
        summary={{
          ...chipSnapshot.summary,
          sessionId: chipSnapshot.summary?.sessionId ?? "",
          ...(machine
            ? { peer: machine.peer, cwd: machine.folder }
            : askFolder && !newProject
              ? { cwd: askFolder }
              : pendingGitHubFolder && !newProject
                ? { cwd: pendingGitHubFolder }
                : { cwd: undefined }),
        }}
        // Every machine acpmux lists (`_acpmux/status`), as in the chat composer: a pick starts the chat
        // there (screenActions onAsk with its `peer`).
        sessions={startableSessions}
        peers={snapshot.peers ?? NO_PEERS}
        {...(snapshot.peerKinds ? { peerKinds: snapshot.peerKinds } : {})}
        {...(snapshot.peerConnected ? { peerConnected: snapshot.peerConnected } : {})}
        {...(snapshot.peerStates ? { peerStates: snapshot.peerStates } : {})}
        {...(snapshot.peerResources ? { peerResources: snapshot.peerResources } : {})}
        {...(snapshot.peerLinks ? { peerLinks: snapshot.peerLinks } : {})}
        {...(props.onRefreshMachines ? { onRefreshMachines: props.onRefreshMachines } : {})}
        onComputer={(computer) => pickMachine(computer === "local" ? undefined : { peer: computer })}
        onCloudMachinePicked={(machine) => {
          if (machine) props.onCloudMachinePicked?.(machine);
        }}
        {...(props.machineName ? { localName: props.machineName } : {})}
        projectChoices={props.projects ?? NO_PROJECTS}
        pickedBefore={cloudDefault ?? (picked && !checkedOutRepo ? project : cloudMode ? cloudChipFolder : undefined)}
        onProject={(cwd, peer) => (peer ? pickMachine({ peer, folder: cwd }) : pickProject(cwd))}
        onFolderPicked={rememberPick}
        onNoProject={() => pickProject(undefined)}
        onCloudFolderWaiting={setCloudFolderWaiting}
        sourceRepository={localGitHubPick?.cwd ? { name: localGitHubPick.name, cwd: localGitHubPick.cwd } : undefined}
        cloningRepository={localGitHubPick?.cwd ? undefined : localGitHubPick?.name}
        {...(props.environments && props.onNewWorktree
          ? {
              // The pick is the chip's choice only; Return checks it out (askChat).
              onGitHubHere: (repo: string, candidates: string[]) => {
                deferredGitHub.current = { repo, candidates };
                pickProject(githubFolder(repo));
              },
              onNewWorktree: newWorktreeHere,
            }
          : {})}
        onCloneRepository={props.onCloneRepository}
        noProject={none && !newProject}
        {...(props.onNewProject
          ? {
              onNewProject: chooseNewProject,
              newProject: !!newProject,
              newProjectName: newProject && (
                <NewProjectName
                  {...(newProject.name !== undefined ? { name: newProject.name } : {})}
                  derived={newProjectDerived}
                  onName={(name) => setNewProject({ name })}
                  onDone={() => field.current?.focus()}
                />
              ),
            }
          : {})}
        {...(props.onBrowseProject ? { onBrowseProject: browseProject } : {})}
        {...(props.environments ? { environments: true } : {})}
        {...(props.onConnect ? { onConnect: props.onConnect, connectOnlyWhenEmpty: !props.environments } : {})}
        {...(props.environments && props.runMode
          ? { runMode: { ...props.runMode, onMode: (mode: RunMode) => pickRunMode(mode) } }
          : {})}
        {...(props.extraFolders ? { extraFolders: props.extraFolders } : {})}
        {...(saved.on
          ? {
              saved: {
                environments: saved.list,
                ...(environment ? { current: environment.id } : {}),
                onPick: (id: string) => {
                  projectChoice.current += 1;
                  setBrowseError(undefined);
                  // The environment replaces a GitHub checkout still on its way.
                  setLocalGitHubPick(undefined);
                  // An environment is where the chat starts: New project's folder no longer is.
                  setNewProject(undefined);
                  newProjectMade.current = undefined;
                  touch();
                  // Saved environments are local/SSH destinations, never account Cloud machines.
                  props.onCloudMachinePicked?.(undefined);
                  // A local one starts on this Mac: an earlier machine pick no longer applies.
                  if (saved.list.find((other) => other.id === id)?.kind === "local") setMachine(undefined);
                  saved.pick(id);
                  requestAnimationFrame(() => field.current?.focus());
                },
                onClear: () => {
                  projectChoice.current += 1;
                  setBrowseError(undefined);
                  setLocalGitHubPick(undefined);
                  props.onCloudMachinePicked?.(undefined);
                  saved.pick(undefined);
                },
                onCreate: () => saved.edit(null),
                onEdit: (id: string) => saved.edit(saved.list.find((other) => other.id === id)),
              },
            }
          : {})}
      />
    </div>
  );
  // SSH machines a saved environment can name (acpmux's `ssh://` peers) and their folders.
  const sshMachines = useMemo(
    () => (snapshot.peers ?? []).filter((peer) => snapshot.peerKinds?.[peer] === "ssh"),
    [snapshot.peers, snapshot.peerKinds],
  );
  const machineFolders = (machine: string) =>
    [
      ...new Set(
        snapshot.sessions.filter((session) => session.peer === machine && session.cwd).map((session) => session.cwd!),
      ),
    ].map((cwd) => ({ id: cwd, label: projectLabel(cwd) }));
  const environmentPanel = saved.on && saved.editing !== undefined && (
    <SavedEnvironmentPanel
      key={saved.editing?.id ?? "new"}
      {...(saved.editing ? { environment: saved.editing } : {})}
      initial={{ kind: "local", ...(askFolder ? { folder: askFolder } : {}) }}
      folders={(props.projects ?? [])
        .filter((choice) => !isAgentHome(choice.cwd))
        .map((choice) => ({ id: choice.cwd, label: choice.label }))}
      {...(props.onBrowseProject ? { onBrowse: browseSavedEnvironment } : {})}
      machines={sshMachines}
      machineFolders={machineFolders}
      {...(props.onConnect ? { onConnectSSH: () => props.onConnect!("ssh") } : {})}
      onSave={async (draft) => {
        await saved.save(draft);
        props.onCloudMachinePicked?.(undefined);
      }}
      onRemove={saved.remove}
      onClose={() => {
        saved.edit(undefined);
        requestAnimationFrame(() => field.current?.focus());
      }}
    />
  );
  // Button row: right-click shows the mic hidden from its own menu (composerChrome.tsx); no context
  // ring on this page.
  const pickers = (
    <ChromeArea className="acpmux-chrome-area" items={[chrome.dictation]}>
      {/* Without the split (a page with no chips) this row holds + and the actions and is the one
          the fit measures. */}
      <div
        ref={chatBox && !split ? foot : undefined}
        className="nt-pickers"
        data-footer-look={plainFooter ? "plain" : undefined}
        onPointerDownCapture={touch}
      >
        {!split && attachmentPicker}
        {/* The folder Enter asks in (screenActions: the picked project, else the tab's), so a pick's
        switch is the one Enter reuses. */}
        {!split && Chips && (
          <ChipsSlot
            chips={Chips}
            snapshot={chipSnapshot}
            {...(chipFolder ? { cwd: chipFolder } : {})}
            onAddAgent={openSetup}
          />
        )}
        <span className="acpmux-composer-actions">
          {!shell && <StashedChip drafts={stashed} onRestore={unstash} chat={stashChat} />}
          {props.accessory}
          {/* Send: a click does what Return does (a prompt, a row, or a shell command). Cards draws
              none, as Aside's New Tab: Return sends. Its glyph is Return's: the arrow for a prompt,
              the row's own glyph for a command, an address or a switch. */}
          {!pill &&
            (() => {
              const sendAuthBlocked = signedOut && !returnAction && !shell;
              const hasContent = Boolean(text.trim() || attachments.length || reading.length);
              return (
                <button
                  type="button"
                  className={
                    !sendAuthBlocked && hasContent ? "acpmux-send acpmux-send-ready nt-send" : "acpmux-send nt-send"
                  }
                  aria-label={returnAction ? returnLabel(nt, returnAction) : t("composer.send")}
                  title={
                    sendAuthBlocked
                      ? (targetAuthText ?? t("composer.sendTooltip"))
                      : returnAction
                        ? `${returnLabel(nt, returnAction)} (↩)`
                        : t("composer.sendTooltip")
                  }
                  data-returns={returnAction?.type}
                  aria-disabled={sendAuthBlocked || undefined}
                  // While dictating, Send ends the session and sends what it heard.
                  disabled={!sendAuthBlocked && !listening && !hasContent}
                  data-starting={starting !== undefined ? "" : undefined}
                  onClick={() => {
                    if (sendAuthBlocked) {
                      setSignInAsked(true);
                      if (!openAddAccount()) signInNow?.();
                      return;
                    }
                    send();
                  }}
                >
                  {/* While the chat starts (`starting`), in Send's own box: nothing else moves. */}
                  {starting !== undefined ? (
                    <Spinner size={14} loading />
                  ) : returnAction ? (
                    <Icon name={rowGlyphName(returnAction)} size={14} />
                  ) : (
                    <ArrowUpIcon />
                  )}
                </button>
              );
            })()}
        </span>
      </div>
    </ChromeArea>
  );
  // The page's lists: Recently Closed, recent chats. In the stage layout
  // they sit under the cards, over the composer.
  const lists = (
    <>
      {sections.closed && !minimal && <ClosedList items={closed} onReopen={(id) => props.onJump("closed", id)} />}
      {sections.chats !== "none" && !allChats && !minimal && (
        <ChatCards
          cards={cards}
          pending={props.chatsPending}
          variant={sections.chats}
          onOpen={openCard}
          {...(props.onOpenChatInTerminal ? { onOpenInTerminal: openCardInTerminal } : {})}
          {...(props.onColdArchive ? { onColdArchive: coldArchiveCard } : {})}
          {...(props.onPlace ? { onPlace: props.onPlace } : {})}
          {...(props.onEvacuate ? { onEvacuate: props.onEvacuate } : {})}
          {...(props.evacuate ? { evacuate: props.evacuate } : {})}
          {...(props.onBringBack ? { onBringBack: props.onBringBack } : {})}
          {...(props.onCancelEvacuate ? { onCancelEvacuate: props.onCancelEvacuate } : {})}
          onShowAll={props.onShowAll}
        />
      )}
      {allChats && props.loadChatsPage && props.onOpenChat && (
        <AllChatsList
          scrollParent=".nt-screen"
          load={props.loadChatsPage}
          onOpen={props.onOpenChat}
          active={activeCards.map((card) => ({
            id: card.sessionId,
            title: card.title,
            ...(card.harness ? { harness: card.harness } : {}),
            ...(card.icon ? { icon: card.icon } : {}),
            state: card.state,
            label:
              card.state === "failed"
                ? t("header.failed")
                : nt(`card.${card.state as "input" | "running" | "error" | "unread"}`),
          }))}
          leads={leads}
          onOpenActive={openCard}
          {...(props.onOpenChatInTerminal ? { onOpenInTerminal: props.onOpenChatInTerminal } : {})}
          {...(props.onViewChat ? { onViewOnly: props.onViewChat } : {})}
          {...(now !== undefined ? { now } : {})}
        />
      )}
    </>
  );
  // The composer: at the foot in the stage layout, else at the top. A model pick returns the
  // keyboard to the field (promptFocus.ts).
  const focusField = () => field.current?.focus();
  const hasAttachments = attachments.length > 0 || reading.length > 0;
  const placed = hasAttachments ? new Set(readyField?.inlineIds() ?? inlineTokenIds(text)) : undefined;
  const stripAttachments =
    attachmentView === "inline" && placed ? attachments.filter((item) => !placed.has(item.id)) : attachments;
  const stripPending = attachmentView === "inline" && placed ? reading.filter((item) => !placed.has(item.id)) : reading;
  const composerCard = (
    <PromptFocusProvider focus={focusField}>
      {/* One card, the agent composer's (Composer.tsx; Leo 2026-10-13): the field on top, then the
          bar with the agent's model chip, the mic and Send. The location strip with the project the
          chat starts in heads it, as text over the card (ComposerContext, the composer's own; hq#1957
          composer location strip; newtab/screen.css). */}
      <div
        ref={setComposer}
        className="nt-composer"
        data-focused={boxFocused ? "" : undefined}
        data-unsigned-strip={signedOut ? "" : undefined}
        data-cloud-starting={props.cloudStarting === true ? "true" : undefined}
        data-trailing-gap={trailingGap}
        data-icon-column={iconColumn}
        data-attachment-view={attachmentView}
      >
        {!signedOut && starting !== undefined && (
          // Read out, not drawn: a visible line pushed the card while the chat started (Leo, 2026-11-01:
          // "then the stupid bad layout shift"). Send's spinner shows the start.
          <output className="acpmux-hidden-label">
            {t("switch.starting", {
              agent: snapshot.catalog.find((entry) => entry.id === starting)?.name ?? starting,
            })}
          </output>
        )}
        {props.startNotice}

        {startError && (
          <StartFailure
            failure={startError}
            name={snapshot.catalog.find((entry) => entry.id === startError.harness)?.name ?? startError.harness ?? ""}
            onInstall={() => {
              setStartError(undefined);
              openSetup();
            }}
            onDismiss={() => setStartError(undefined)}
          />
        )}
        {worktreeError && (
          <WorktreeFailure
            {...(worktreeError.retry ? { onRetry: worktreeError.retry } : {})}
            onDismiss={() => setWorktreeError(undefined)}
          />
        )}
        {newProjectError && (
          <NewProjectFailure
            {...(newProjectError.reason ? { reason: newProjectError.reason } : {})}
            onDismiss={() => setNewProjectError(undefined)}
          />
        )}
        {browseError && props.onBrowseProject && (
          // retry-prompt-ok: Browse opens a folder picker the person answers; they can open it again.
          <BrowseFailure error={browseError} onRetry={browseProject} onDismiss={() => setBrowseError(undefined)} />
        )}
        {sandboxRefusal && props.runMode?.mode === "sandboxed" && (
          <output className="acpmux-switch-notice">
            <span role="alert">{t(sandboxFailureKey(sandboxRefusal) ?? "sandbox.error.failed")}</span>
          </output>
        )}
        {plusRefused && (
          <output className="acpmux-switch-notice">
            <span role="alert">{t("composer.offloadNotRun", { action: plusRefused })}</span>
          </output>
        )}
        {sandboxRefusal && props.runMode?.mode === "cloud" && (
          <output className="acpmux-switch-notice">
            <span role="alert">{sandboxRefusal}</span>
          </output>
        )}
        {props.runMode?.mode === "cloud" && props.cloudStatus}
        {/* Above the box: the project and machine strip, in every look (Cards draws it under the
            field). Leo 2026-10-29: "project and cloudness at the top ... and stop making them take
            up so much space"; the quiet row under the box keeps the mode and the model. */}
        {props.cloudHint && props.runMode && props.runMode.mode !== "cloud" && (
          <CloudChatHint onUse={() => pickRunMode("cloud")} onClose={props.cloudHint.onClose} />
        )}
        {heldClone && <LocalCloneStart draft={heldClone} />}
        {!pill && <div className="nt-above">{folderStrip}</div>}
        <div
          ref={setBox}
          className="ui-glass ui-glass-floats nt-composer-surface nt-box"
          // One material with its pickers and suggestions (composerStates.css, ONE MATERIAL FAMILY): the
          // App's popover glass, like the folder picker's Popover. No cover: the box is in the page flow,
          // so nothing scrolls under it to blur.
          data-host-glass="popover"
          data-focused={boxFocused ? "" : undefined}
          data-unsigned-strip={signedOut ? "" : undefined}
          inert={props.cloudStarting === true}
        >
          {signedOut &&
            (() => {
              const party = authBlocksSend(drawnAuth) && drawnAuth ? authParty(drawnAuth, t) : undefined;
              const isPlainLocalLogin =
                !authBlocksSend(drawnAuth) || (drawnAuth?.state === "signedOut" && party?.kind === "login");
              const isRouteAuthNeeded = drawnAuth?.state === "routeAuthNeeded" || party?.kind === "route";
              const routeCanTerminalLogin = isRouteAuthNeeded && canSessionLogin(drawnAuth);
              const brand = shortUnsignedBrand(signedOutAgent, party?.kind === "login" ? party.agent : undefined);
              const preferFallback = party?.kind === "cmux" || party?.kind === "apiKey" || isRouteAuthNeeded;
              const actionLabel =
                isRouteAuthNeeded && !routeCanTerminalLogin
                  ? "Switch account"
                  : preferFallback
                    ? authLoginText(drawnAuth, t)
                    : t("picker.addAccount");
              const onFallbackAction =
                isRouteAuthNeeded && !routeCanTerminalLogin
                  ? () => {
                      if (!openAccountsSwitcher() && !openAddAccount()) openModelSettings();
                    }
                  : signInNow;
              const lead =
                signInAsked && signInFirst
                  ? signInFirst
                  : isPlainLocalLogin && brand
                    ? `No ${brand} account connected.`
                    : undefined;
              const detail =
                isPlainLocalLogin && brand
                  ? "Add an account to send messages."
                  : (targetAuthText ?? "Add an account to send messages.");
              return (
                <UnsignedTopStrip
                  className="nt-signed-out"
                  {...(lead ? { lead } : {})}
                  detail={detail}
                  actionLabel={actionLabel}
                  preferFallback={preferFallback}
                  {...(onFallbackAction ? { onFallbackAction } : {})}
                />
              );
            })()}
          {/* Drawn out of the card's glass, above it, as the chat composer's (backdropLayer.tsx). */}
          {(commandsOpen || emoji.menu) && (
            <ComposerListAnchor box={box} inert={props.cloudStarting === true}>
              <ComposerListLayer>
                {commandsOpen ? (
                  <SlashMenu
                    mark={atOpen ? "@" : (commandAt?.mark ?? "/")}
                    matches={menuMatches}
                    active={commandIndex}
                    empty={t("composer.noMatchingCommands")}
                    onHover={setCommandActive}
                    onPick={pickCommand}
                  />
                ) : (
                  emoji.menu
                )}
              </ComposerListLayer>
            </ComposerListAnchor>
          )}
          {helpOpen && !commandsOpen && (
            <ComposerListAnchor box={box} inert={props.cloudStarting === true}>
              <ComposerListLayer>
                <HelpSheet
                  commands={slashCommands}
                  onInsert={(picked) => {
                    setHelpOpen(false);
                    setText(applyCommand("", 0, picked).text);
                    requestAnimationFrame(() =>
                      focusRoute(field.current, "person", "/help picked a command: the field"),
                    );
                  }}
                  onClose={() => {
                    setHelpOpen(false);
                    focusRoute(field.current, "person", "/help closed: the field");
                  }}
                />
              </ComposerListLayer>
            </ComposerListAnchor>
          )}
          {/* What was pasted on the field or dropped on the page, as a chat's composer shows it: inside
            the top of the box (Leo 2026-11-23, ask-525a5e502a: attachments sit within the top part of
            the composer, no shift). The field gives up the strip's band from its max height
            (screen.css), so a capped draft keeps the box's height and edges as they come and go. */}
          <AttachmentStrip
            attachments={stripAttachments}
            pending={stripPending}
            {...(command.error || attachError || heldForHost
              ? { error: command.error ?? attachError ?? t("composer.sendingWhenReady") }
              : {})}
            codex={harness === "codex"}
            // A strip chip's × also removes its node from the text (the strip view shows placed ones), so the
            // inline view restores none and the prompt sends none.
            onRemove={(id) => {
              inline.remove(id);
              field.current?.focus();
            }}
            onCancel={(id) => {
              inline.cancel(id);
              field.current?.focus();
            }}
            onExpand={inline.expand}
            originalFailures={originalFailures}
            onReorder={inline.reorder}
          />
          {/* A press anywhere on the field's row (its padding, the glyph) focuses the field, as a
            browser's address bar does; the text itself keeps its own press (caret, selection).
            Cursor rule (cx-d0d.80): the I-beam only over the text, the arrow elsewhere. */}
          {/* oxlint-disable-next-line jsx-a11y/no-static-element-interactions -- A pointer convenience only: the input inside is the control and takes the keyboard itself. */}
          <div
            className="nt-input"
            data-split={split || undefined}
            onMouseDown={(event) => {
              if (fieldElement()?.contains(event.target as Node)) setDismissed(undefined);
              focusFromRow(event);
            }}
          >
            {/* A prompt glyph (the Console's `>`) keeps a column of its own before the text; with
              none the text starts one gap after +, and shell mode's `!` stands in that gap. */}
            <div className="nt-field-slot" data-glyph-column={sections.prompt || undefined}>
              {(shell || sections.prompt) && (
                <span
                  className={shell ? "nt-input-glyph nt-shell-glyph" : "nt-input-glyph nt-prompt-glyph"}
                  aria-hidden="true"
                >
                  {shell ? "!" : ">"}
                </span>
              )}
              {/* The shared editor keeps attachments at their place in the text. A long draft
              wraps and grows to its cap, then scrolls; Return still sends. */}
              <MarkdownField
                ref={field}
                className="nt-field"
                value={text}
                placeholder={
                  shell ? t("composer.shellPlaceholder") : dictating ? t("dictation.listening") : placeholder
                }
                multiline
                literal={shell}
                plainInput
                onReady={() => {
                  inline.ready();
                  setReadyField(field.current);
                }}
                onBeforeInput={(data, state) =>
                  shell
                    ? false
                    : state.paste && !state.composing
                      ? pastedChips.take(data)
                      : emoji.beforeInput(data, state)
                }
                onCaret={() => {
                  const current = field.current;
                  if (current) {
                    const value = current.value();
                    const query = current.mentionWord();
                    setPromptMention((prev) => updatePromptMention(prev, value, query));
                  }
                }}
                onChange={(value) => {
                  const query = field.current?.mentionWord();
                  setPromptMention((prev) => updatePromptMention(prev, value, query));
                  // The editor canonicalizes escaping on mount; that is still the untouched location, not a typed
                  // draft, so no suggestions and no held web swap.
                  if (!fieldReady && field.current?.agentText(value) === originalLocation.current) {
                    setUntouchedText(value);
                    setText(value);
                    return;
                  }
                  bootSwapEdited.current = true;
                  inline.edited(value);
                  edit(value);
                }}
                onKeyDown={keyDown}
                onCompositionChange={(value) => {
                  composing.current = value;
                }}
                onSubmit={() => submit()}
                onFirstInput={touch}
                slashNames={commandNames}
                onSlash={setCommandTrigger}
                onEmoji={emoji.onEmoji}
                transformPaste={shell ? undefined : emoji.transformPaste}
                onInlineViews={!shell ? inline.onInlineViews : undefined}
                isInlineAttachment={!shell ? inline.known : undefined}
                inlineHidden={attachmentView === "strip"}
                attributes={{
                  [WEB_SWAP_KEPT_TEXT]: "",
                  "data-focus-ring": "none",
                  "aria-label": shell ? t("composer.shell") : placeholder,
                  "data-dictation-listening": dictating && !shell ? "" : undefined,
                  "aria-controls": commandsOpen ? "acpmux-slash-menu" : emoji.at ? "acpmux-emoji-menu" : "nt-rows",
                  "aria-activedescendant": commandsOpen
                    ? `acpmux-slash-${commandIndex}`
                    : emoji.at
                      ? `acpmux-emoji-${emoji.selected}`
                      : rows[current]
                        ? `nt-row-${current}`
                        : undefined,
                  // One completion UI: system spellcheck and inline predictions stay off while the slash list
                  // shows, as in the chat composer.
                  spellcheck: spellChecking && !shell && !commandsOpen && !emoji.at ? "true" : "false",
                  autocapitalize: "off",
                  autocorrect: "off",
                  writingsuggestions: commandsOpen || emoji.at ? "false" : undefined,
                }}
              />
              {/* The attachments placed in the text draw inside the field at their place, as Messages
                shows them, each with its remove and cancel (the strip below leaves them out). */}
              {!shell && attachmentView !== "strip" && inline.chips}
            </div>
            {/* The card's bar, under the field (Lucas 2026-11-25, newtab-composer-lab "Unified Card"): +, the
              quiet row (the mode, model and effort), then the mic and Send, one grid row (screen.css), in the
              order they read and tab. */}
            {split && attachmentPicker}
            {split && Chips && (
              <div className="nt-foot" onPointerDownCapture={touch}>
                <ComposerFoot ref={foot} plain={plainFooter}>
                  <ChipsSlot
                    chips={Chips}
                    snapshot={chipSnapshot}
                    {...(chipFolder ? { cwd: chipFolder } : {})}
                    onAddAgent={openSetup}
                  />
                </ComposerFoot>
              </div>
            )}
            {split && pickers}
          </div>
          {dropHost && (
            <DropOverlay state={drop} onLanded={dropLanded} container={dropHost} landingTarget={dropLandingTarget} />
          )}
          {command.input}
          {!pill && !split && pickers}
        </div>
        {/* Cards (u2851): the project, the agent's chips and the mic are a row under the field, as
            Aside's New Tab draws them; it steps aside while the suggestions show. */}
        {pill && (
          <div className="nt-toolbar">
            {folderStrip}
            {pickers}
          </div>
        )}
      </div>
    </PromptFocusProvider>
  );
  // Stage cards: the project card and suggested actions, side by side in one column.
  const stageCards = (
    <div className="nt-stage-cards">
      {!cloudMode && (
        <EnvironmentCard
          projects={props.projects ?? []}
          {...(envFolder ? { current: envFolder } : {})}
          noProject={none}
          {...(props.machineName ? { machineName: props.machineName } : {})}
          onPick={(cwd) => pickProjectByPerson(cwd)}
          onNoProject={() => pickProject(undefined)}
          {...(props.onBrowseProject ? { onBrowse: browseProject } : {})}
        />
      )}
      <SuggestionsCard attention={needsYou} onOpen={openCard} />
    </div>
  );
  // The person's widgets (cmux.widget/1): nothing until a widget app is installed.
  const widgetGrid = !allChats && <NewTabWidgets />;
  const playerAndLists = (
    <>
      {widgetGrid}
      {!allChats && <NowPlayingPlayer {...(props.onNowPlaying ? { onCommand: props.onNowPlaying } : {})} />}
      {lists}
    </>
  );
  const page = (
    <div
      ref={screen}
      className="nt-screen"
      data-shell={shell || undefined}
      data-template={template}
      data-pill={pill || undefined}
      data-all-chats={allChats || undefined}
      data-layout={stage ? "stage" : undefined}
      data-minimal={minimal || undefined}
    >
      {stage ? (
        <>
          {/* Claude Code desktop's new-session screen (Leo 2026-10-19): the free space over the
                composer holds, centered, the environment card and the suggested actions card, then the
                recent chats; the whole page scrolls together when its content exceeds the pane. */}
          <div className="nt-stage">
            {stageCards}
            {playerAndLists}
          </div>
          {props.above !== undefined && <div className="nt-above-room">{props.above}</div>}
          {composerCard}
          {props.notice}
          {environmentPanel}
        </>
      ) : (
        <>
          {/* Minimal keeps the old greeting's room over the composer, empty, so the composer sits
                where it always sat (screen.css .nt-composer-room). Something over the composer (an
                extension's slot) takes that room instead, and keeps it after the slot gives up. */}
          {props.above !== undefined ? (
            <div className="nt-above-room">{props.above}</div>
          ) : (
            minimal && <div className="nt-composer-room" />
          )}
          {composerCard}
          {props.notice}
          {environmentPanel}
          {widgetGrid}
          {!allChats && <NowPlayingPlayer {...(props.onNowPlaying ? { onCommand: props.onNowPlaying } : {})} />}
          {lists}
        </>
      )}
      {rows.length > 0 && anchor && (
        <Popover
          open
          // The rows follow the field (Escape there or a press outside closes them); the popover never
          // closes itself.
          onOpenChange={() => undefined}
          anchor={anchor}
          side={stage ? "top" : "bottom"}
          label={nt("suggestions")}
          // One-row prompts (many lines): whole-pixel padding and row keep it centered (screen.css).
          className={
            // The Console template's field has the popup corner; the portal cannot see the template.
            `nt-composer-surface nt-popover${rows.length === 1 ? " nt-popover-single" : ""}${
              template === "console" ? " nt-popover-console" : ""
            }${boxFocused ? " nt-popover-focused" : ""}`
          }
          // One material with the box (composerStates.css, ONE MATERIAL FAMILY): the App's popover glass
          // with its cover, as Popover's default (#50119). Rows answer what's typed (ui/popupSettle.ts).
          popupSettle="results"
          initialFocus={false}
          finalFocus={false}
        >
          <div
            ref={attachList}
            className="nt-rows ui-scroll-edge-fade"
            id="nt-rows"
            // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role
            role="listbox"
            aria-label={nt("suggestions")}
            tabIndex={rowsTakeKeys ? -1 : undefined}
            onKeyDown={rowsKeyDown}
          >
            {rows.map((row, index) => (
              <div
                key={rowKey(row)}
                id={`nt-row-${index}`}
                ref={index === current ? keepInView : undefined}
                // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role
                role="option"
                tabIndex={-1}
                aria-selected={index === current}
                data-type={row.type}
                className={index === current ? "nt-row is-selected" : "nt-row"}
                // The pointer moves the one selection the arrow keys move, as in shared lists (ui/Listbox.tsx), so
                // hovered and keyed rows never both light up (Lucas 2026-11-20).
                onMouseMove={(event) => {
                  const at = `${event.screenX},${event.screenY}`;
                  if (at === pointerAt.current) return;
                  const known = pointerAt.current !== "";
                  pointerAt.current = at;
                  if (known && index !== current) pick(index);
                }}
                onMouseDown={(event) => {
                  event.preventDefault();
                  // Only a primary press runs a row (ui/Listbox.tsx): Control-click is the Mac's right-click.
                  if (event.button !== 0 || event.ctrlKey) return;
                  // The prompt's own Ask row goes the way Return does: it waits for dictation and a staged screenshot.
                  if (row.type === "ask" && row.harness === harness) return askTyped();
                  activate(row, event.altKey || event.metaKey);
                }}
              >
                <SuggestionGlyph row={row} />
                <span className="nt-row-title">{rowTitle(nt, row)}</span>{" "}
                {rowDetail(row) && <span className="nt-row-detail">{rowDetail(row)}</span>}
                {row.type === "action" && !!row.keycaps?.length && (
                  <KeyHint keys={row.keycaps} className="nt-row-shortcut" data-popup-skip />
                )}
                {/* Return's row says so: a "return" cap at its end. The Ask row needs none: it is what
                    Return does with plain text, as its name says. */}
                {index === current && row.type !== "ask" && (
                  <KeyHint keys="↩" className="nt-row-return" aria-hidden="true" data-popup-skip />
                )}
              </div>
            ))}
          </div>
        </Popover>
      )}
    </div>
  );
  // Latest of each, written as the render commits (readers are handlers, effects or child callbacks):
  // a ref written during render keeps NewTabScreen out of the React Compiler, and uncompiled it
  // re-rendered every child per key (typing lag, Lawrence 2026-11-19; chat composer #46224).
  useInsertionEffect(() => {
    attachmentsRef.current = attachments;
    sessionsNow.current = snapshot.sessions;
    onInputReady.current = props.onInputReady;
    // Never overwrite a newer live field value while a typing transition is still pending.
    if (!field.current || field.current.value() === text) textRef.current = text;
    sendRef.current = send;
    askChatRef.current = askChat;
    cloudStartingRef.current = props.cloudStarting === true;
    inlinePlace.current = (chips, kind) => inline.place(chips, kind);
    // A draft cleared (emptied, sent, replaced by an empty one) has no picks: the next starts fresh.
    if (!text.trim()) pickedSkills.current.clear();
    submitNow.current = submit;
    askNow.current = askTyped;
    bootActionsRef.current = { edit, touch };
    continueAfterSetup.current = continueAfterSetupNow;
    onSetup.current = props.onSetup;
    typeAnywhere.current = typeAnywhereNow;
    const liveLeavingText = field.current?.value() ?? textRef.current;
    leaving.current = {
      text: liveLeavingText,
      attachments,
      typed: Boolean(carried?.text) || liveLeavingText !== untouchedText,
      onLeaveDraft: props.onLeaveDraft,
    };
  });
  // The chips' menus open down and drop their key hints here (newTabComposer.ts).
  return (
    <SignInContext.Provider
      value={
        parentSignIn && {
          ...parentSignIn,
          signedOut: offMachine || remoteTarget ? {} : parentSignIn.signedOut,
          sessionAuth: drawnAuth,
          authPending: targetAuthPending,
          recheckSession: recheckTarget,
          loginSession: () => parentSignIn.loginSession?.(drawnAuth),
        }
      }
    >
      <OnNewTab.Provider value={true}>{page}</OnNewTab.Provider>
    </SignInContext.Provider>
  );
}

/// Keeps the previous mention state reference when neither before nor after has an `@word` mention,
/// so plain typing and arrow-key caret moves never allocate state or re-render `NewTabScreen`.
function updatePromptMention(
  previous: { text: string; query: string | undefined } | undefined,
  value: string,
  query: string | undefined,
): { text: string; query: string | undefined } | undefined {
  if (
    query === undefined &&
    previous?.query === undefined &&
    (!value.includes("@") || mentionQuery(value, value.length) === undefined)
  ) {
    return previous;
  }
  if (previous?.text === value && previous.query === query) return previous;
  return { text: value, query };
}

/// Down or Ctrl-N is 1, Up or Ctrl-P is -1 (R85: native list.next keys, for a field that is not a
/// list until rows show); else undefined. Modified arrows move or extend the caret, as in a
/// browser's address bar (cx-ag5.8).
function listStep(event: KeyboardEvent): 1 | -1 | undefined {
  const plain = !event.ctrlKey && !event.metaKey && !event.altKey && !event.shiftKey;
  if (event.key === "ArrowDown") return plain ? 1 : undefined;
  if (event.key === "ArrowUp") return plain ? -1 : undefined;
  if (!event.ctrlKey || event.metaKey || event.altKey || event.shiftKey) return undefined;
  if (event.key === "n") return 1;
  if (event.key === "p") return -1;
  return undefined;
}

/// Whether unmodified ↑ or ↓ has a prompt line to move the caret to (Composer.tsx's rule for a
/// recalled prompt). Wrapped lines count as visual lines, so a long one-paragraph prompt keeps
/// ↑ and ↓ for its caret too.
function movesCaretInPrompt(
  event: KeyboardEvent,
  field: { value: string; selectionStart: number; selectionEnd: number },
  editor: Pick<MarkdownFieldHandle, "caretOnEdgeLine">,
): boolean {
  if (event.ctrlKey || event.metaKey || event.altKey || event.shiftKey) return false;
  if (event.key === "ArrowUp")
    return field.value.slice(0, field.selectionStart).includes("\n") || !editor.caretOnEdgeLine("up");
  if (event.key === "ArrowDown")
    return field.value.slice(field.selectionEnd).includes("\n") || !editor.caretOnEdgeLine("down");
  return false;
}

/// A control that takes typed keys itself: a text field, or a menu or list with type-ahead.
function ownsKeys(element: Element): boolean {
  if ((element as HTMLElement).isContentEditable || element.closest("input, textarea, select")) return true;
  return element.closest('[role="menu"], [role="listbox"], [role="dialog"], [role="combobox"]') !== null;
}

/// The rows of closed suggestions: one list, so what reads `rows` sees no change.
const NO_ROWS: ScreenRow[] = [];

/// The row Return takes among the rows shown (`defaultSelection`), as a key: what the steady rows
/// keep still when no row is highlighted by hand.
function steadyHighlight(shown: readonly ScreenRow[]): string | undefined {
  const row = shown[defaultSelection(shown as ScreenRow[])];
  return row ? rowKey(row) : undefined;
}

/// A selection that matches no row's key.
const NO_ROW = "";

function rowKey(row: ScreenRow): string {
  switch (row.type) {
    case "tab":
      return `tab:${row.id}`;
    case "history":
      return `history:${row.url}`;
    case "open":
      return `open:${row.url}`;
    case "workspace":
      return `workspace:${row.id}`;
    case "create":
      return `create:${row.kind}`;
    case "action":
      return `action:${row.id}`;
    case "profile":
      return `profile:${row.id}`;
    case "launch":
      return `launch:${row.harness}:${row.folder}`;
    default:
      return row.type;
  }
}

function rowTitle(nt: NewTabTranslate, row: ScreenRow): string {
  switch (row.type) {
    case "search":
      return nt("row.searchFor", { text: row.text });
    case "ask":
      return nt("row.ask", { agent: row.agent });
    case "open":
      return row.text;
    case "history":
      return row.title ?? canonicalAddress(row.url);
    case "tab":
    case "workspace":
    case "action":
    case "create":
      return row.title;
    case "inProfile":
      return nt("row.openInProfile");
    case "newProfile":
      return row.name ? nt("row.openInNamedProfile", { name: row.name }) : nt("row.openInNewProfile");
    case "profile":
      return nt("row.openInThisProfile", { name: row.name });
    case "launch":
      return nt("row.launch", { agent: row.agent, folder: homePath(row.folder) });
    case "run":
      return nt("row.runInTerminal");
    case "resume":
      return nt("row.resumeChat");
  }
}

/// What Return does with `row`, in the words beside Send: the verb only (its text is already in
/// the field).
function returnLabel(nt: NewTabTranslate, row: ScreenRow): string {
  switch (row.type) {
    case "run":
      return nt("row.runInTerminal");
    case "open":
    case "history":
      return nt("row.open");
    case "tab":
      return nt("row.tab");
    case "workspace":
      return nt("row.workspace");
    case "search":
      return nt("row.search");
    case "launch":
      return nt("row.start");
    default:
      return rowTitle(nt, row);
  }
}

function rowDetail(row: ScreenRow): string | undefined {
  switch (row.type) {
    case "open":
      return row.url === row.text ? undefined : row.url;
    case "history":
      return row.title ? shortHost(row.url) : undefined;
    case "tab":
    case "workspace":
      return row.detail;
    case "ask":
      return row.model;
    case "inProfile":
    case "newProfile":
    case "profile":
      return shortHost(row.url);
    case "resume":
      return shownResumeReference(row.ref);
    default:
      return undefined;
  }
}
