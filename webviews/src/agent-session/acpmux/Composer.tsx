import { subscribePageVisibilityWake } from "../../ui/pageVisibilityWake";
import { isPageHidden } from "../../ui/visibleInterval";
import { acpmuxPerf } from "./perf";
import { withoutHandedBack } from "./handedBack";
import { sentWords } from "./computerUse/computerUseState";
import { runResumed, submitResumed } from "./composer/resumedSend";
import { holdFlag, resumeOrFail, setRef } from "./heldFlag";
import { useStableHandlers, usePropChurn } from "./stableHandlers";
import { chatPlace } from "./chatMachine";
import { cloudV2On } from "./cloudV2";
import React, {
  useCallback,
  useContext,
  useEffect,
  useId,
  useImperativeHandle,
  useInsertionEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  useSyncExternalStore,
} from "react";
import type { ExtraFolderControl } from "./extraFolders";
import { createPortal, flushSync } from "react-dom";
// iMessage colors (--cmux-messages-blue); build-agent-pane-web.sh inlines the sheet.
import "../../theme/messages.css";
import "../../theme/askCards.css";
import "../../theme/annotationEditor.css";
import type { ConnectKind, OffloadKind, OffloadReasons } from "./environments";
import type { RunModeRows } from "./sandboxRun";
import { ComposerListLayer } from "./backdropLayer";
import type { AcpmuxSnapshot, QueueEdit } from "./model";
import {
  bindMarks,
  MAX_IMAGE_BYTES,
  placeInline,
  withoutInlineTokens,
  type ComposerAttachment,
  type DroppedKind,
  type KnownPaths,
  inlineTokenSpans,
} from "./attachments";
import { annotationShots, useReleasedPicks } from "./designSelection";
import type { SendGesture } from "./heldPrompt";
import { canResumeFromComposer } from "./composer/resumeControl";
import { useTranscriptReadOnly } from "./conversation/readOnly";
import { useTurnHandover } from "./composer/turnHandover";
import { glideComposerFromHeld } from "./composer/composerHandover";
import { ChatViewParked } from "./pickerOpeners";
import { awaitsOriginals } from "./promptBudget";
import type { UploadProgressReport, UploadResult } from "./cloudUploads";
import { cappedShellChips, shellAttachment, type ShellRun } from "./shell/shellRuns";
import { chatProcessesHere } from "./processTerminal";
import type { Project } from "./ProjectChooser";
import { ComposerContext, ComposerBranch } from "./ComposerContext";
import type { CloudMachine } from "./cloudMachines";
import { chatHasFirstSend, showsLocationRow, useStripSlot } from "./locationRow";
import { useSessionScopedState } from "./useSessionScopedState";
import { createUnsentDraftThrottle, type UnsentDraftThrottle } from "./unsentDraftThrottle";
import type { QueueReturns } from "./composerRestore";
import type { ComposerQueueHandle } from "./ComposerQueue";
import { LazyComposerQueue } from "./LazyComposerQueue";
import { ownQueue } from "./conversation/queuedMessages";
import { BuildIcon, PlanIcon, LiveContextRing } from "./ComposerPickers";
import { type Choice } from "./composerPickerModel";
import { SendSlotGlyph, SendSlot, StopPulse } from "./composer/SendSlotGlyph";
import { type StopPresence } from "./composer/turnPresence";
import { SendMenu } from "./composer/SendMenu";
import { SIDE_COMMAND, sendChoiceForKey, sendMenuChoices, type SendChoice } from "./composer/sendMenuModel";
import { newSlotMemory, type SlotMemory } from "./composer/sendSlotGlyphModel";
import { isActive, type Dictation } from "./dictation";
import { DictationStrip } from "./DictationListening";
import { FileSearch } from "./FileSearch";
import { PromptFocusProvider } from "./promptFocus";
import { ComposerBox, type ComposerBoxHandle } from "./ComposerBox";
import { handleVimKey, VIM_INITIAL, type VimMode, type VimState } from "./composer/vimKeys";
import { MentionMenu } from "./MentionMenu";
import { mentionAsk, useExtensionMentionPrefixes, useExtensionMentions } from "./composer/extensionMentions";
import { type ExtensionChip, useExtensionChips, withChipText } from "./composer/extensionChipModel";
import { ExtensionChips } from "./composer/ExtensionChips";
import { markdownOffset, mentionResults, useMentionSearch } from "./mentionMenuModel";
import {
  loadRecentMentionPaths,
  mentionInsert,
  mentionItems,
  mentionSelection,
  recentMentionScope,
  rememberMentionPath,
  type MentionItem,
  mentionPath,
  mentionWantsFiles,
} from "./mentionItems";
import type { ContextMenuItem, ContextMenuOpening } from "../../ui/ContextMenu";
import type { TableAction, TableEditCapabilities } from "../../pages/markdown/tables";
import { openChipMenu } from "./composerChipMenu";
import type { FileSearchSource } from "./fileSearchModel";
import {
  CMUX_PASS_THROUGH,
  CmuxCommandRefused,
  composerCommand,
  harnessTakesToo,
  type CmuxCommand,
  type CmuxCommandResult,
} from "./cmuxCommands";
import { appTryMessage } from "./appTryCommand";
import { customizeMessage } from "./customizeCommand";
import {
  applyCommand,
  fastModeState,
  returnPicks,
  shownName,
  slashMatches,
  useSlashNames,
  insertsText,
  pickedSkillsOf,
  withSkillDollars,
  withoutSkillDollars,
  type SlashCommand,
  type SlashTrigger,
} from "./slashCommands";
import { commandWaitsForTurn } from "./cliOnlyCommands";
import { localCommand, type LocalCommand } from "./localCommands";
import { HelpSheet } from "./HelpSheet";
import { SlashMenu } from "./SlashMenu";
import { slashMenuCommands } from "./toolMentions";
import {
  cachePersistedDraft,
  draftHistory,
  draftWasRead,
  flushPendingDraftWrites,
  flushScheduledDraftWrites,
  forgetQueuedDraft,
  hydratedDraft,
  lastQueuedDraftText,
  markDraftRead,
  mergedDraft,
  noteDraftEdited,
  noteDraftHeld,
  noteDraftSent,
  readDurableDraftState,
  readsDurableDrafts,
  readPersistedDraft,
  scheduleTypedDraftWrite,
  settlePendingDraftWrites,
  writePersistedDraft,
  restoredPrompt,
  onDraftActionsChanged,
} from "./composerDraft";
import {
  RESTORED_CHAT_EVENT,
  replacedRestoredDraft,
  restoredDraft,
  restoredStripSlot,
} from "./chatSnapshot/restoredDraft";
import type { MarkdownFieldHandle, MarkdownFieldProps } from "./MarkdownField";
import { useT } from "./i18n";
import { sendsHeldForHost } from "./sendWhenReady";
import { remoteComposer } from "./remoteEditing";
import { UsageRingMenu } from "./composerChrome";
import { useComposerChrome } from "./composerChromeModel";
import { useQueueing } from "./queueing";
import { followUpSteers, returnQueues, steersBeforeSummary, commandReturnSteers } from "./followUpMode";
import { useMenuPressGuard } from "./menuPressGuard";
import { setScrollToBottomOnSend, useComposerSettings, setFollowUpMode } from "./composerSettings";
import { lookRowInBox } from "./composerLook";
import { useComposerLookWithV2 } from "./composerV2";
import { useEscapeStop } from "./escapeStop";
import { usePromptHistory } from "./composer/promptHistory";
import { PromptText, usePromptFacts } from "./composer/promptText";
import {
  appendAttachments,
  useAttachmentIntake,
  useSendWhenAttached,
  useSendWhenOriginals,
} from "./composer/attachmentIntakeModel";
import { keepElsewhere, type KeptAttachments, useKeptAttachments } from "./composer/keptAttachments";
import { holdWebSwap, takeWebSwapFocus, WEB_SWAP_FOCUS, WEB_SWAP_KEPT_TEXT } from "../../pages/shared/webSwap";
import { usePasteAnywhere } from "./composer/pasteAnywhere";
import { markPastes, unmarkPastes } from "./composer/pasteMarks";
import { DropOverlay } from "./composer/DropOverlay";
import type { SendBlock } from "./useFolderTrustAsk";
import { folder, promptSuggestion, type LivePullRequest, type PromptSuggestion } from "./promptSuggestion";
import { useHeaderState } from "./header/headerState";
import { queuePauseReason } from "./queuePause";
import { MachineLinkStatus } from "./MachineLinkStatus";
import { stopTurnFromAction } from "./stopTurnAction";
import {
  CAPTURE_MODES,
  composerPlusRegistry,
  type CaptureMode,
  type ComposerPlusExtension,
} from "./composerPlusRegistry";
import { ComposerPlusMenu } from "./ComposerPlusMenu";
import { loadRecentCommandNames, recentCommands, rememberRecentCommand } from "./recentCommands";
import { openPicker, openAccountsSwitcher, openAddAccount } from "./pickerOpeners";
import { openModelSettings } from "./links";
import { authBlocksSend, authLoginText, authParty, canSessionLogin } from "./sessionAuth";
import { shortUnsignedBrand, useSignIn } from "./signIn";
import { UnsignedTopStrip } from "./UnsignedTopStrip";
import { useExperimentSwitch } from "../../experiments/switches";
import { experimentArm } from "../../experiments/experiment";
import { promptSuggestionLook } from "./promptSuggestionLook.experiment";
import { cloudStartComposerLook } from "./cloudStartComposer.experiment";
import { composerShellLook } from "./composer/shellLook.experiment";
import { composerFooterControls } from "./composer/footerControls.experiment";
import { composerEmptyHeight } from "./composer/emptyHeight.experiment";
// Composer look climbs' arms (composer/*.experiment.ts): gallery-only; default arms add nothing.
import "./composerClimbs.css";
import { keepSendOrigins, noteSendOrigins } from "./conversation/sendMorph";
import { playUnpop } from "./conversation/unpopMorph";
import { sendTucks, tuckContent, tuckSent } from "./conversation/sendTuck";
import { shouldScrollToBottomAfterSend } from "./sendScrollSetting";
import { peerLink, type PeerLink } from "./peerLink";
import type { EmojiTrigger } from "./emojiShortcodes";
import type { MentionTrigger } from "./composer/emojiTokens";
import { useEmojiCompletion, type EmojiCompletion } from "./composer/useEmojiCompletion";
import { COMPOSER_LABELS } from "./composerModel";
import { moveStash, stashMoves, useNewChatStash } from "./composer/draftStash";
import { isStashKey, useDraftStash } from "./composer/useDraftStash";
import { StashedChip } from "./composer/StashedChip";
import { fillPrompt, refreshSavedPrompts, savedPromptCommands, useSavedPrompts, wordEnd } from "./savedPrompts";
import { focusRoute } from "../../ui/focusRoute";
import { outcomeAsk } from "./outcomeAsk.experiment";
import { withOutcomeAsk } from "./outcomeAsk";
import {
  annotationDraft as readAnnotationDraft,
  clearAnnotations,
  annotationFilesReading,
  annotationReadsSettled,
  filesTooLargeForMessage,
  parseAnnotatedPrompt,
  restoreAnnotations,
  setAnnotationComposer,
  useAnnotationDraft,
  withAnnotations,
  type ResponseAnnotation,
  trackSentAnnotations,
  untrackSentAnnotations,
} from "./annotations/annotationModel";
import { AnnotationChip } from "./annotations/AnnotationChip";
import type { ComposerEditCommand } from "./composerEditCommand";
import { ComposerCustomizer } from "./ComposerCustomizer";

/// Composer copy: English defaults until the host passes localized labels.
/// How long the Stop button that replaces Send ignores clicks after a send.
const STOP_GUARD_MS = 600;

/// Max rate a new chat's text goes to the host while typing (`onUnsentDraft`).
const UNSENT_DRAFT_INTERVAL_MS = 300;
/// A field change this soon after a key, text input or composition is the person's edit.
const TYPED_WINDOW_MS = 250;
/// How long a typed change's draft writes wait (`flushTyped`), so the key's own task does none.
const TYPED_FLUSH_MS = 150;
/// Runs `run` with `flag` set to `typing`, clearing it even if `run` throws. Plain function:
/// the React Compiler can't lower a `try` without `catch` inside a component.
function editWhileTyping(flag: { current: boolean }, typing: boolean, run: () => void) {
  flag.current = typing;
  try {
    run();
  } finally {
    flag.current = false;
  }
}
/// With Cmd: keys that edit the prompt (undo, redo, cut, paste, delete); other chords change nothing.
const CMD_EDIT_KEYS = new Set(["z", "y", "x", "v", "Backspace", "Delete"]);
/// With Control: those plus macOS text-editing keys (Ctrl-H back, D forward, K kill line,
/// Y yank, T transpose, O open line).
const CTRL_EDIT_KEYS = new Set([...CMD_EDIT_KEYS, "h", "d", "k", "t", "o"]);
/// Keys that move, leave or modify, never edit: a change after one isn't typing.
const NOT_AN_EDIT_KEY = new Set([
  "ArrowUp",
  "ArrowDown",
  "ArrowLeft",
  "ArrowRight",
  "Home",
  "End",
  "PageUp",
  "PageDown",
  "Escape",
  "Tab",
  "Shift",
  "Meta",
  "Alt",
  "Control",
  "CapsLock",
]);

export type { ComposerEditCommand };

/// What the pane can do to the composer from outside it.
export type ComposerHandle = {
  /// Reads the current prompt and attachments before the composer is swapped out.
  draft(): { text: string; attachments: ComposerAttachment[] };
  /// Takes the prompt and chips out, leaving the composer empty (a failed Cloud start's Retry
  /// sends its prompt alone and restores what was typed meanwhile: App.tsx `sendStartPrompt`).
  take(): { text: string; attachments: ComposerAttachment[] };
  /// Puts a held-back prompt in: `text` before the current text, `attachments` before the rest
  /// (`behind`: after, for prompts sent after one already given back).
  restore(text: string, attachments: ComposerAttachment[], behind?: boolean): void;
  /// Puts multiple pulled queue prompts in at once in queue order ahead of existing text, without
  /// deduplicating identical messages.
  restoreAll(items: readonly { text: string; attachments: ComposerAttachment[] }[]): void;
  /// Removes a handed-back prompt acpmux took after all (handedBack.ts): its words where they
  /// still stand, its chips by id. Nothing the person changed goes.
  withdraw(text: string, attachments: ComposerAttachment[]): void;
  /// Snapshot of the unsent text, without attachment markers, leaving it in this chat.
  draftText(): string;
  /// Blocks session-switch attachment handoff for text-only recovery.
  suppressAttachmentCarryFor(sessionId?: string): void;
  clearAttachmentCarrySuppression(): void;
  /// Adds a chip after the held ones, prompt untouched (floating chat's Include focused tab);
  /// same id replaces. No-op at the maximum.
  attach(attachment: ComposerAttachment): void;
  /// Reads `files` into chips as gesture `kind` (`external`: files from another app,
  /// composer/externalAttach.ts), like a drop: the host may give location and source app, and saves
  /// what can't attach.
  attachFiles(files: File[], kind: DroppedKind): void;
  /// Adds a chip the host is still making (e.g. long dictation recording): a pending tile the send
  /// waits for, becoming the chip `make` answers, or failing with `failure` and Retry; the send waits
  /// until Retry succeeds or × removes it (composer/attachmentIntake.tsx attachLater). × runs `stop`.
  attachLater(
    name: string,
    make: () => Promise<ComposerAttachment | undefined>,
    failure: string,
    stop?: () => void,
  ): void;
  /// Removes chips by id, prompt untouched (design mode highlight removed on the page).
  detach(ids: readonly string[]): void;
  /// Sends the typed text as Enter would, even while a trust `blocked` reason is drawn (user just
  /// answered Trust). A pending folder choice still holds it. False when nothing went.
  send(): boolean;
  /// Puts the caret in the prompt (Edit and Resend).
  focus(): void;
  /// Starts the prompt with `prefix` (palette Side Question writes `/btw `), keeping later text,
  /// caret at end. If it already starts with it, only focuses.
  prefill(prefix: string): void;
  /// Quote in Reply: appends after the draft regardless of focus, ready to type below.
  quoteReply(markdown: string): void;
  /// What it holds beyond acpmux's draft, for a page about to let go (`pane.wakeState`): file
  /// chips and shell mode's unrun command. Shell runs and move chips stay with their page.
  wakeState(): ComposerWake;
  /// Sends the typed text and resolves once the host holds it: acpmux's draft with a session,
  /// else `chat.unsentDraft` (300 ms throttle flushed). Asked before a quit.
  settleDraft(): Promise<void>;
  /// Restores what a released page's composer held (handshake's `wake`).
  wake(state: ComposerWake): void;
};

export type ComposerWake = {
  attachments?: ComposerAttachment[];
  shell?: boolean;
  shellText?: string;
};

type Props = {
  snapshot: AcpmuxSnapshot;
  /// The chat's saved draft was read into the prompt, or acpmux can't say: the prompt is final,
  /// so the last launch's copy may give way (App.tsx, firstPaint.ts).
  onDraftSettled?(sessionId: string): void;
  /// Harnesses the @ menu offers as read-only guests, only where the chat's daemon serves them
  /// (App `guestsHere`). Undefined: none.
  guestHarnesses?: AcpmuxSnapshot["catalog"];
  /// The native tab's folder, which the header's PR chip describes. A fresh chat's folder pick
  /// (`projectDraft`) moves `snapshot`'s cwd but not the tab's until start, so the PR is another folder's.
  headerCwd?: string;
  /// The queue as acpmux has it, entries immediately. `snapshot.queue` is the drawn queue
  /// (queuedMessages.ts `useShownQueue`), hiding short-lived entries; the turn handover reads this
  /// one so Stop holds across a prompt that ran at once. Unset: `snapshot.queue`.
  turnQueue?: AcpmuxSnapshot["queue"];
  chips: React.ComponentType<{ snapshot: AcpmuxSnapshot }>;
  /// Sends a prompt. False when nothing can take it yet (no acpmux): the prompt stays. A promise
  /// holds the prompt until the host takes it: cleared on resolve, kept on reject so a refusal loses nothing.
  /// `steer`: into the running turn now (⌘Return); else a mid-turn prompt queues.
  /// `gesture`: a send held for files goes with the gesture `onBindSendGesture` bound; else it binds its own.
  onSend(
    text: string,
    attachments?: ComposerAttachment[],
    steer?: boolean,
    gesture?: SendGesture,
  ): boolean | void | Promise<unknown>;
  /// Binds the current key press or click to one prompt (`transport.gesture`), for a send held
  /// until files are ready (attachmentIntake.tsx `useSendWhenAttached`).
  onBindSendGesture?(): SendGesture | undefined;
  /// True: the draft may not go now (`@computer-use` while Computer Use isn't ready, App.tsx
  /// `holdsForComputerUseSetup`), and the pane already opened setup or said why. Asked before any
  /// gesture binds, so it still opens setup (CMUX-682).
  /// `late`: send resumed after a wait, key press long gone: hold and say why, never open setup.
  holdsSend?(text: string, late?: boolean): boolean;
  /// Binds the key press or click to a prompt that goes now, ahead of files still attaching
  /// (composer/sendBehind.ts): only when the send goes straight to the open chat, whose client
  /// draws it as sent and sends once files are chips. Undefined: wait for files.
  onBindSendAhead?(): SendGesture | undefined;
  /// Binds the key press or click to `/side`'s prompt, held for files, bound to no chat: its side
  /// chat doesn't exist yet (#40066). The prompt redeems it by prompt id.
  onBindSideGesture?(): SendGesture | undefined;
  /// Whether the transcript is at its latest row (VirtualTranscript follow, App.tsx
  /// `followingTranscript`): a prompt sent away from it tucks behind the composer (conversation/sendTuck.ts).
  transcriptFollowing?(): boolean;
  onStop(): void;
  /// Only for the latest stopped/interrupted turn; the owner rechecks before resuming.
  onResume?(): Promise<void | boolean>;
  /// Withdraws a queued prompt (`_acpmux/queue_remove`); false if it already started.
  onQueueRemove?(promptId: string): Promise<boolean>;
  queueReturns?: QueueReturns;
  /// Pulls a queued prompt back into the composer with its text and attachments.
  onQueueCancelEdit?(promptId: string, text: string, attachments: ComposerAttachment[]): Promise<boolean>;
  /// Pulls multiple queued prompts into the composer at once in queue order; returns per-item removal success.
  onQueuePullAll?(
    items: readonly { id: string; text: string; attachments: ComposerAttachment[] }[],
  ): Promise<readonly boolean[]>;
  /// Edits a queued prompt (`_acpmux/queue_edit`): text, place, or send now.
  onQueueChange?(promptId: string, edit: QueueEdit): Promise<boolean>;
  /** Null while the transcript's queued row is outside the mounted window. */
  queueTranscriptTarget?: HTMLElement | null;
  /// Text of an edit whose prompt started meanwhile; goes back in the prompt.
  onQueueLost?(text: string, promptId: string): void;
  /// Reads a queued prompt's image by acpmux id as a data URL (`_acpmux/attachment`).
  /// Stable: each thumbnail reads once.
  queueImage?(id: string): Promise<string | undefined>;
  readLocalQueueDraft?(id: string): { text: string; attachments: ComposerAttachment[] } | undefined;
  onQueueRestoreUnavailable?(message: string): void;
  /// Asks a queued prompt in a new side chat and withdraws it (Open in side chat); absent where
  /// no side chat opens.
  onQueueSideChat?(promptId: string, prompt: string): Promise<boolean>;
  /// `/side <prompt>` can fork this chat now (App.tsx, the command's refusal rule): Send's menu
  /// offers Send in side chat (composer/sendMenuModel.ts).
  sendsToSide?: boolean;
  /// Initial prompt text, e.g. inherited from another tab. Each new value fills an empty prompt
  /// once, caret at end; never sent by itself.
  draft?: string;
  /// The durable session whose unsent prompt belongs here.
  sessionId?: string;
  /// A harness switch is under way (another provider's model picked): typed text stays instead
  /// of the new session's empty draft.
  switching?: boolean;
  /// False while the pane doesn't know which chat it shows (locationRow.ts paneKnowsNewChat):
  /// a chat being restored/opened draws no location strip. Unset: known.
  chatKnown?: boolean;
  /// A bottom-stack part (plan, subagents, commands, pull tab, goal, question) stands right over
  /// the composer. The first send's kept strip slot then goes for good: it was a 46px gap between
  /// that part and the card (Lucas, 2026-11-12: "its completely detached"). The part's arrival
  /// moves rows anyway, so no extra move.
  stackAbove?: boolean;
  /// Whether this chat has subagents actively running right now; passed to the queue so a
  /// non-steering harness's "Stop & send" tooltip warns that stopping the turn cancels them too.
  hasRunningSubagents?: boolean;
  /// The bar's left button, e.g. attach; default + opens the agent's commands. `null` leaves it empty.
  leading?: React.ReactNode;
  /// Buttons before Send, such as the dictation mic.
  accessory?: React.ReactNode;
  /// A dictation session awaits words: the empty prompt reads "Listening…" in italic.
  dictating?: boolean;
  /// The pane's dictation. While running, the composer draws its strip before Send, and Send
  /// (or Return) ends the session and sends once the last words land: the one send while
  /// dictating (Leo 2026-11-05: "The dictate button has its own send button. We don't need that.").
  dictation?: Dictation;
  /// Receives the prompt field's handle, for dictation to write into it as typing does.
  prompt?: React.RefObject<MarkdownFieldHandle | null>;
  /// Receives the composer's handle, to put a prompt a harness switch held back (text and
  /// attachments) into the composer.
  handle?: React.Ref<ComposerHandle>;
  /// Quotes taken (`quoteReply`) before the editor existed, which go before it: the host holds
  /// them for the next composer so none is lost.
  onUnplacedQuotes?(quotes: string[]): void;
  /// Context menu Cut, Copy, Paste, Paste as Plain Text: the host runs the web view's editing
  /// command (`pane.edit`). Without it those items are disabled.
  onEdit?(command: ComposerEditCommand): void;
  /// Handles a cmux-owned slash command on submit. False keeps the prompt; a promise keeps the
  /// text until it resolves; accepted commands consume attachments immediately.
  /// `CMUX_PASS_THROUGH` hands the prompt to the normal send path (onSend), attachments and steer included.
  /// `attachments`: `/side`'s staged files, sent to its side chat (#40066);
  /// `gesture`: the one `onBindSideGesture` bound when held for them.
  onCmuxCommand?(
    command: CmuxCommand,
    args?: string,
    attachments?: ComposerAttachment[],
    gesture?: SendGesture,
  ): CmuxCommandResult;
  /// Runs a harness's local command typed alone (localCommands.ts: `/mcp`, `/cost`) at once in the
  /// GUI, even mid-turn; never queued or steered. False (can't show it): normal send path as typed.
  onLocalCommand?(command: LocalCommand): boolean;
  /// Empty-prompt text replacing the usual one (a side session's "Reply in this session…").
  placeholder?: string;
  /// A new chat's typed text before it has a session (acpmux keeps session drafts): the host keeps
  /// it with the tab so a relaunch restores it (cx-z5vd).
  onUnsentDraft?(text: string): void | Promise<unknown>;
  /// The person edited the prompt of a chat with a session: tells acpmux it types (multiplayer).
  /// A returning draft isn't an edit.
  onTyping?(text: string, sessionId?: string): void;
  /// The person edited the prompt in any chat (even no session): wakes a paused Cloud machine
  /// (cloudWake.ts `cloudTypingWakes`).
  onPromptEdit?(text: string): void;
  /** The person took the suggested next prompt into the field (Tab, Right-arrow): acpmux counts
   * it taken (`suggestion_gate.rs`). */
  onSuggestionTaken?(): void;
  /// Where the host keeps the chat's unsent chips, restored when the chat shows again.
  keptAttachments?: KeptAttachments;
  /// Reads a transcript chosen by the cmux-owned `/import` command.
  onImportFile?(file: File): void | Promise<void>;
  /// New Chat mode is Sandboxed. Import creates a persistent chat, so refuse it in this mode
  /// rather than bypass the sandbox send path.
  importSandboxed?: boolean;
  /// Searches the session's files; the + menu offers Search files only when set.
  searchFiles?: FileSearchSource;
  plusExtensions?: readonly ComposerPlusExtension[];
  onPlusCommand?(id: string): void;
  /// + menu's Attach Screenshot… and Attach Window… (cx-ncc.71): host captures a region or window,
  /// attached as an image at any size; undefined if cancelled. Record Screen… (`video`, with
  /// ``canRecord``) attaches its recording by path; answers a File only for a still from the toolbar.
  capture?(mode: CaptureMode): Promise<File | undefined>;
  /// The + menu offers Record Screen…: a chat on this Mac, which reads the recording in place.
  canRecord?: boolean;
  /// Saves files the composer can't attach (moved chat's machine, or this Mac) where the agent reads
  /// them; each becomes a chip sending its path. Undefined when this chat takes none.
  upload?(
    files: File[],
    cancelled?: (index: number) => boolean,
    progress?: UploadProgressReport,
  ): Promise<UploadResult>;
  /// Chat on this Mac: where a drop or paste's files are, so a folder or unblocked file goes as a link,
  /// nothing copied (composer/intakeFiles.ts droppedPaths).
  localPaths?(kind: DroppedKind, files: File[], gestureAt?: number): Promise<KnownPaths | undefined>;
  /// Starts a new chat in another project; the tray's project pill chooses only when set.
  onProject?(cwd: string, peer?: string): void;
  /// A new chat's machine was picked with no known folder: the chat starts there.
  onComputer?(computer: string): void;
  /// Reports a selected account Cloud machine so typing can prewarm it before Send.
  onCloudMachinePicked?(machine: CloudMachine): void;
  projectChoices?: Project[];
  /// A chat on another machine: that machine's own folders (`project.list`) for its folder menu.
  machineFolders?: Project[];
  onBrowseProject?(): void;
  /// A new chat's extra folders, in its folder menu (ComposerContext `extraFolders`).
  extraFolders?: ExtraFolderControl;
  /// New Worktree: a new chat on this Mac starts in a worktree of its folder (cx-lyqio.2).
  onNewWorktree?(cwd: string): void;
  /// A GitHub repository picked for a new chat on this Mac (ComposerContext `onGitHubHere`).
  onGitHubHere?(repo: string, candidates: string[]): void;
  onCloneRepository?(url: string): Promise<string>;
  onNoProject?(): void;
  onCloudFolderWaiting?(waiting: boolean): void;
  onNewProject?(): void;
  noProject?: boolean;
  sourceRepository?: { cwd: string; name: string };
  cloningRepository?: string;
  /// A GitHub repository picked with This Mac, checked out when Return sends (cmux#53226).
  pendingRepository?: string;
  /// A started chat's Choose folder…: the host's folder panel (see ComposerContext).
  onBrowseFolder?(): Promise<string | undefined>;
  /// The location row's SSH… and New Cloud Machine rows open the host's connect flows.
  onConnect?(kind: ConnectKind): void;
  /// A started chat's Move to Cloud or Bring Back Local (see ComposerContext), per `offloads`.
  onOffload?(kind: OffloadKind): void;
  offloads?: readonly OffloadKind[];
  /// Why each offered move would refuse now (see ComposerContext).
  offloadReasons?: OffloadReasons;
  /// The environment picker opened: re-read the machines and their status.
  onRefreshMachines?(): void;
  /// A new chat's Run as rows in the environment picker (Persistent or Sandboxed, hq#3367).
  runMode?: RunModeRows;
  /// This Mac's name for the location row.
  localName?: string;
  /// Preview features on: the location row's computer is the environment picker (ComposerContext).
  environments?: boolean;
  /// A started chat's folder menu: a new chat in `cwd`, in its own tab.
  onNewChat?(cwd: string): void;
  /// A trust question takes precedence over an open destination picker.
  closeOnTrustAsk?: boolean;
  /// Shell mode (`!` first): runs `command` in the chat's folder on its machine, as a transcript
  /// block; returns the run, which the next prompt carries as a removable chip. Unset: plain text.
  onShell?(command: string): ShellRun | undefined;
  /// Ctrl-C: stops the chat's newest running command; false when none runs.
  onShellInterrupt?(): boolean;
  /// The + menu's Plan/Build toggle (permission modes live in the access chip beside +).
  onMode?(modeId: string): void;
  /// ⌘Return, only in the Quick Composer: sends as Return would, then asks to open the chat in a
  /// window. `sent` says whether a prompt was sent.
  onOpenInWindow?(sent: boolean): void;
  /// ⌘Return on an empty prompt with no turn running: answers a waiting tagged ask first
  /// (NextStepCard.tsx).
  onEmptyCommandReturn?(): void;
  /// A concrete `reason` keeps the prompt while the folder's trust question is open. An empty object
  /// means the trust read is in flight; the daemon still authorizes each send.
  blocked?: SendBlock;
  /// A new chat awaiting its folder choice: no prompt goes, trust-resend callback included. Shell mode
  /// still runs. Separate from a trust read's empty `blocked` object.
  blockSend?: boolean;
  /// A Cloud start is out (App.tsx `cloudStarting`): the box takes input but nothing sends until it
  /// ends, so a second Return starts no second chat. Typing goes to the host at once (`onUnsentDraft`,
  /// no throttle) and seeds the started chat's draft (CloudStartChat `openUploaded`).
  cloudStarting?: boolean;
  /// Return during a Cloud start queues the prompt (Leo, 2026-11-25: "playable vs
  /// fully installed/downloaded... or just go"); the started chat's first prompt carries it (App.tsx
  /// `queueCloudStartSend`). False: not queued (attachments, kill switch); the prompt stays here.
  onCloudStartQueue?(text: string): boolean;
  /// Current session/route auth refusal. Unlike folder Trust, force-send cannot bypass it.
  authBlock?: string;
  /// Keeps auth refusal blocking sends when another notice shows its text.
  authBlocked?: boolean;
  /// A pending check disables Send and explains its tooltip without adding a temporary layout row.
  authChecking?: boolean;
  /// Opens Session Info at its Context section: the context ring's Details › link.
  onOpenContext?(): void;
  /// Sends the agent's /compact; the context ring's card shows Compact conversation only with it
  /// (Leo 2026-11-25: "honestly do we want a compact button here or...").
  onCompact?(): void;
  /// Reconnects the acpmux peer of a chat on another machine, from the quiet row's link
  /// (MachineLinkStatus.tsx).
  onReconnectMachine?(link: PeerLink): Promise<unknown> | void;
  /// Every change of the prompt (text and chips), after the render that drew it.
  onDraftChange?(draft: ComposerDraft): void;
  /// Set: nothing may be attached (pasted, dropped or chosen file); this note says why.
  attachRefusal?: string;
  /// Set, the prompt goes somewhere other than the pane's chat (ComposerRelay).
  relay?: ComposerRelay;
  /// Set by `relay` for the frame: the draft is the relay's, with no done-when.
  relayed?: boolean;
  /// Focus-visible in the card while the prompt isn't the shell's: the dock owner lifts the stack's
  /// edge from it (App.tsx `data-focused` on `.acpmux-dock`, composerStates.css). Called on focus and
  /// shell changes only.
  onFocusEdge?(lit: boolean): void;
  /// Whether the prompt holds anything (text, chips, pending tiles), on each change: Toggle Terminal
  /// and Chat reads it without a page call (conversation/toggleDraft.ts).
  onFilled?(filled: boolean): void;
};

/// The prompt's text and its chips.
export type ComposerDraft = { text: string; attachments: ComposerAttachment[] };

/// A composer whose prompt is relayed, not sent to the pane's chat as a turn: a subagent's own pane
/// (App.tsx), whose message the chat's agent passes on (subagents/subagentMessage.ts). It is this
/// same composer, so the box, its hat and every fix to them are the chat's too (Leo 2026-11-22:
/// "the subagent their composer area needs to be good too tho... we should align things better").
/// What acts on the chat's own turn is off (`relayProps`): Stop, the queue and steering, the
/// model, mode and context chips, slash commands, the + menu and files (the relay is text; a
/// pasted text chip goes in its place), the prompt history and suggestions. The draft is the
/// relay's, not the chat's (no `sessionId`): it starts from `initial`, every change goes to
/// `onChange`, and a draft `subscribe` hands back (a send that failed) replaces the prompt.
export type ComposerRelay = {
  /// Sends what was typed; unset while nothing can take it (Send is off).
  send?(text: string, attachments: ComposerAttachment[]): boolean;
  /// The prompt's placeholder, naming where it goes.
  placeholder: string;
  /// This composer's handle: never the chat's (`handle`), whose held prompts are the chat's.
  handle?: React.Ref<ComposerHandle>;
  initial: ComposerDraft;
  onChange(draft: ComposerDraft): void;
  subscribe(listener: (draft: ComposerDraft) => void): () => void;
  /// A quote taken before the editor was made (`onUnplacedQuotes`).
  onUnplacedQuotes(quotes: string[]): void;
  /// The note a file brought to the relay leaves (`attachRefusal`).
  attachRefusal: string;
  /// The relay target's own chips in place of the chat's: a subagent's read-only model and mode
  /// (subagents/SubagentForkChips.tsx). Unset: none.
  chips?: Props["chips"];
};

/// Props a relayed composer keeps (ComposerRelay); all others are the chat's, left unset.
const RELAY_KEEPS = [
  "prompt",
  "accessory",
  "dictating",
  "dictation",
  "stackAbove",
  "authBlock",
  "authBlocked",
  "authChecking",
  "onReconnectMachine",
  "onEdit",
] as const satisfies readonly (keyof Props)[];

const noChips: Props["chips"] = () => null;
const noStop = () => {};

/// The chat's snapshot for a relayed composer: its machine and connection only, none of the chat's
/// turn, queue, commands, history, suggestion, usage or modes.
function relayedSnapshot(snapshot: AcpmuxSnapshot): AcpmuxSnapshot {
  const {
    sessionId: _session,
    stopping: _stopping,
    promptSuggestion: _suggestion,
    switching: _switching,
    earlierPrompts: _earlier,
    promptCount: _count,
    ...kept
  } = snapshot;
  return {
    ...kept,
    isWorking: false,
    queue: [],
    commands: [],
    rows: [],
    sessions: [],
    canLoadOlder: false,
    ...(snapshot.summary && {
      summary: {
        sessionId: snapshot.summary.sessionId,
        turnCount: 0,
        ...(snapshot.summary.cwd !== undefined && { cwd: snapshot.summary.cwd }),
        ...(snapshot.summary.host !== undefined && { host: snapshot.summary.host }),
        ...(snapshot.summary.machine !== undefined && { machine: snapshot.summary.machine }),
        ...(snapshot.summary.peer !== undefined && { peer: snapshot.summary.peer }),
        ...(snapshot.summary.hostKind !== undefined && { hostKind: snapshot.summary.hostKind }),
        ...(snapshot.summary.harness !== undefined && { harness: snapshot.summary.harness }),
        ...(snapshot.summary.family !== undefined && { family: snapshot.summary.family }),
        promptCapabilities: { image: false, audio: false },
      },
    }),
  };
}

/// A relayed composer's props (ComposerRelay): the kept ones and its own draft.
function useRelayProps(props: Props): Props {
  const { relay, snapshot } = props;
  const handle = relay?.handle;
  const latest = useRef(relay);
  useInsertionEffect(() => {
    latest.current = relay;
  });
  const inner = useRef<ComposerHandle | null>(null);
  const mounted = useRef(false);
  const relayHandle = useCallback(
    (next: ComposerHandle | null) => {
      inner.current = next;
      setRef(handle, next);
    },
    [handle],
  );
  const relayed = relay !== undefined;
  const shown = useMemo(() => (relayed ? relayedSnapshot(snapshot) : snapshot), [relayed, snapshot]);
  // The relay's draft comes in once at mount (the caller keys by relay target); a draft handed back
  // replaces the prompt.
  useLayoutEffect(() => {
    const start = latest.current;
    if (!start) return;
    const put = (draft: ComposerDraft) => {
      inner.current?.take();
      if (draft.text || draft.attachments.length) inner.current?.restore(draft.text, draft.attachments);
    };
    put(start.initial);
    return start.subscribe(put);
  }, []);
  if (!relay) return props;
  const kept: Partial<Props> = {};
  for (const key of RELAY_KEEPS) (kept as Record<string, unknown>)[key] = props[key];
  return {
    ...kept,
    snapshot: shown,
    chips: relay.chips ?? noChips,
    onStop: noStop,
    onSend: (text, attachments) => latest.current?.send?.(text, attachments ?? []) ?? false,
    blockSend: !relay.send,
    placeholder: relay.placeholder,
    chatKnown: false,
    leading: null,
    handle: relayHandle,
    relayed: true,
    attachRefusal: relay.attachRefusal,
    onUnplacedQuotes: (quotes) => latest.current?.onUnplacedQuotes(quotes),
    // The first is the empty prompt from mount, before the relay's draft comes in.
    onDraftChange: (draft) => {
      if (mounted.current) latest.current?.onChange(draft);
      else mounted.current = true;
    },
  };
}

/// The composer redraws only when a prop changes: handlers keep identity across pane renders
/// (stableHandlers.ts) and the snapshot keeps identity while nothing shown changed
/// (composer/composerView.ts). A relayed one (`relay`) is the same composer.
/// Function props called only on send or queue restore, never while drawing, are held like `on*` handlers. The pane
/// passes `holdsSend` inline, so every streamed tool-output chunk redrew the composer in the frames
/// a typed key waits on.
const CALL_TIME_PROPS = ["holdsSend", "readLocalQueueDraft"] as const;

function idSet(items: readonly { id: string }[]): Set<string> {
  const out = new Set<string>();
  for (let i = 0; i < items.length; i += 1) out.add(items[i]!.id);
  return out;
}

function countOriginalUploads(
  attachments: readonly ComposerAttachment[],
  originalUploads: ReadonlySet<string>,
): number {
  if (originalUploads.size === 0 || attachments.length === 0) return 0;
  let count = 0;
  for (let i = 0; i < attachments.length; i += 1) {
    if (originalUploads.has(attachments[i]!.id)) count += 1;
  }
  return count;
}

export function Composer(props: Props) {
  const stable = useStableHandlers(useRelayProps(props), CALL_TIME_PROPS);
  usePropChurn("composer", stable, acpmuxPerf.enabled, (key) => acpmuxPerf.render(key));
  return <MemoComposer {...stable} />;
}

/// The prompt box with the agent's `/` command menu: the prompt over a bar with +, mode and model
/// chips, and a round Send that becomes Stop while a turn runs and the prompt is empty. Enter sends,
/// Shift+Enter breaks the line. The menu opens while the prompt is a single leading `/word`, filters
/// as it grows, and picking writes `/name ` for arguments.
function ComposerFrame({
  snapshot,
  guestHarnesses,
  headerCwd,
  turnQueue,
  chips: Chips,
  onSend,
  onBindSendGesture,
  holdsSend,
  onBindSendAhead,
  onBindSideGesture,
  transcriptFollowing,
  onStop,
  onResume,
  queueReturns,
  onQueueRemove,
  onQueueCancelEdit,
  onQueuePullAll,
  onQueueChange,
  queueTranscriptTarget,
  onQueueLost,
  onQueueSideChat,
  sendsToSide,
  queueImage,
  readLocalQueueDraft,
  onQueueRestoreUnavailable,
  draft,
  chatKnown = true,
  stackAbove = false,
  hasRunningSubagents = false,
  leading,
  accessory,
  dictating = false,
  dictation,
  prompt,
  onEdit,
  onCmuxCommand,
  onLocalCommand,
  onUnsentDraft,
  onDraftSettled,
  onTyping,
  onPromptEdit,
  onSuggestionTaken,
  keptAttachments,
  onImportFile,
  importSandboxed,
  searchFiles,
  capture,
  canRecord,
  plusExtensions,
  onPlusCommand,
  upload,
  localPaths,
  onProject,
  onComputer,
  onCloudMachinePicked,
  projectChoices,
  machineFolders,
  onBrowseProject,
  extraFolders,
  onNewWorktree,
  onGitHubHere,
  onCloneRepository,
  onNoProject,
  onCloudFolderWaiting,
  onNewProject,
  noProject,
  sourceRepository,
  cloningRepository,
  pendingRepository,
  onBrowseFolder,
  onConnect,
  onOffload,
  offloads,
  offloadReasons,
  onRefreshMachines,
  runMode,
  localName,
  environments,
  onNewChat,
  closeOnTrustAsk = false,
  onShell,
  onShellInterrupt,
  onMode,
  onOpenInWindow,
  onEmptyCommandReturn,
  handle,
  onUnplacedQuotes,
  sessionId,
  switching,
  blocked,
  blockSend = false,
  cloudStarting = false,
  onCloudStartQueue,
  authBlock,
  authBlocked = false,
  authChecking = false,
  placeholder,
  onOpenContext,
  onCompact,
  onReconnectMachine,
  onDraftChange,
  attachRefusal,
  relayed = false,
  onFocusEdge,
  onFilled,
}: Props) {
  acpmuxPerf.render("composer");
  const t = useT();
  const signInCtx = useSignIn();
  // A send held while acpmux starts or reconnects stays in the prompt; this says so (sendWhenReady.ts).
  const heldForHost = useSyncExternalStore(sendsHeldForHost.subscribe, sendsHeldForHost.get);
  // The chat's peer link for the quiet row, as acpmux reports it; null on this Mac (peerLink.ts).
  const machineLink = peerLink(snapshot);
  const chrome = useComposerChrome();
  // Off (a queued row's ⋯ menu, queueing.ts): a mid-turn send steers on every key.
  const queueing = useQueueing();
  // A press outside an open chip menu only closes it (menuPressGuard.ts).
  useMenuPressGuard();
  /// Where the open Search files palette draws (the form's parent); null while closed.
  // Keyed by `searchFiles` so switching chats/folders closes the palette on Frame 1 with no post-paint flash.
  const [findingFilesFor, setFindingFilesFor] = useState<{ key: typeof searchFiles; host: HTMLElement } | undefined>(
    undefined,
  );
  const findingFiles =
    findingFilesFor !== undefined && findingFilesFor.key === searchFiles ? findingFilesFor.host : null;
  // `/help`'s sheet (HelpSheet.tsx), where the `/` list draws. Keyed by `sessionId` so switching chats closes it on Frame 1.
  const [helpOpenFor, setHelpOpenFor] = useState<{ session: string | undefined } | undefined>(undefined);
  const helpOpen = helpOpenFor !== undefined && helpOpenFor.session === sessionId;
  useLayoutEffect(() => {
    if (helpOpenFor !== undefined && helpOpenFor.session !== sessionId) {
      setHelpOpenFor((current) => (current !== undefined && current.session !== sessionId ? undefined : current));
    }
  }, [helpOpenFor, sessionId]);
  useLayoutEffect(() => {
    if (findingFilesFor !== undefined && findingFilesFor.key !== searchFiles) {
      setFindingFilesFor((current) => (current !== undefined && current.key !== searchFiles ? undefined : current));
    }
  }, [findingFilesFor, searchFiles]);
  const openFileSearch = useCallback(() => {
    const host = form.current?.parentElement;
    setFindingFilesFor(host ? { key: searchFiles, host } : undefined);
  }, [searchFiles]);
  // Search Files… (command palette, cx-ncc.69) opens the same search as the + menu.
  useEffect(() => {
    if (!searchFiles) return;
    const open = () => openFileSearch();
    window.addEventListener("cmux-acpmux-searchFiles", open);
    return () => window.removeEventListener("cmux-acpmux-searchFiles", open);
  }, [openFileSearch, searchFiles]);
  // Search files covers the transcript, so it mounts in the composer's parent (pane's main column),
  // not in the composer the slash menu anchors to.
  const form = useRef<HTMLFormElement>(null);
  // A chat New Tab just started: the box glides down from New Tab's place (composer/composerHandover.ts).
  const chatViewParked = useContext(ChatViewParked);
  useLayoutEffect(() => {
    if (!chatViewParked) glideComposerFromHeld(form.current);
  }, [chatViewParked]);
  // Focus-visible in the card (ComposerBox `onFocusVisible`): the form's `data-focused` and the dock's
  // edge read it, avoiding a `:has(> .acpmux-composer-box :focus-visible)` rechecked per inserted node
  // (transcript-motion-model step 7). Written to the DOM, not React state: focus renders nothing.
  const boxFocused = useRef(false);
  const focusEdge = useRef(onFocusEdge);
  const shellOn = useRef(false);
  const markFocus = useCallback((focused: boolean) => {
    boxFocused.current = focused;
    form.current?.toggleAttribute("data-focused", focused);
    focusEdge.current?.(focused && !shellOn.current);
  }, []);
  // The queue's list, as ComposerQueue mounts it: sets the form's `data-queue` (composerStates.css,
  // composerLocation.css), avoiding `:has(> .acpmux-composer-queue)`.
  const markQueue = useCallback((list: HTMLElement | null) => {
    (list?.parentElement ?? form.current)?.toggleAttribute("data-queue", list !== null);
  }, []);
  const importInput = useRef<HTMLInputElement>(null);
  // Seed from the handshake before the editor mounts; the relaunch draft and local cache can arrive
  // together, so the host value wins. After a relaunch, the chat's drawn copy's prompt
  // (chatSnapshot/restoredDraft.ts) stands in until acpmux answers, so the composer is full size from
  // the first frame. Text and caret live outside React state (composer/promptRef.current.ts): a key
  // renders only when what is drawn from the text changes (`facts`, below).
  const [promptText] = useState(
    () => new PromptText(draft ?? readPersistedDraft(sessionId) ?? restoredDraft(sessionId) ?? ""),
  );
  /// The same store for handlers and effects, as a ref so hooks reading the text needn't list it.
  const promptRef = useRef(promptText);
  /// Each write from here (not the field's typing) renders once, so the requested caret
  /// (`pendingCaret`) applies after the field takes the text.
  const writeText = (value: string, at: number) => {
    flushTyped();
    if (field.current && field.current.value() !== value) field.current.reset(value);
    promptRef.current.set(value, at);
    promptRef.current.draw();
  };
  /// Runs a text change's draft writes once per change, after its handler, as React's flush did.
  const textChanged = useRef<(fromTyping?: boolean) => void>(() => {});
  /// The session `textChanged` writes for, so a switch flushes a typed change to the chat it was typed in.
  const textChangedFor = useRef<string | undefined>(undefined);
  /// The person's typing presence (`onTyping`) for the current text.
  const typingSignal = useRef<() => void>(() => {});
  /// The text change underway is the person's own key (`promptChange`): its writes wait.
  const typingChange = useRef(false);
  /// A typed change's draft writes (remount cache, coalesced acpmux draft, new chat's `chat.unsentDraft`)
  /// and typing presence run once, `TYPED_FLUSH_MS` after a run's first key, never in the key's task
  /// (goals/typing-latency.md: about 0.5 ms a key on Linux WebKit). Each reads the text as it is then,
  /// so keys between cost one local cache write and coalesce daemon writes. Any blur, page hidden,
  /// switch, quit or unmount flushes both at once (`flushDaemon`).
  const typedFlush = useRef<{ timer: ReturnType<typeof setTimeout>; text: boolean; signal: boolean } | undefined>(
    undefined,
  );
  const flushTyped = (flushDaemon = true) => {
    const pending = typedFlush.current;
    if (pending) {
      clearTimeout(pending.timer);
      typedFlush.current = undefined;
      if (pending.text) textChanged.current(!flushDaemon);
      if (pending.signal) typingSignal.current();
    }
    if (flushDaemon && textChangedFor.current) flushScheduledDraftWrites(textChangedFor.current);
  };
  const holdTyped = (part: "text" | "signal") => {
    let pending = typedFlush.current;
    if (pending == null) {
      pending = { timer: setTimeout(() => flushTyped(false), TYPED_FLUSH_MS), text: false, signal: false };
      typedFlush.current = pending;
    }
    pending[part] = true;
  };
  useEffect(() => {
    let live = true;
    let queued = false;
    const stop = promptRef.current.subscribeText(() => {
      if (typingChange.current) return holdTyped("text");
      if (queued) return;
      queued = true;
      queueMicrotask(() => {
        queued = false;
        if (live) textChanged.current();
      });
    });
    const flushAll = () => flushTyped(true);
    window.addEventListener("pagehide", flushAll);
    const stopVisibility = subscribePageVisibilityWake(() => isPageHidden(document) && flushTyped());
    return () => {
      // Unmounting or a new store: write what was typed first.
      flushTyped(true);
      live = false;
      stop();
      window.removeEventListener("pagehide", flushAll);
      stopVisibility();
    };
  }, [promptText]);
  const [doneWhen, setDoneWhen] = useSessionScopedState(sessionId, "");
  const outcomeFieldId = useId();
  const doneWhenRef = useRef(doneWhen);
  // A relay's message goes as typed: no done-when.
  const outcomeAskEnabled = experimentArm(outcomeAsk) === "on" && !relayed;
  useLayoutEffect(() => {
    doneWhenRef.current = doneWhen;
  }, [doneWhen]);
  /// Shell mode: plain monospace field, Enter runs a command. The markdown prompt stays mounted beneath, keeping its draft.
  const [shell, setShell] = useState(false);
  const [shellText, setShellText] = useState("");
  const shellRef = useRef({ shell, shellText });
  const shellField = useRef<HTMLTextAreaElement>(null);
  const shellCaret = useRef<number | undefined>(undefined);
  const [active, setActive] = useState(0);
  /// The `/word` ending the caret (MarkdownField `onSlash`); opens the menu.
  const [slash, setSlash] = useState<SlashTrigger | undefined>();
  // @ picker (MentionMenu.tsx): active row key, and the prompt text Esc closed it on.
  const [mentionActive, setMentionActive] = useState<string | undefined>();
  // Suggested prompt Esc dismissed: its chat and PR, so it stays away for this chat only.
  const [suggestionDismissed, setSuggestionDismissed] = useState<string | undefined>();
  // The handle is made once: its notices read the current locale's strings.
  const tRef = useRef(t);
  const field = useRef<MarkdownFieldHandle>(null);
  const fieldRef = useCallback(
    (handle: MarkdownFieldHandle | null) => {
      field.current = handle;
      setRef(prompt, handle);
    },
    [prompt],
  );
  // Focus leaving the queue returns to the prompt. Stable for the composer's life: ComposerFrame renders on every key and the queue is memoised, so a new function redrew and re-laid out its rows each key.
  const leaveQueue = useCallback(() => field.current?.focus(), []);
  const queueHandle = useRef<ComposerQueueHandle | null>(null);
  // The editor stays mounted while a turn streams. Stable callbacks keep the memoized Milkdown field from reconciling on every snapshot; refs are refreshed below after render.
  const promptBeforeInput = useRef<NonNullable<MarkdownFieldProps["onBeforeInput"]>>(() => false);
  const promptChange = useRef<MarkdownFieldProps["onChange"]>(() => {});
  const promptCaret = useRef<NonNullable<MarkdownFieldProps["onCaret"]>>(() => {});
  const promptKeyDown = useRef<NonNullable<MarkdownFieldProps["onKeyDown"]>>(() => {});
  const promptReturnInput = useRef<NonNullable<MarkdownFieldProps["onReturnInput"]>>(() => {});
  const promptComposition = useRef<NonNullable<MarkdownFieldProps["onCompositionChange"]>>(() => {});
  const promptUnplacedQuotes = useRef(onUnplacedQuotes);
  // Emoji list (`useEmojiCompletion`, below), for the field's stable callbacks.
  const emojiNow = useRef<EmojiCompletion | undefined>(undefined);
  const stablePromptCallbacks = useMemo(
    () => ({
      onBeforeInput: (...args: Parameters<NonNullable<MarkdownFieldProps["onBeforeInput"]>>) =>
        promptBeforeInput.current(...args),
      onChange: (...args: Parameters<MarkdownFieldProps["onChange"]>) => promptChange.current(...args),
      onCaret: (at: number) => promptCaret.current(at),
      onKeyDown: (event: KeyboardEvent) => promptKeyDown.current(event),
      onReturnInput: (repeat?: boolean) => promptReturnInput.current(repeat),
      onEmoji: (trigger: EmojiTrigger | undefined) => emojiNow.current?.onEmoji(trigger),
      // The `@word` ending the caret, on any line (composer/emojiTokens.ts).
      onMention: (trigger: MentionTrigger | undefined) => promptRef.current.setMention(trigger),
      // Pasted `:code:`s become emoji once the table loads (on prompt focus).
      transformPaste: (pasted: string) => emojiNow.current?.transformPaste(pasted) ?? pasted,
      onCompositionChange: (value: boolean) => promptComposition.current(value),
      onUnplacedQuotes: (quotes: string[]) => promptUnplacedQuotes.current?.(quotes),
    }),
    [],
  );
  const pendingCaret = useRef<number | undefined>(undefined);
  /// When an editing key (input or composed text) last landed: a change soon after is typing, any other is applied from outside.
  const typedAt = useRef(Number.NEGATIVE_INFINITY);
  /// An outside value (draft, other chat's prompt, restore, send's clear): a prior key that changed nothing must not make it count as typing.
  const notTyped = () => {
    typedAt.current = Number.NEGATIVE_INFINITY;
  };
  /// The person edited (or cleared) this chat's prompt before its durable draft read answered: the read keeps their text, and a quit saves it.
  const editedBeforeHydration = useRef(false);
  /// Text the durable read left in the prompt (acpmux's draft or what it held): with nothing queued since, a quit compares against it, so an untouched prompt never clears a draft another client saved meanwhile.
  const hydratedText = useRef("");
  // A Codex skill sent as `/$name` is recalled as `/name` (slashCommands.ts withoutSkillDollars).
  const commandsNow = useRef(snapshot.commands);
  /// Codex skills picked into this draft, by shown name: on a name clash with a command, send still writes `/$name` (slashCommands.ts withSkillDollars).
  const pickedSkills = useRef(new Set<string>());
  const prompts = usePromptHistory(snapshot.rows, (sent) => withoutSkillDollars(sent, commandsNow.current));
  // Send becomes Stop in place: a double-click's second click or a click right after Enter must not cancel the new turn.
  const sentAt = useRef(0);
  // When the person last sent: a turn starting just after shows Stop at once (turnPresence.ts).
  const lastSent = useCallback(() => sentAt.current, []);
  /// What + wrote over the draft, so Escape can restore it.
  /// `shown`: the frame rendered the write. A blur in the same event (the + menu closing as it writes "/") reads the prior text.
  const plusDraft = useRef<{ written: string; original: string; shown?: boolean } | undefined>(undefined);
  useLayoutEffect(() => {
    if (plusDraft.current) plusDraft.current.shown = true;
  });
  const composing = useRef(false);
  // Send and Stop are separate buttons: focus on Send moves to its replacement.
  const refocusSend = useRef(false);
  /** Stop had focus when pressed; it leaves with the turn, so the prompt takes focus. */
  const refocusField = useRef(false);
  /// The session id owns the prompt; a page can switch sessions without remounting.
  const persistedSession = useRef(sessionId);
  const [slotMemory] = useState<SlotMemory>(() => newSlotMemory(sessionId));
  const hydratedSession = useRef<string | undefined>(undefined);
  const restoringSession = useRef(false);
  /// Set during a switch until the session change it brings (Lucas 2026-10-19).
  const carryPrompt = useRef(false);
  /// A folder-trust recovery carries only draft text: keep source chips with their chat while the destination is selected, release once rendered.
  const suppressedAttachmentCarry = useRef<{ from?: string } | undefined>(undefined);
  // After a new chat shows its location strip, keep its layout slot through the first send; reset on session key so a reopened chat doesn't inherit it.
  const sendButton = useRef<HTMLButtonElement>(null);
  const {
    showContextUsage,
    composerRing,
    spellChecking,
    composerVimKeys: vimKeys,
    scrollToBottomOnSend,
    plainFooter,
    followUpMode,
    composerPlaceholder,
  } = useComposerSettings();
  // Modal vim in the prompt (composer/vimKeys.ts) when `agentPane.composerVimKeys` is on. State is in a ref; only the mode renders.
  const vimState = useRef<VimState>(VIM_INITIAL);
  const [vimMode, setVimMode] = useState<VimMode>(VIM_INITIAL.mode);
  if (!vimKeys && vimMode !== VIM_INITIAL.mode) setVimMode(VIM_INITIAL.mode);
  useLayoutEffect(() => {
    if (vimKeys) return;
    vimState.current = VIM_INITIAL;
  }, [vimKeys]);
  // Claude's look draws desktop's draft-sensitive ↵ slot before the mic; Codex's draws ↑ after it, always present so the mic never steps (composerLook.ts; Leo 2026-11-04: "our codex style composer should look like codex's/chatgpt's").
  const look = useComposerLookWithV2();
  const buttonsVisible = useExperimentSwitch("composerButtonsVisible");
  const quietActions = plainFooter && !lookRowInBox(look);
  /// Set while the host hasn't taken the held prompt: Enter sends no copy.
  const sending = useRef(false);
  /// `sending`, as Send's look reads it during render.
  const [sendingShown, setSendingShown] = useState(false);
  const markSending = (on: boolean) => {
    sending.current = on;
    setSendingShown(on);
  };
  const resumeInFlight = useRef<{ sessionId?: string } | undefined>(undefined);
  const [resumePending, setResumePending] = useState<{ sessionId?: string } | undefined>(undefined);
  const readOnly = useTranscriptReadOnly();
  /// The chat's response annotations (annotations/annotationModel.ts): they go before the words.
  const annotationDraft = useAnnotationDraft(sessionId);
  /// The draft's annotations now (a handler bound before the last draw reads the store, not a render's copy).
  const annotationsNow = () => readAnnotationDraft(sessionId).annotations;
  /// Newest submit, for the handle's `send` (rendered after the trust answer lands).
  const submitNow = useRef<(force: boolean, steer?: boolean, gesture?: SendGesture, route?: "side") => boolean>(
    () => false,
  );
  /// Set while the send a finished dictation waited for goes (send, below).
  const dictationEnded = useRef(false);
  /// Newest `onOpenInWindow`, for a ⌘Return held until a screenshot chip is ready.
  const openInWindow = useRef(onOpenInWindow);
  const allowImages = snapshot.summary?.promptCapabilities?.image !== false;
  // Paste on prompt or shell field, and file drop anywhere (composer/attachmentIntake.tsx).
  // The composer card and the chat column a drag covers (composer/DropOverlay.tsx).
  const composerBox = useRef<HTMLDivElement | null>(null);
  const [dropHost, setDropHost] = useState<Element | null>(null);
  const setComposerBox = useCallback((element: HTMLDivElement | null) => {
    composerBox.current = element;
    setDropHost(element ? (element.closest(".acpmux-main") ?? element.ownerDocument.body) : null);
  }, []);
  const landingTarget = useCallback(() => composerBox.current, []);
  const {
    attachments,
    setAttachments,
    pending,
    loading,
    unsettled,
    cancel,
    goAhead,
    revive,
    originalFailures,
    originalUploads,
    needsOriginal,
    attachError,
    setAttachError,
    drop,
    dropLanded,
    attach,
    attachLater,
    refused: attachRefused,
  } = useAttachmentIntake({
    // A brought attachment is a prompt edit like a key: a draft read answering mid-load keeps the prompt with its placeholder (Leo, 2026-11-09: "the loading placeholder for attachments goes to the top... when it actually loads, it gets smashed in between text that you were typing"). In shell mode placement waits for the mode to end (inlineAttachments.tsx `place`).
    place: (chips, kind) => {
      typedAt.current = performance.now();
      box.current?.place(chips, kind);
    },
    allowImages,
    dropZone: () => composerBox.current?.closest(".acpmux-main") ?? null,
    // Parked under New Tab (App.tsx `parked`) the card is unseen: New Tab's box takes the drag.
    dropTarget: () => composerBox.current,
    // A drop the box takes puts the keyboard in the message box (composer/dropFocus.ts).
    dropField: () => field.current,
    // During a Cloud start the host carries text, not chips: files are refused with this note rather than lost with the tab.
    refusal: () => attachRefusal ?? (cloudStarting ? t("composer.cloudStartingAttach") : undefined),
    // A file pasted in shell mode is kept for the next prompt, uploads nothing; mode stays.
    pasteTarget: (target) =>
      shellField.current?.contains(target)
        ? { uploads: false }
        : field.current?.element()?.contains(target)
          ? { uploads: true }
          : undefined,
    ...(upload ? { upload } : {}),
    ...(localPaths ? { localPaths } : {}),
    // A screenshot still being read when the composer changes chat stays with its original chat (keptAttachments.ts), unless a switch carries the prompt over.
    scope: sessionId,
    // A chat on this Mac (Quick Chat too): attached videos show posters.
    localChat: chatProcessesHere(snapshot.summary),
    elsewhere: (chat, chips) => {
      if (keptAttachments) void keepElsewhere(keptAttachments, chat, chips);
    },
    carries: () => !suppressedAttachmentCarry.current && (carryPrompt.current || Boolean(switching)),
    suppressCarry: (from) => {
      const suppressed = suppressedAttachmentCarry.current;
      return Boolean(suppressed && suppressed.from === from);
    },
  });
  const attachmentsRef = useRef(attachments);
  // Browser picks removed (× or send) are released from the page: pins match chips.
  useReleasedPicks(attachments);
  // Each prompt change, for a caller keeping its own draft (ComposerRelay). Text lives outside React state (composer/promptText.ts): changes come by subscription, chips by render. The mount's empty report is skipped by `useRelayProps`.
  useEffect(() => {
    if (!onDraftChange) return;
    const report = () =>
      onDraftChange({
        text: promptText.text,
        attachments: attachments.filter((chip) => !chip.shellRun),
      });
    report();
    return promptText.subscribeText(report);
  }, [onDraftChange, promptText, attachments]);
  const pendingRef = useRef(pending);
  const originalUploadsRef = useRef(originalUploads);
  /// Whether the chat's kept chips were read (useKeptAttachments); the stash waits for it.
  const keptReadRef = useRef(false);
  // Latest of each, written as the render commits (readers are handlers, effects, the handle): a write during render keeps the composer out of the React Compiler and re-creates every child's props per key.
  useInsertionEffect(() => {
    shellRef.current = { shell, shellText };
    tRef.current = t;
    promptUnplacedQuotes.current = onUnplacedQuotes;
    commandsNow.current = snapshot.commands;
    openInWindow.current = onOpenInWindow;
    attachmentsRef.current = attachments;
    pendingRef.current = pending;
  });
  /// A new chat's text for the host (`onUnsentDraft`): words only. The host keeps no attachments, so every attachment token goes, loading placeholders included.
  const unsentText = (value: string) =>
    withoutInlineTokens(
      value,
      (id) =>
        attachmentsRef.current.some((chip) => chip.id === id) || pendingRef.current.some((chip) => chip.id === id),
    );
  // A send during a pasted screenshot's read goes once its chip is ready. It binds the gesture at once, since the upload would spend it meanwhile.
  const bindHeldSend = () => onBindSendGesture?.();
  // A video's read (composer/videoAttachments.ts) holds no send: the chip is its path from paste, and whatever the host has read by send goes along (Leo, 2026-11-10: "it's 99% of the time fine for it to just to be a path and stuff, so idk why it's so slow").
  const holdForAttachments = useSendWhenAttached<SendGesture>(loading, sessionId, unsettled, bindHeldSend);
  /// A prompt too large for one acpmux message waits for its images' originals to upload, then sends them as links (promptBudget.ts); removing one lets it go without.
  const holdForOriginals = useSendWhenOriginals<SendGesture>(
    countOriginalUploads(attachments, originalUploads),
    sessionId,
    bindHeldSend,
  );
  // The box makes a huge paste a chip; Paste as Plain Text keeps it raw (composer/pastedChips.ts).
  const box = useRef<ComposerBoxHandle>(null);
  // A paste outside any text field in the pane is appended to the prompt (composer/pasteAnywhere.ts).
  usePasteAnywhere(() => {
    const shellInput = shellRef.current.shell ? shellField.current : null;
    if (shellInput) {
      shellInput.focus();
      shellInput.setSelectionRange(shellInput.value.length, shellInput.value.length);
      return true;
    }
    const prompt = field.current;
    if (!prompt?.element()) return false;
    prompt.focus();
    prompt.setCaret(Number.MAX_SAFE_INTEGER);
    return true;
  });
  // + then Attach files clicks this input: system file chooser (open panel in the app).
  const chooser = useRef<HTMLInputElement>(null);
  useLayoutEffect(() => {
    if (refocusField.current && !snapshot.isWorking) {
      refocusField.current = false;
      if (!document.activeElement || document.activeElement === document.body)
        focusRoute(field.current, "system", "the turn ended: the composer");
    }
    if (!refocusSend.current) return;
    const focused = document.activeElement;
    // The user moved on: leave their focus alone.
    if (focused && focused !== document.body && focused !== sendButton.current) {
      refocusSend.current = false;
      return;
    }
    sendButton.current?.focus();
    if (snapshot.isWorking) refocusSend.current = false;
  });
  /// Single path for every answered read of `sessionId`'s acpmux draft (load or quit, whichever answers first): decides the prompt (hydratedDraft), sets the editor, records it as hydrated, writes to acpmux if needed, then marks the draft read. A later read reruns the rule on what the editor now holds, so it never overwrites a merge with a pre-merge prompt (cmux#28204 review at ffdbd9d1: a quit's read saved "saved\n\ntyped" while the editor held "typed", then the load's read wrote "typed" over the merge).
  const applyDraftRead = (session: string | undefined, saved: string | undefined): string => {
    const currentText = field.current?.value() ?? promptRef.current.text;
    const history = draftHistory(session);
    const edited = editedBeforeHydration.current || history.edited;
    editedBeforeHydration.current = false;
    // The held prompt is the relaunch copy's (chatSnapshot/restoredDraft.ts), acpmux's draft as last seen, not text to merge: untouched, acpmux's draft replaces it; typed on while acpmux still holds that draft, typed text stays. Merging would double an untouched copy.
    const stoodIn = restoredDraft(session);
    replacedRestoredDraft(session);
    const onCopy = stoodIn !== undefined && (edited ? (saved ?? "") === stoodIn : currentText === stoodIn);
    const next = hydratedDraft({
      current: currentText,
      restored: saved,
      ...history,
      read: history.read || onCopy,
      edited,
    });
    if (next.shown) {
      // Its own write (below) or none: the text effect doesn't rewrite it.
      restoringSession.current = next.text !== promptRef.current.text;
      notTyped();
      // Set the editor now, not next render: a quit about to unmount reads it, and a read answering before render must see the merge.
      if (field.current && field.current.value() !== next.text) field.current.reset(next.text);
      writeText(next.text, next.text.length);
      pendingCaret.current = next.text.length;
    }
    hydratedText.current = next.text;
    // A local remount cache or keystroke predated the daemon read: persist it.
    if (next.write) writePersistedDraft(session, next.text);
    else if (session && next.text === (saved ?? "")) noteDraftHeld(session, next.text);
    // After the write: a chat with nothing headed to acpmux is settled; one with a write out stays the page's until a later read finds it answered.
    markDraftRead(session);
    hydratedSession.current = session;
    flushPendingDraftWrites();
    return next.text;
  };
  // A new chat's text goes to the host at most every 300 ms while typing, and at once on hide, blur or send (unsentDraftThrottle.ts). Declared before the flushing handle: reading it earlier keeps the composer uncompiled.
  const unsentDraft = useRef<UnsentDraftThrottle | undefined>(undefined);
  /// A send resuming after a wait (`resumeSend`): its Computer Use hold only says why (`holdsSend` `late`).
  const sendResuming = useRef(false);
  /// Whether `draft` sends words to an agent: cmux's own commands except `/side` and `/btw` (`/cd @folder`, `/model`) send no prompt, so the Computer Use hold skips them.
  const sendsPrompt = (draft: string) => {
    const own = composerCommand(withoutInlineTokens(draft, attachmentId).trim(), snapshot.summary?.harness);
    return own?.kind !== "cmux" || own.command.action === "side" || own.command.action === "btw";
  };
  const restoreDraft = (restoredText: string, restoredAttachments: ComposerAttachment[], behind = false) => {
    // A prompt that went with response annotations comes back as its words, its annotations back on
    // the chip: the block is never editable text, and the next send never wraps it twice.
    const annotated = parseAnnotatedPrompt(restoredText);
    if (annotated) {
      if (sessionId) restoreAnnotations(sessionId, annotated.annotations);
      restoredText = annotated.request;
    }
    // A prompt coming back (refused, taken back, queue-edited) that went with a Codex skill as `/$name` is typed `/name`; send restores the `$`. Its skills are the draft's picks; with nothing typed they replace the old ones.
    const picks = pickedSkillsOf(restoredText, commandsNow.current);
    if (!(field.current?.value() ?? "").trim()) pickedSkills.current = picks;
    else for (const name of picks) pickedSkills.current.add(name);
    // A placed paste chip (markPastes) under the chip size returns as its draft text, remembered as a paste; only a huge one stays a chip.
    const restored = unmarkPastes(
      bindMarks(withoutSkillDollars(restoredText, commandsNow.current), restoredAttachments),
    );
    restoredText = restored.text;
    restoredAttachments = restored.attachments;
    box.current?.rememberPastes(restored.pastes);
    // The editor parses tokens synchronously: register payload IDs before replacing its document.
    attachmentsRef.current = appendAttachments(attachmentsRef.current, restoredAttachments);
    // Put back, not typed: the sending Enter says nothing about this change.
    notTyped();
    // What returns goes first; later typing/attachments follow. `behind`: goes after existing text (prompts held by folder trust, sent after one already returned: trustHeld.ts).
    const typed = field.current?.value() ?? "";
    const next = restoredPrompt(typed, restoredText, behind);
    // A field whose editor is still starting (chat composer mounting as a New Tab page leaves) takes it as its first content.
    if (!field.current?.type(next)) {
      writeText(next, next.length);
    }
    // A queued prompt taken back morphs into the field (unpopMorph.ts).
    playUnpop(composerBox.current);
    if (restoredAttachments.length)
      setAttachments((current) => {
        const others = current.filter((attachment) => !restoredAttachments.some((back) => back.id === attachment.id));
        return behind ? [...others, ...restoredAttachments] : [...restoredAttachments, ...others];
      });
  };
  const restoreDrafts = (items: readonly { text: string; attachments: ComposerAttachment[] }[]) => {
    if (!items.length) return;
    const typed = field.current?.value() ?? "";
    if (!typed.trim()) pickedSkills.current = new Set();
    const texts: string[] = [];
    let restoredAttachments: ComposerAttachment[] = [];
    let restoredAnnotations = false;
    for (const item of items) {
      let text = item.text;
      const annotated = parseAnnotatedPrompt(text);
      if (annotated) {
        if (sessionId) restoreAnnotations(sessionId, annotated.annotations);
        if (annotated.annotations.length > 0) restoredAnnotations = true;
        text = annotated.request;
      }
      for (const name of pickedSkillsOf(text, commandsNow.current)) pickedSkills.current.add(name);
      const restored = unmarkPastes(bindMarks(withoutSkillDollars(text, commandsNow.current), item.attachments));
      box.current?.rememberPastes(restored.pastes);
      if (restored.text.trim()) texts.push(restored.text);
      if (restored.attachments.length)
        restoredAttachments = appendAttachments(restoredAttachments, restored.attachments);
    }
    const pulled = texts.join("\n\n");
    if (!pulled && !restoredAttachments.length && !restoredAnnotations) return;
    // The editor parses tokens synchronously: register payload IDs before replacing its document.
    attachmentsRef.current = appendAttachments(attachmentsRef.current, restoredAttachments);
    // Put back, not typed: the sending Enter says nothing about this change.
    notTyped();
    // Pulled prompts go ahead of any existing draft without deduplicating identical queued messages.
    const next = !pulled ? typed : !typed.trim() ? pulled : `${pulled}\n\n${typed}`;
    if (!field.current?.type(next)) {
      writeText(next, next.length);
    }
    playUnpop(composerBox.current);
    if (restoredAttachments.length)
      setAttachments((current) => {
        const others = current.filter((attachment) => !restoredAttachments.some((back) => back.id === attachment.id));
        return [...restoredAttachments, ...others];
      });
  };
  /// The handle's restore: last committed render's (handle is made once).
  const restoreNow = useRef(restoreDraft);
  const restoreAllNow = useRef(restoreDrafts);
  // Stash (composer/useDraftStash.ts): ⌃S sets the draft aside and empties the prompt; ⌃S on an empty prompt or a Stashed chip pick returns the newest (or picked) before anything typed meanwhile, so nothing is replaced.
  const newChatKey = useNewChatStash();
  const stashChat = sessionId ?? newChatKey;
  /// A stash or restore is the person's edit like typing: a pending durable draft read merges with it (applyDraftRead) rather than writing acpmux's older draft over a restored one whose stash is dropped.
  const stashEdited = () => {
    if (hydratedSession.current !== sessionId) editedBeforeHydration.current = true;
    noteDraftEdited(sessionId);
  };
  const {
    stashed,
    unstash,
    toggle: toggleStash,
  } = useDraftStash(
    stashChat,
    {
      held: () => ({
        text: field.current?.value() ?? promptRef.current.text,
        attachments: attachmentsRef.current.filter((chip) => !chip.shellRun),
      }),
      // An attachment loading, an image original uploading (a send waits for both), or the chat's chips unread (that read would overwrite a restored draft's): clearing or restoring now loses one.
      loading: () => pendingRef.current.length > 0 || originalUploadsRef.current.size > 0 || !keptReadRef.current,
      clear: () => {
        stashEdited();
        notTyped();
        if (!field.current?.type("")) writeText("", 0);
        attachmentsRef.current = attachmentsRef.current.filter((chip) => chip.shellRun);
        setAttachments((current) => current.filter((chip) => chip.shellRun));
      },
      restore: (restoredText, restoredAttachments) => {
        stashEdited();
        restoreDraft(restoredText, restoredAttachments);
      },
      takeKeys: () => focusRoute(field.current, "person", "a stashed draft came back: the composer"),
    },
    sessionId ? newChatKey : undefined,
  );
  // A new chat's stack follows it into its session once it has one, and to the tab's key once
  // the tab is known (`stashMoves`). A page opened on a session moves none of the tab's leftovers
  // (e.g. a move that failed before a reload); the session's Stashed list shows them.
  const stashedFor = useRef<{ sessionId?: string; newChatKey: string } | undefined>(undefined);
  useEffect(() => {
    const now = { sessionId, newChatKey };
    for (const [from, to] of stashMoves(stashedFor.current ?? now, now, !stashedFor.current)) void moveStash(from, to);
    stashedFor.current = now;
  }, [sessionId, newChatKey]);
  useImperativeHandle(
    handle,
    () => ({
      draft() {
        return {
          text: field.current?.value() ?? promptRef.current.text,
          attachments: attachmentsRef.current.filter((attachment) => !attachment.shellRun),
        };
      },
      take() {
        const taken = {
          text: field.current?.value() ?? promptRef.current.text,
          attachments: attachmentsRef.current.filter((attachment) => !attachment.shellRun),
        };
        // Removed by the page, not typed: not a person's edit.
        notTyped();
        attachmentsRef.current = attachmentsRef.current.filter((attachment) => attachment.shellRun);
        setAttachments((current) => current.filter((attachment) => attachment.shellRun));
        if (!field.current?.type("")) {
          writeText("", 0);
        }
        return taken;
      },
      draftText: () =>
        withoutInlineTokens(field.current?.value() ?? promptRef.current.text, (id) =>
          attachmentsRef.current.some((attachment) => attachment.id === id),
        ),
      suppressAttachmentCarryFor(sessionId) {
        suppressedAttachmentCarry.current = { from: sessionId };
      },
      clearAttachmentCarrySuppression() {
        suppressedAttachmentCarry.current = undefined;
      },
      restore: (restoredText, restoredAttachments, behind) =>
        restoreNow.current(restoredText, restoredAttachments, behind),
      restoreAll: (items) => restoreAllNow.current(items),
      withdraw(landedText, landedAttachments) {
        const now = field.current?.value() ?? promptRef.current.text;
        const next = withoutHandedBack(now, landedText);
        if (next !== now) {
          notTyped();
          if (!field.current?.type(next)) writeText(next, next.length);
        }
        const ids = landedAttachments
          .map((chip) => chip.id)
          .filter((id) => attachmentsRef.current.some((chip) => chip.id === id));
        if (!ids.length) return;
        attachmentsRef.current = attachmentsRef.current.filter((chip) => !ids.includes(chip.id));
        setAttachments((current) => current.filter((chip) => !ids.includes(chip.id)));
        for (const id of ids) field.current?.removeInline(id);
      },
      attach(attachment) {
        // A Cloud start is out: no chip comes in from any caller; the note says why (`refusal`).
        if (attachRefused()) return;
        // A pick past the composer's maximum says so, as a dropped file does.
        const held = attachmentsRef.current;
        const next = appendAttachments(held, [attachment]);
        // Ahead of the render, so each of several simultaneous picks counts the earlier ones.
        attachmentsRef.current = next;
        setAttachments((current) => {
          const next = appendAttachments(current, [attachment]);
          return next;
        });
      },
      attachLater,
      attachFiles(files, kind) {
        if (files.length) void attach(files, true, kind);
      },
      detach(ids) {
        setAttachments((current) => current.filter((chip) => !ids.includes(chip.id)));
        // Their places in the text go too: no empty atom stays in the draft.
        for (const id of ids) field.current?.removeInline(id);
      },
      // An imperative send (the Trust continuation's) runs long after its key press: notice-only.
      send: () => runResumed(sendResuming, () => submitNow.current(true)),
      focus: () => field.current?.focus(),
      prefill(prefix) {
        const typed = (field.current?.value() ?? promptRef.current.text).trimStart();
        if (!typed.startsWith(prefix.trimEnd())) {
          const next = prefix + typed;
          pendingCaret.current = next.length;
          writeText(next, next.length);
        }
        field.current?.focus();
      },
      quoteReply(markdown) {
        notTyped();
        if (!field.current?.quoteReply(markdown)) {
          const typed = promptRef.current.text;
          const next = typed ? typed + "\n\n" + markdown : markdown;
          pendingCaret.current = next.length;
          writeText(next, next.length);
          field.current?.focus();
        }
      },
      wakeState: () => {
        const attachments = attachmentsRef.current.filter((chip) => !chip.shellRun);
        return {
          attachments,
          shell: shellRef.current.shell,
          shellText: shellRef.current.shellText,
        };
      },
      async settleDraft() {
        // Flush pending typed-change writes first: what follows compares with what they queued.
        flushTyped();
        // The editor's value, not React's state: counts a keystroke whose effects haven't run.
        let typed = field.current?.value() ?? promptRef.current.text;
        const session = persistedSession.current;
        // Typed while the chat loaded and acpmux's draft never read: read it now so the quit keeps
        // both (mergedDraft). No answer: as before.
        let readAnswered = !session || draftWasRead(session);
        if (session && hydratedSession.current !== session && editedBeforeHydration.current && !readAnswered) {
          const saved = await readDurableDraftState(session);
          if (!saved) {
            // A failed read is not an empty draft. Keep the text in the remount cache and send nothing
            // to acpmux until a read succeeds, so reconnect can't overwrite a durable draft.
            cachePersistedDraft(session, field.current?.value() ?? promptRef.current.text);
            const unsent = unsentDraft.current;
            if (unsent) unsent.push(unsentText(field.current?.value() ?? promptRef.current.text));
            await Promise.all([unsent?.settle(), settlePendingDraftWrites()]);
            return;
          }
          // The composer moved to another chat while acpmux answered: the text stays in the remount
          // cache (see the text effect), and that chat's own read merges it.
          if (persistedSession.current !== session) {
            await Promise.all([unsentDraft.current?.settle(), settlePendingDraftWrites()]);
            return;
          }
          // Re-read after the async call: the person may have typed meanwhile. Same step as the read on
          // open (applyDraftRead): the merge is written before the draft counts as read.
          typed = applyDraftRead(session, saved.draft);
          // Unread still when the merge did not fit (applyDraftRead): the typing is not written.
          readAnswered = draftWasRead(session);
        }
        // A restore not yet committed (`restoringSession`) is acpmux's own draft; writing the stale
        // editor would clear it. Before the durable read answers, only typed text goes; an untouched
        // editor leaves acpmux's draft alone.
        const ready = hydratedSession.current === session || (editedBeforeHydration.current && readAnswered);
        const known =
          lastQueuedDraftText(session ?? "") ??
          (hydratedSession.current === session ? hydratedText.current : undefined);
        if (session && ready && !restoringSession.current && typed !== known) {
          writePersistedDraft(session, typed);
        }
        const unsent = unsentDraft.current;
        if (unsent) unsent.push(unsentText(typed));
        await Promise.all([unsent?.settle(), settlePendingDraftWrites()]);
      },
      wake(state) {
        const back = state.attachments ?? [];
        if (back.length)
          setAttachments((current) => [
            ...back,
            ...current.filter((chip) => !back.some((kept) => kept.id === chip.id)),
          ]);
        if (state.shell) {
          setShell(true);
          setShellText(state.shellText ?? "");
          shellCaret.current = state.shellText?.length ?? 0;
        }
      },
    }),
    [setAttachments, attachLater, attachRefused, attach],
  );
  useEffect(() => {
    if (!draft) return;
    // The prompt's DOM value is the typed text; a draft never replaces it. One arriving after the
    // person started typing goes before their text so neither is lost (mergedDraft).
    const typed = field.current?.value() ?? promptRef.current.text;
    // Merge only before the page read this chat's draft; after, the prompt is the draft.
    if (draftWasRead(persistedSession.current)) return;
    const next = mergedDraft(typed, draft);
    if (next === typed) return;
    notTyped();
    field.current?.reset(next);
    writeText(next, next.length);
    pendingCaret.current = next.length;
  }, [draft]);
  useEffect(() => {
    if (switching) carryPrompt.current = true;
  }, [switching]);
  useEffect(() => {
    if (persistedSession.current === sessionId) return;
    // A switch's new session has no draft yet: the prompt typed before the pick moves to it.
    const carried = carryPrompt.current ? (field.current?.value() ?? promptRef.current.text) : "";
    const previous = persistedSession.current;
    // The composer had no chat yet (page loading/reconnecting, new chat just started): what it
    // holds was typed for this chat, so it stays, merged with the saved draft.
    const typedBefore =
      previous === undefined && !carryPrompt.current ? (field.current?.value() ?? promptRef.current.text) : "";
    if (previous && hydratedSession.current === previous) {
      flushScheduledDraftWrites(previous);
      const leaving = field.current?.value() ?? promptRef.current.text;
      const known = lastQueuedDraftText(previous) ?? hydratedText.current;
      if (leaving !== known) writePersistedDraft(previous, leaving);
    }
    // Leaving that chat: only a quit compares its queued text, and only for the shown chat.
    forgetQueuedDraft(previous);
    persistedSession.current = sessionId;
    // Another chat's prompt comes in: earlier keys were not typed for it.
    notTyped();
    hydratedSession.current = undefined;
    editedBeforeHydration.current = false;
    restoringSession.current = true;
    const restored = readPersistedDraft(sessionId) ?? "";
    // A relaunch draft arrives with the handshake alongside the session reset. Keep it when the
    // remount cache is empty, else this effect could clear it before the editor initializes.
    // A chat's own saved draft wins: carried text only fills a session with none (a switch's new
    // session). Merge only before the page read this chat's draft; after, typed text wins.
    const initial = typedBefore.trim()
      ? draftWasRead(sessionId)
        ? typedBefore
        : mergedDraft(typedBefore, restored || draft)
      : restored || carried || draft || restoredDraft(sessionId) || "";
    // Not yet acpmux's: the durable read merges it with acpmux's draft and writes the result.
    if (typedBefore.trim()) {
      editedBeforeHydration.current = true;
      noteDraftEdited(sessionId);
      if (sessionId) cachePersistedDraft(sessionId, initial);
    }
    writeText(initial, initial.length);
    pendingCaret.current = initial.length;
  }, [sessionId, draft]);
  // The pane closes: its queued text still goes to acpmux, but no quit compares it again.
  useEffect(() => () => forgetQueuedDraft(persistedSession.current), []);
  // The chat's own chips return with its prompt; a switch carries held ones (keptAttachments.ts).
  const keptRead = useKeptAttachments(
    sessionId,
    attachments,
    setAttachments,
    keptAttachments,
    () => !suppressedAttachmentCarry.current && carryPrompt.current,
    (from) => {
      const suppressed = suppressedAttachmentCarry.current;
      return Boolean(suppressed && suppressed.from === from);
    },
  );
  // Read later by the stash and the handle, from the committed render (a write during render
  // keeps the composer out of the React Compiler).
  useInsertionEffect(() => {
    originalUploadsRef.current = originalUploads;
    restoreNow.current = restoreDraft;
    restoreAllNow.current = restoreDrafts;
    keptReadRef.current = keptRead;
  });
  // Runs after useKeptAttachments' session read/effects. Recovery copied text only; ordinary
  // switching can carry attachments once the destination session is shown.
  useEffect(() => {
    const suppressed = suppressedAttachmentCarry.current;
    if (suppressed && sessionId !== suppressed.from) suppressedAttachmentCarry.current = undefined;
  }, [sessionId]);
  // WEB-SWAP: a web update reloads the page only when the prompt returns intact: text and chips
  // kept with the chat (composerDraft.ts, keptAttachments.ts), nothing sending, reading or
  // dictating, no shell mode (pages/shared/webSwap.ts).
  const swapState = useRef({ dictating, reading: 0, sessionId, chips: 0, relayed });
  useInsertionEffect(() => {
    swapState.current = { dictating, reading: pending.length, sessionId, chips: attachments.length, relayed };
  });
  useEffect(
    () =>
      holdWebSwap(() => {
        const state = swapState.current;
        if (sending.current) return "composer.sending";
        if (state.dictating) return "composer.dictation";
        if (state.reading) return "composer.attachment-reading";
        // A new chat's prompt has no chat to keep it with. A relay's draft is the relay's
        // (subagentDrafts.ts holds a swap for one it could not store).
        if (!state.sessionId) {
          if (!state.relayed && ((field.current?.value() ?? promptRef.current.text).trim() || state.chips))
            return "composer.new-chat";
        } else if (hydratedSession.current !== state.sessionId) return "composer.draft-restoring";
        // Last: a hidden-chat release skips it (wake state carries shell mode, webSwap.ts
        // WAKE_CARRIED_HOLDS), so it must not hide a hold the release keeps the page for.
        if (shellRef.current.shell) return "composer.shell";
        return null;
      }),
    [],
  );
  // After the session effect, so a switch ending with a session change still carries.
  useEffect(() => {
    if (!switching) carryPrompt.current = false;
  }, [switching]);
  // Re-read whenever the native action map is installed or replaced (a reconnect), via a
  // subscription, not a render: a drop and reconnect ("Waiting for the agent service") redrew
  // the composer only to run this (Leo, 2026-11-22: "idk if the waiting for agent service
  // nonsense has anything to do with it").
  useEffect(() => {
    // A counter object, not a captured `let`: the React Compiler cannot lower `++` on a captured
    // variable and skipped the whole component.
    const generation = { n: 0 };
    const read = () => {
      generation.n += 1;
      const request = generation.n;
      void readDurableDraftState(sessionId).then((state) => {
        if (request !== generation.n) return;
        // Settled once acpmux answered, or the page asked and it could not say (no drafts support, a
        // dropped read); not while no client can ask yet.
        if (sessionId && (state || readsDurableDrafts())) onDraftSettled?.(sessionId);
        // No answer from acpmux (action map missing, connection failed or dropped): its draft is
        // unknown, so the chat is not hydrated. Typed text stays in the remount cache and goes only
        // after a read answered and merged (the next action map version reruns this).
        if (sessionId && !state) return;
        applyDraftRead(sessionId, state?.draft);
        // A web update reloaded the page while the prompt had focus: take it back, caret where it was
        // (pages/shared/webSwap.ts).
        if (takeWebSwapFocus("composer"))
          requestAnimationFrame(() => {
            focusRoute(field.current, "system", "the composer mounted");
            field.current?.setCaret(Number.MAX_SAFE_INTEGER);
          });
      });
    };
    read();
    const off = onDraftActionsChanged(read);
    return () => {
      generation.n += 1;
      off();
    };
  }, [sessionId, onDraftSettled]);
  // The relaunch copy's script loads `async`, so it can land after mount: its prompt still goes
  // in before acpmux's read answers, while nothing was typed and the prompt is empty.
  useEffect(() => {
    if (!sessionId) return;
    const take = () => {
      if (hydratedSession.current === sessionId || editedBeforeHydration.current) return;
      const shown = restoredDraft(sessionId);
      if (!shown || (field.current?.value() ?? promptRef.current.text).trim()) return;
      notTyped();
      if (field.current && field.current.value() !== shown) field.current.reset(shown);
      writeText(shown, shown.length);
      pendingCaret.current = shown.length;
    };
    window.addEventListener(RESTORED_CHAT_EVENT, take);
    return () => window.removeEventListener(RESTORED_CHAT_EVENT, take);
  }, [sessionId]);
  /// The text's draft write: on each text change (`textChanged`) and on a new session.
  const persistText = (session: string | undefined, text: string, fromTyping = false) => {
    if (restoringSession.current) {
      restoringSession.current = false;
      return;
    }
    if (hydratedSession.current !== session) {
      // Typed before the draft was read: kept for a remount (composer swapped out while the chat
      // loads or reconnects) and merged by the read before it goes to acpmux.
      if (editedBeforeHydration.current) cachePersistedDraft(session, text);
      return;
    }
    if (fromTyping) scheduleTypedDraftWrite(session, text);
    else writePersistedDraft(session, text);
  };
  useEffect(() => persistText(sessionId, promptRef.current.text), [sessionId]);
  // Detach at commit. Reattach after the session reset and its saved chips, even
  // when the next chat uses the same component. A later draft read merges this edit.
  useLayoutEffect(() => () => queueReturns?.detach(), [queueReturns, sessionId, keptRead, relayed]);
  useEffect(() => {
    if (!queueReturns || !sessionId || !keptRead || relayed) return;
    queueReturns.show(sessionId, (items) => {
      if (hydratedSession.current !== sessionId) editedBeforeHydration.current = true;
      noteDraftEdited(sessionId);
      restoreAllNow.current(items);
    });
  }, [queueReturns, sessionId, keptRead, relayed]);
  useEffect(() => {
    if (sessionId || !onUnsentDraft) return;
    const throttle = createUnsentDraftThrottle({
      send: onUnsentDraft,
      intervalMs: UNSENT_DRAFT_INTERVAL_MS,
    });
    unsentDraft.current = throttle;
    const flush = () => throttle.flush();
    window.addEventListener("pagehide", flush);
    const stopVisibility = subscribePageVisibilityWake(() => isPageHidden(document) && throttle.flush());
    return () => {
      window.removeEventListener("pagehide", flush);
      stopVisibility();
      throttle.flush();
      throttle.dispose();
      if (unsentDraft.current === throttle) unsentDraft.current = undefined;
    };
  }, [sessionId, onUnsentDraft]);
  const pushUnsent = (text: string) => {
    unsentDraft.current?.push(unsentText(text));
    // A Cloud start is out: the host may open its chat and close this tab any moment, seeding that
    // composer with what it holds, so each change goes now (the Send's clear included).
    if (cloudStarting) unsentDraft.current?.flush();
  };
  useEffect(() => {
    unsentDraft.current?.push(unsentText(promptRef.current.text));
    if (cloudStarting) unsentDraft.current?.flush();
  }, [sessionId, onUnsentDraft, cloudStarting]);
  useInsertionEffect(() => {
    // Another chat now: a pending typed change is the previous chat's, written with its writes.
    if (textChangedFor.current !== sessionId) flushTyped();
    textChangedFor.current = sessionId;
    textChanged.current = (fromTyping = false) => {
      persistText(sessionId, promptRef.current.text, fromTyping);
      pushUnsent(promptRef.current.text);
    };
    typingSignal.current = () => {
      const value = promptRef.current.text;
      if (value.trim()) onTyping?.(value, sessionId);
    };
  });
  const commands = snapshot.commands;
  const remote = remoteComposer(snapshot);
  // Permission modes live in the access chip beside +; the + menu keeps only Plan/Build.
  const permissionModes = (snapshot.summary?.modes?.availableModes ?? []).filter(
    (mode) => !/(^|[-_])plan$/i.test(mode.id),
  );
  const plan = snapshot.summary?.modes?.availableModes?.find((mode) => /(^|[-_])plan$/i.test(mode.id));
  const currentModeId = snapshot.summary?.modes?.currentModeId;
  const lastMode = useRef<{ sessionId?: string; mode?: string }>({});
  const modeSession = snapshot.summary?.sessionId;
  useInsertionEffect(() => {
    if (lastMode.current.sessionId !== modeSession) lastMode.current = { sessionId: modeSession };
    if (currentModeId && !/(^|[-_])plan$/i.test(currentModeId)) lastMode.current.mode = currentModeId;
  });
  const planning = plan?.id === currentModeId;
  /// Plan/Build: leaving Plan returns to the session's previous mode.
  const togglePlan = (planId: string) =>
    onMode?.(planning ? (lastMode.current.mode ?? permissionModes[0]?.id ?? planId) : planId);
  const planChoice: Choice | undefined =
    plan && onMode
      ? {
          id: `plan:${plan.id}`,
          name: planning ? t("picker.build") : t("picker.plan"),
          icon: planning ? <BuildIcon /> : <PlanIcon />,
        }
      : undefined;
  // A prompt recalled with ↑ keeps its arrows for history: no / or @ menu opens in it.
  const recallProbe = (value: string) => prompts.showing(() => field.current?.agentText(value) ?? value);
  const facts = usePromptFacts(promptText, recallProbe);
  const recalling = facts.recalling;
  // A `/word` at the prompt's start lists every command; one after a space or line break lists
  // those the agent reads anywhere (slashCommands.ts slashMatches). Opens only on a match:
  // `/tmp` with nothing to offer is plain text.
  const typedSlash = slash !== undefined && !facts.slashDismissed && !recalling ? slash : undefined;
  const query = typedSlash?.query;
  // The `/` menu's list, as on the New Tab (slashMenuCommands): tools only after `@`, skills
  // first, A to Z. Saved prompts lead (savedPrompts.ts); the prompt colours only the chat's own.
  const listed = useMemo(() => slashMenuCommands(commands ?? []), [commands]);
  const slashOpen = typedSlash !== undefined;
  const savedPrompts = useSavedPrompts(slashOpen);
  const menuCommands = useMemo(() => [...savedPromptCommands(savedPrompts), ...listed], [savedPrompts, listed]);
  const matches = useMemo(() => (typedSlash ? slashMatches(menuCommands, typedSlash) : []), [menuCommands, typedSlash]);
  const open = typedSlash !== undefined && matches.length > 0;
  const slashNames = useSlashNames(commands);
  // Each opening re-reads the list, so a prompt saved in another chat appears.
  useEffect(() => {
    if (slashOpen) void refreshSavedPrompts();
  }, [slashOpen]);

  // A new word or the list opening highlights the first row; Return takes it (returnPicks).
  // Arrow choice matters for a `$word` only: a new word, cleared draft or closed list forgets it.
  const [arrowed, setArrowed] = useState(false);
  // The mark counts too: a row arrowed at `/emil` is not chosen at `$emil`.
  const queryMark = typedSlash?.mark;
  useLayoutEffect(() => {
    setActive(0);
    setArrowed(false);
  }, [query, queryMark, open]);
  // `@` at a word start lists plugins (toolMentions.ts), then, for a specific word, matching
  // folders and files of the chat (mentionItems.ts). Computer use and browser use are always
  // offered, so the menu always has rows.
  // Extension mention providers (`@pr`): composer/extensionMentions.ts.
  const mentionPrefixes = useExtensionMentionPrefixes();
  const mentionTyped = !open && !recalling && !facts.mentionDismissed ? facts.mention : undefined;
  const mentionWord = mentionTyped?.query;
  const extensionMentions = useExtensionMentions(mentionWord, mentionPrefixes);
  // Any typed word asks for files; a short one lists only an exact file name (mentionItems.ts):
  // `@b` lists plugins, `@go` a root file `go`.
  const fileWord = mentionWord?.trim() ? mentionWord : undefined;
  const mentionSearch = useMentionSearch(searchFiles, fileWord);
  const mentionFiles = mentionResults(mentionSearch);
  // Recent @ picks are scoped to this chat's folder and machine, only where files are searched.
  const recentScope = searchFiles
    ? recentMentionScope(snapshot.summary?.cwd, snapshot.summary?.peer ?? snapshot.summary?.host)
    : undefined;
  const mentionProviderAsked =
    mentionWord !== undefined && mentionAsk(mentionWord, mentionPrefixes).prefix !== undefined;
  const mentions = useMemo(
    () =>
      mentionWord === undefined
        ? []
        : mentionItems({
            query: mentionWord,
            files: mentionFiles,
            recent: loadRecentMentionPaths(recentScope),
            harnesses: guestHarnesses,
            toolName: (tool) => t(tool.label),
            extension: extensionMentions,
            extensionFirst: mentionProviderAsked,
          }),
    [mentionWord, mentionFiles, guestHarnesses, recentScope, extensionMentions, mentionProviderAsked, t],
  );
  // A chat whose folder can't be searched (remote) opens the picker only on a matching row and
  // never hints at file search.
  // File results pending: asked, or about to be once typing settles.
  const mentionPending =
    !!searchFiles && !!fileWord?.trim() && (mentionSearch.kind === "idle" || mentionSearch.kind === "searching");
  // A short word whose lookups settled with no row opens nothing, so Return still sends. While
  // an answer is pending (exact file for `@go`, provider items for `@pr`) the picker holds Return
  // so it never sends the bare word; a specific word holds it for its files.
  const mentionAt =
    mentions.length > 0 ||
    mentionPending ||
    mentionProviderAsked ||
    (searchFiles && mentionWord !== undefined && mentionWantsFiles(mentionWord))
      ? mentionTyped
      : undefined;
  const mentionSelected = mentionSelection(mentions, mentionActive, mentionPending, mentionProviderAsked);
  useEffect(() => setMentionActive(undefined), [mentionWord]);
  // The `:` emoji list (composer/useEmojiCompletion.tsx), shared with New Tab; off while the `/`
  // or `@` list, a recalled prompt or shell mode has the keys.
  const emoji = useEmojiCompletion({ field, off: open || Boolean(mentionTyped) || recalling || shell });
  useInsertionEffect(() => {
    emojiNow.current = emoji;
  });
  const emojiAt = emoji.at;
  const emojiSelected = emoji.selected;
  const requestEmoji = emoji.request;
  // The @ list belongs to the focused prompt. Another pane's web view taking focus blurs this
  // window, not the prompt (WebKit keeps the element focused), leaving the list up over a prompt
  // that takes no keys (the emoji list's, Leo 2026-11-22). Close it as Esc does.
  useEffect(() => {
    const away = () => promptRef.current.dismiss("mention");
    window.addEventListener("blur", away);
    return () => window.removeEventListener("blur", away);
  }, []);
  // The table loads when the prompt is first focused (idle), so a first-thing paste converts its
  // `:code:`s too; it used to load on the first edit.
  useEffect(() => {
    const node = form.current;
    if (!node) return;
    const focused = () => emojiNow.current?.request();
    node.addEventListener("focusin", focused);
    return () => node.removeEventListener("focusin", focused);
  }, []);
  const listShown = open || Boolean(mentionAt) || Boolean(emojiAt);
  // A live command update can shrink the list under the selection.
  const selected = Math.min(active, Math.max(matches.length - 1, 0));
  useLayoutEffect(() => {
    const node = shellField.current;
    // Grows with the text via CSS (`field-sizing: content`, composerStates.css), as the prompt
    // does: setting height 0 and reading scrollHeight forced a layout on every render.
    if (!node || shellCaret.current === undefined) return;
    node.focus();
    node.setSelectionRange(shellCaret.current, shellCaret.current);
    shellCaret.current = undefined;
  });
  useLayoutEffect(() => {
    if (pendingCaret.current === undefined || !field.current) return;
    field.current.setCaret(pendingCaret.current);
    pendingCaret.current = undefined;
  });

  /// `typed`: the field's own change, already in it; otherwise written into it (a render).
  const edit = (value: string, at: number, typed = false) => {
    requestEmoji();
    // Esc closes a list for the text it was pressed on; any edit ends that, even one returning to
    // the same text, so the @ and emoji lists return as the / list does.
    if (!typingChange.current) flushTyped();
    promptRef.current.set(value, at, true);
    if (!typed) promptRef.current.draw();
    // Emptied (command run, prompt sent, text deleted): this pane no longer types, and the next
    // draft picks its own skills.
    if (!value.trim()) pickedSkills.current.clear();
    if (!value.trim() && sessionId) onTyping?.("", sessionId);
  };
  const notePicked = (command: SlashCommand) => {
    if (command.name.length > 1 && command.name.startsWith("$")) pickedSkills.current.add(shownName(command));
  };
  /// A recalled prompt replaces the draft: its skills become the draft's picks, old ones gone.
  const notePickedIn = (sent: string) => {
    pickedSkills.current = pickedSkillsOf(sent, commands);
  };
  // Last-picked commands (any chat) for the + menu's recent rows; re-read as + opens.
  const [recentCommandNames, setRecentCommandNames] = useState(loadRecentCommandNames);
  /// A saved prompt writes its text over the `/word`, variables filled (savedPrompts.ts
  /// fillPrompt); the first remaining variable is selected.
  const pickSaved = (command: SlashCommand) => {
    const body = command.body ?? "";
    const filled = fillPrompt(body, { cwd: snapshot.summary?.cwd, branch: snapshot.summary?.branch });
    const plain = field.current?.text();
    if (plain && typedSlash) {
      const start = Math.max(0, plain.selectionStart - typedSlash.length);
      const end = wordEnd(plain.value, plain.selectionStart);
      const value = plain.value.slice(0, start) + filled.text + plain.value.slice(end);
      const [from, to] = filled.open ?? [filled.text.length, filled.text.length];
      field.current?.writeText(value, start + from, start + to);
      focusRoute(field.current, "person", "a saved prompt was picked: the composer");
      return;
    }
    const next = filled.text;
    pendingCaret.current = next.length;
    edit(next, next.length);
    focusRoute(field.current, "person", "a saved prompt was picked: the composer");
  };
  const pick = (command: SlashCommand) => {
    if (command.source === "saved") return pickSaved(command);
    // A row that writes its own text (built-in tool, extension command) is not recallable: the +
    // menu's recents write `/name`, losing what it writes.
    if (!insertsText(command)) setRecentCommandNames(rememberRecentCommand(command.name));
    notePicked(command);
    // In place over the typed `/word`, surrounding text kept; the field reports the edit.
    if (field.current?.insertCommand(shownName(command), insertsText(command) ? command.insert : undefined)) {
      field.current.focus();
      return;
    }
    const next = applyCommand(promptRef.current.text, promptRef.current.caret, command);
    pendingCaret.current = next.caret;
    edit(next.text, next.caret);
    field.current?.focus();
  };
  const pickFromPlus = (command: SlashCommand) => {
    setRecentCommandNames(rememberRecentCommand(command.name));
    notePicked(command);
    const existing = field.current?.value() ?? promptRef.current.text;
    const next = `/${shownName(command)} ${existing}`;
    pendingCaret.current = next.length;
    edit(next, next.length);
    field.current?.focus();
  };
  /// The draft without what + wrote over it, while the text is still exactly that.
  const unwrapped = () => {
    const plus = plusDraft.current;
    const text = promptRef.current.text;
    return plus && plus.written === text ? plus.original : text;
  };
  /// `text` without tokens of attachments neither staged nor being read.
  const withoutDeadTokens = (text: string) => {
    const dead = inlineTokenSpans(text, (id) => attachmentId(id)).filter((span) => !span.known);
    return dead.reduceRight((rest, span) => rest.slice(0, span.from) + rest.slice(span.to), text);
  };
  /// An attachment id, staged or being read: its token in the text is a place, not words.
  const attachmentId = (id: string) =>
    attachmentsRef.current.some((chip) => chip.id === id) || pendingRef.current.some((chip) => chip.id === id);
  /// The person's words: the draft minus attachment places, for reading a command.
  const typedWords = () => withoutInlineTokens(unwrapped(), attachmentId);
  /// Writes the picked chat, folder or file over the `@word` being typed.
  const pickMention = (item: MentionItem) => {
    if (!mentionAt) return;
    rememberMentionPath(recentScope, item);
    // Written over the `@word` in place on its line as one undo step, plus one space (the text's
    // own if one follows); the editor escapes markdown formatting.
    const { shown } = mentionInsert(item);
    if (!field.current?.replaceBeforeCaret(1 + mentionAt.query.length, shown.trimEnd(), true)) return;
    field.current.focus();
  };
  const resumeSend = <T,>(run: () => T): T => runResumed(sendResuming, run);
  /// `kept`: the gesture an earlier hold of this send bound (`useSendWhenAttached`). `route`
  /// "side": the draft goes as `/side`'s prompt to a side chat forked from this one.
  const send = (force: boolean, steer = false, kept?: SendGesture, route?: "side"): boolean => {
    // A send waiting for its images' originals is replaced by this one: whatever this one does, the earlier never goes on its own.
    holdForOriginals(false, () => undefined);
    // acpmux refuses this chat on this connection (remoteEditing.ts): keep the draft.
    if (!remote.canSend) return false;
    // A Cloud start is out: the prompt stays (it goes to the started chat as a draft); Return must not start a second chat the host would close with this tab.
    if (cloudStarting) {
      // "Just go": Return queues the words with the start (no files: those wait for the chat).
      const queued = withoutDeadTokens(unwrapped()).trim();
      if (!onCloudStartQueue || !queued || attachments.length > 0 || !onCloudStartQueue(queued)) return false;
      edit("", 0);
      sentAt.current = Date.now();
      return true;
    }
    // The folder's trust question is open: the prompt stays.
    if (authBlock || authBlocked || blockSend || (blocked?.reason && !force)) return false;
    // The host has not taken the last prompt yet: Enter sends no copy, and the composer says so.
    if (sending.current) {
      setAttachError(t("composer.stillSending"));
      return false;
    }
    // A running dictation ends first, keeping its words, and this send goes once they are in the prompt (dictation.ts finish).
    if (dictation && isActive(dictation.state) && !shell && !dictationEnded.current) {
      dictation.finish(() => {
        // The session is over even if this render has not heard yet.
        holdFlag(dictationEnded, true, () => resumeSend(() => submitNow.current(force, steer, kept, route)));
      });
      return true;
    }
    // The field holds markdown with typed text escaped; the agent gets the text as typed.
    // A token whose attachment is gone (sent, clear undone before the field drops its node: inlineAttachments.tsx) goes as the field will hold it.
    const draftText = withoutDeadTokens(unwrapped());
    // Held before anything binds the gesture (a hold for files, a side chat): the draft stays.
    if (
      sendsPrompt(draftText) &&
      holdsSend?.(sentWords(draftText, attachments), sendResuming.current || submitResumed())
    )
      return false;
    // Attachments placed in the text go at their places (attachments.ts placeInline); a chip still being read is not one yet.
    // A Codex skill typed or picked as `/name` goes as `/$name` (slashCommands.ts withSkillDollars).
    const typedText = withSkillDollars(
      field.current?.agentText(draftText) ?? draftText,
      commands,
      pickedSkills.current,
    );
    const inText = placeInline(typedText.trim(), attachments, {
      dropped: (id) => pending.some((chip) => chip.id === id),
    });
    // A slash command reads from the words' start, wherever attachments sit: it goes first, attachments after, so the command and host still see it.
    // Only a command: cmux's own, a terminal-only spelling (counted with no attachments), or one the agent offers by name. Other "/" text (a path) is an ordinary prompt.
    const words = withoutInlineTokens(inText.text, attachmentId).trim();
    const slash = /^\/(\S+)/.exec(words)?.[1];
    const isCommand =
      slash !== undefined &&
      (composerCommand(words, snapshot.summary?.harness) !== undefined ||
        // A row that writes its own text (a tool's `@` word, an extension's) is never sent as `/name`.
        (commands ?? []).some((command) => command.name === slash && !insertsText(command)));
    let placed = isCommand
      ? { text: words, attachments: attachments.map(({ inline: _, ...attachment }) => attachment) }
      : inText;
    let prompt = placed.text;
    const command = composerCommand(prompt, snapshot.summary?.harness, attachments.length);
    // Send in side chat: the draft as written is `/side`'s prompt, through the command's own path.
    const side = route === "side" ? SIDE_COMMAND : undefined;
    let owned = side ?? (command?.kind === "cmux" ? command.command : undefined);
    const ownedArgs = side ? prompt : command?.kind === "cmux" ? command.args : undefined;
    // A bare `/plan` is the + menu's Plan/Build toggle: leaving Plan returns to the remembered mode.
    if (owned?.action === "plan" && !ownedArgs?.trim() && plan && onMode) {
      togglePlan(plan.id);
      setAttachError(undefined);
      plusDraft.current = undefined;
      edit("", 0);
      sentAt.current = Date.now();
      return true;
    }
    if (owned) {
      // A side question carries text only; staged files stay for the main turn. A file still being read counts too: /btw must not cancel it.
      if (owned.action === "btw" && (attachments.length > 0 || pending.length > 0)) return false;
      // `/side`'s prompt takes staged files to its side chat (#40066): it waits for a file still being read and for the originals a too-large prompt goes with.
      const sideFiles = owned.action === "side";
      if (sideFiles) {
        const again = (gesture?: SendGesture) => resumeSend(() => submitNow.current(force, steer, gesture, route));
        // Bound to no chat: one bound to this chat would not let its prompt go to the side chat.
        const bindSide = () => onBindSideGesture?.();
        if (holdForAttachments(again, kept, bindSide)) return false;
        const waits = awaitsOriginals(
          prompt,
          placed.attachments,
          (id) => originalUploads.has(id),
          {},
          undefined,
          needsOriginal,
        );
        if (holdForOriginals(waits, again, kept, bindSide)) return false;
      }
      if (owned.action === "help") {
        // The sheet reads the `/` list's commands; nothing goes to the harness.
        setAttachError(undefined);
        plusDraft.current = undefined;
        edit("", 0);
        sentAt.current = Date.now();
        setHelpOpenFor({ session: sessionId });
        return true;
      }
      if (owned.name === "import") {
        if (importSandboxed) {
          setAttachError(t("composer.cmuxImportSandbox"));
          return false;
        }
        if (!onImportFile) {
          setAttachError(t("composer.cmuxUnavailable"));
          return false;
        }
        importInput.current?.click();
      } else if (!onCmuxCommand) {
        if (!harnessTakesToo(owned)) {
          setAttachError(t("composer.cmuxUnavailable"));
          return false;
        }
        owned = undefined;
      } else {
        const accepted = sideFiles
          ? onCmuxCommand(owned, ownedArgs, placed.attachments, kept)
          : onCmuxCommand(owned, ownedArgs);
        // A passthrough command goes as a normal prompt, keeping its attachments.
        if (accepted === CMUX_PASS_THROUGH) owned = undefined;
        else if (typeof accepted === "string") {
          setAttachError(accepted);
          return false;
        }
        if (accepted === false) {
          setAttachError(t("composer.cmuxUnavailable"));
          return false;
        }
        if (accepted instanceof Promise) {
          // The draft as the command took it, minus the places of reads it cancels: their nodes leave the text later (inlineAttachments.tsx), which is no user edit.
          const dropped = idSet(pending);
          const asTaken = (value: string) => withoutInlineTokens(value, (id) => dropped.has(id));
          const written = asTaken(field.current?.value() ?? "");
          holdForAttachments.cancel();
          // Accepted commands consume staged files before their async work starts, so a pending read cannot leak into the next prompt.
          for (const item of pending) cancel(item.id);
          const went = idSet(attachments);
          const consume = () => {
            box.current?.sent(went);
            setAttachments((current) => current.filter((attachment) => !went.has(attachment.id)));
          };
          // `/side`'s files go with its prompt: a side chat that did not open leaves them here.
          if (!sideFiles) consume();
          setAttachError(undefined);
          plusDraft.current = undefined;
          markSending(true);
          accepted.then(
            () => {
              markSending(false);
              if (sideFiles) consume();
              if (asTaken(field.current?.value() ?? "") === written) edit("", 0);
              sentAt.current = Date.now();
            },
            (reason: unknown) => {
              markSending(false);
              // A command may refuse with its own sentence (`/cd` to a non-folder).
              setAttachError(reason instanceof CmuxCommandRefused ? reason.message : t("composer.cmuxUnavailable"));
            },
          );
          return true;
        }
      }
      // A passthrough command falls through to the normal send path below.
      if (owned) {
        // Accepted commands consume staged files, including reads pending when /import opened.
        holdForAttachments.cancel();
        for (const item of pending) cancel(item.id);
        // By id: a chip patched after it went (its original's path arriving) is still the one sent.
        const went = idSet(attachments);
        box.current?.sent(went);
        setAttachments((current) => current.filter((attachment) => !went.has(attachment.id)));
        setAttachError(undefined);
        plusDraft.current = undefined;
        edit("", 0);
        sentAt.current = Date.now();
        return true;
      }
    }
    // A harness's local command typed alone (`/mcp`, `/cost`: localCommands.ts) sends nothing to the model: it runs now in the GUI, never queued or steered. Not with staged files.
    const local =
      !command && !side && attachments.length === 0 && pending.length === 0
        ? localCommand(prompt, snapshot.summary?.harness)
        : undefined;
    if (local && (local.action.kind === "commands" || onLocalCommand?.(local))) {
      setAttachError(undefined);
      plusDraft.current = undefined;
      // `/help`: the `/` menu, every command with what it does.
      if (local.action.kind === "commands") edit("/", 1);
      else edit("", 0);
      sentAt.current = Date.now();
      return true;
    }
    // A file still attaching (path asked of the host, bytes streaming to the chat's machine) never holds the send: the prompt goes now with a stand-in and reaches the agent once the file is its chip (composer/sendBehind.ts;
    // Leo, 2026-11-17: "I can't even send a message while the thing loads").
    let wentAhead = false;
    if (pending.length > 0 && !isCommand && onBindSendAhead) {
      const gesture = kept ?? onBindSendAhead();
      const ahead = gesture ? goAhead() : undefined;
      // The gesture bound for this send stays its own, held or not.
      if (gesture) kept = gesture;
      if (ahead) {
        const went = idSet(ahead);
        placed = placeInline(typedText.trim(), [...attachments, ...ahead], {
          dropped: (id) => !went.has(id) && pending.some((chip) => chip.id === id),
        });
        prompt = placed.text;
        holdForAttachments.cancel();
        wentAhead = true;
      }
    }
    // A file still being read for the prompt (an image's preview): the prompt waits for its chip.
    if (!wentAhead && holdForAttachments((gesture) => resumeSend(() => submitNow.current(force, steer, gesture)), kept))
      return false;
    // Too large for one message until originals still uploading are saved: it waits.
    if (
      holdForOriginals(
        awaitsOriginals(prompt, placed.attachments, (id) => originalUploads.has(id), {}, undefined, needsOriginal),
        (gesture) => resumeSend(() => submitNow.current(force, steer, gesture)),
        kept,
      )
    )
      return false;
    if (command?.kind === "cliOnly") {
      setAttachError(t(command.key, { command: command.name }));
      return false;
    }
    // A file still being read for an annotation is not on its comment yet: this send waits for it, since the
    // annotation goes with this send and the file would land on one already gone.
    if (!isCommand && annotationFilesReading(sessionId) > 0 && sessionId) {
      void annotationReadsSettled(sessionId).then((settled) => {
        if (settled) resumeSend(() => submitNow.current(force, steer, kept));
        else setAttachError(t("annotation.readTimedOut"));
      });
      return false;
    }
    // Annotations go with a command's words never: they wait for the next prompt.
    const sentAnnotations = isCommand ? [] : annotationsNow();
    if (!prompt.trim() && placed.attachments.length === 0 && sentAnnotations.length === 0) {
      plusDraft.current = undefined;
      return false;
    }
    const fromSend = document.activeElement?.classList.contains("acpmux-send") ?? false;
    // The key that sent it is spent: the composer's writes after the send are not typing.
    // Don't flush the pending typed draft to acpmux right before sending and clearing it.
    notTyped();
    flushTyped(false);
    unsentDraft.current?.flush();
    // Each paste still as pasted goes as a pasted block, not typed words (composer/pasteMarks.ts); a slash command's text stays the command.
    const marked = isCommand ? placed : markPastes(placed, box.current?.pastes() ?? []);
    const sentDoneWhen = outcomeAskEnabled && !isCommand ? doneWhen : undefined;
    if (sentDoneWhen !== undefined) marked.text = withOutcomeAsk(marked.text, sentDoneWhen);
    // A browser pick's crop goes after the words as an image (designSelection.ts annotationShots).
    const sent = [...marked.attachments, ...annotationShots(sentAnnotations, sessionId)];
    // One message carries 31 MiB (acpmux): the annotations' files and the composer's together must fit, said
    // here with the draft kept, not refused by the host.
    if (sentAnnotations.length && filesTooLargeForMessage(sent)) {
      setAttachError(t("annotation.sendTooLarge"));
      return false;
    }
    // What the composer draws of the prompt as it goes becomes the sent message from the latest row (conversation/sendMorph.ts).
    noteSendOrigins(sent, composerBox.current);
    // Sent away from the transcript's latest row, it waterfalls over the composer and tucks behind it.
    const following = transcriptFollowing?.() ?? true;
    const tucks = sendTucks({
      following,
      ridesToLatest: shouldScrollToBottomAfterSend(scrollToBottomOnSend, following),
    });
    // Its copy is the prompt as sent: a later send clears a composer that may hold the next draft.
    const tuck = tucks ? tuckContent(composerBox.current, marked.text) : undefined;
    // `/customize …` and `/try …` go as the ask they stand for (customizeCommand.ts, appTryCommand.ts).
    const taken = onSend(
      withAnnotations(
        customizeMessage(marked.text) ?? appTryMessage(marked.text) ?? marked.text,
        sentAnnotations,
        sessionId,
      ),
      sent,
      steer,
      kept,
    );
    if (taken === false || taken instanceof Promise) keepSendOrigins();
    if (taken === false) return false;
    trackSentAnnotations(sessionId, sentAnnotations);
    const written = field.current?.value() ?? "";
    const clear = (rest = "") => {
      if (tuck) tuckSent(composerBox.current, tuck);
      const went = idSet(sent);
      box.current?.sent(went);
      setAttachments((current) => current.filter((attachment) => !went.has(attachment.id)));
      if (sentAnnotations.length && sessionId) clearAnnotations(sessionId, idSet(sentAnnotations));
      setAttachError(undefined);
      plusDraft.current = undefined;
      if (field.current && rest) field.current.type(rest);
      else edit(rest, rest.length);
      if (sentDoneWhen !== undefined && doneWhenRef.current === sentDoneWhen) setDoneWhen("");
      // The sent text is no draft any more: a read still on its way never brings it back.
      noteDraftSent(persistedSession.current);
      sentAt.current = Date.now();
      refocusSend.current = fromSend;
    };
    if (!(taken instanceof Promise)) {
      clear();
      return true;
    }
    // Sent ahead of its files: it already shows as sent, so the composer is free for the next message; a refusal fails its row, kept (direct.ts `sendAheadOfFiles`). Only one refused before the chat's client drew it comes back.
    if (wentAhead) {
      clear();
      taken.catch(() => {
        untrackSentAnnotations(sessionId, sentAnnotations);
        if (sentAnnotations.length && sessionId) restoreAnnotations(sessionId, sentAnnotations);
        if (!(field.current?.value() ?? "")) edit(written, written.length);
        setAttachError(t("composer.stillSending"));
      });
      return true;
    }
    // The prompt stays in the composer until the host takes it; a refusal keeps it.
    markSending(true);
    taken.then(
      () => {
        markSending(false);
        // What was typed while the host took the prompt stays.
        const now = field.current?.value() ?? written;
        clear(now === written ? "" : now.startsWith(written) ? now.slice(written.length).trimStart() : now);
      },
      () => {
        markSending(false);
        untrackSentAnnotations(sessionId, sentAnnotations);
        const note = t("composer.stillSending");
        setAttachError((current) => (current === note ? undefined : current));
      },
    );
    return true;
  };
  useInsertionEffect(() => {
    submitNow.current = send;
  });
  // Installed extensions' context chips (cmux.composer.chip/1, composer/extensionChipModel.ts): a click writes the chip's text at the caret.
  const extensionChips = useExtensionChips();
  const pickChip = (chip: ExtensionChip) => {
    if (composing.current) return;
    const { text, caret } = promptRef.current;
    const at = markdownOffset(text, caret);
    const next = withChipText(text, at, chip.insert);
    plusDraft.current = undefined;
    pendingCaret.current = caret + (next.caret - at);
    edit(next.text, caret + (next.caret - at));
    field.current?.focus();
  };
  /// + then Mention: an "@" at the caret, set off by a space, or "@path " for a file picked in Search files.
  const mention = (picked?: string) => {
    if (composing.current) return;
    const path = picked === undefined ? undefined : mentionPath(picked);
    const { text, caret } = promptRef.current;
    const at = markdownOffset(text, caret);
    const before = text.slice(0, at);
    // A path with a space is quoted, or the agent reads the mention only up to it. Markdown takes backslash escapes as its own, so a quote in a name is left as is.
    const mentioned = path && /\s/.test(path) ? `"${path}"` : path;
    // At the editor's own caret, on whatever line (one undo step).
    const typed = field.current?.textBeforeCaret();
    if (typed !== undefined && field.current) {
      const typedShown = (!typed || /\s$/.test(typed) ? "@" : " @") + (mentioned ? `${mentioned} ` : "");
      plusDraft.current = undefined;
      if (field.current.replaceBeforeCaret(0, typedShown, false)) {
        field.current.focus();
        return;
      }
    }
    const spaced = !before || /(\s|&#x20;|&#32;|&nbsp;)$/i.test(before);
    const shown = (spaced ? "@" : " @") + (mentioned ? `${mentioned} ` : "");
    // Escaped, the path reads as typed text (`__init__.py` is not bold); the caret counts what shows.
    const insert = shown.replace(/[\\`*_[\]~<]/g, "\\$&");
    plusDraft.current = undefined;
    pendingCaret.current = caret + shown.length;
    // Markdown hides trailing whitespace, so what follows an end-of-prompt caret is dropped.
    const after = text.slice(at).replace(/^\s+$/, "");
    edit(before + insert + after, caret + shown.length);
    field.current?.focus();
  };
  // + then Commands opens the agent's commands: the menu reads text before the caret, so "/" ahead of the draft opens it and a pick keeps the draft as arguments. A draft already starting a command keeps its "/" so a pick replaces it; anything else (a pasted path) is kept whole.
  const openCommands = () => {
    if (composing.current) return;
    const text = promptRef.current.text;
    const first = /^\/(\S*)/.exec(text)?.[1];
    const named = first !== undefined && (commands ?? []).some((command) => command.name.startsWith(first));
    const next = named ? text : text ? `/ ${text}` : "/";
    plusDraft.current = { written: next, original: text, shown: false };
    pendingCaret.current = 1;
    edit(next, 1);
    field.current?.focus();
  };
  const enterShell = (typed: string) => {
    setShell(true);
    setShellText(typed);
    shellCaret.current = typed.length;
  };
  /// Shows the prompt again (shell mode's end) and focuses it in the same task: it is `display: none` until the render ending shell mode commits, and an earlier focus left the keyboard on the page with no caret (Leo, 2026-11-22: "we can't have that"). Only from an event handler, never a render.
  const showPrompt = () => {
    flushSync(() => {
      setShell(false);
      setShellText("");
    });
    field.current?.focus();
  };
  /// Leaves shell mode; typed text moves to the prompt, never lost.
  const exitShell = () => {
    const typed = shellText;
    showPrompt();
    if (typed) field.current?.writeText(typed, typed.length, typed.length);
  };
  const runShell = () => {
    const command = shellText.trim();
    if (!command || !onShell) return;
    const run = onShell(command);
    if (!run) return;
    setAttachments((current) => cappedShellChips([...current, shellAttachment(run)]));
    showPrompt();
  };
  const interrupt = (event: KeyboardEvent | React.KeyboardEvent) => {
    if (event.key !== "c" || !event.ctrlKey || event.metaKey || event.altKey || event.shiftKey) return false;
    if (!onShellInterrupt?.()) return false;
    event.preventDefault();
    return true;
  };
  const shellKeyDown = (event: React.KeyboardEvent<HTMLTextAreaElement>) => {
    if (event.nativeEvent.isComposing || event.keyCode === 229) return;
    if (interrupt(event)) return;
    const plain = !event.shiftKey && !event.altKey && !event.metaKey && !event.ctrlKey;
    if (event.key === "Enter" && plain) {
      event.preventDefault();
      runShell();
    } else if (event.key === "Escape") {
      event.preventDefault();
      event.stopPropagation();
      exitShell();
    } else if (
      event.key === "Backspace" &&
      shellText === "" &&
      event.currentTarget.selectionStart === 0 &&
      event.currentTarget.selectionEnd === 0
    ) {
      event.preventDefault();
      exitShell();
    }
  };
  const stopTurn = useCallback(() => {
    if (Date.now() - sentAt.current > STOP_GUARD_MS) {
      refocusField.current = document.activeElement === sendButton.current;
      onStop();
    }
  }, [onStop]);
  // The native command palette and keyboard route Stop Agent Turn through this callback. Ignore a stale action after the turn ended during a session switch.
  const actionSessionId = snapshot.sessionId;
  const actionWorking = snapshot.isWorking;
  useEffect(() => {
    const stopFromAction = (event: Event) => {
      const detail =
        event instanceof CustomEvent && event.detail && typeof event.detail === "object" ? event.detail : undefined;
      const requestedSessionId =
        detail && "sessionId" in detail && typeof detail.sessionId === "string" ? detail.sessionId : undefined;
      stopTurnFromAction(
        { sessionId: actionSessionId, isWorking: actionWorking },
        requestedSessionId,
        actionSessionId,
        stopTurn,
      );
    };
    window.addEventListener("cmux-acpmux-stopTurn", stopFromAction);
    return () => window.removeEventListener("cmux-acpmux-stopTurn", stopFromAction);
  }, [actionSessionId, actionWorking, stopTurn]);

  // Stop was sent and the turn has not ended: Stop turns and says so.
  const stopping = !shell && snapshot.isWorking && snapshot.stopping === true;
  // A prompt held while the chat's agent starts (harnessSwitch.ts) reads as a running turn: Stop shows from the send, takes held prompts back to the composer (the transcript draws no Cancel for them, Leo 2026-11-01), then stops the turn once it runs.
  const holding =
    !snapshot.isWorking &&
    snapshot.switching?.phase === "starting" &&
    snapshot.rows.some((row) => row.queued !== undefined);
  // A turn ending with a queued prompt acpmux runs next keeps Stop until that turn starts, so the slot never flickers (composer/turnHandover.ts).
  const handingOver = useTurnHandover(
    snapshot.isWorking,
    turnQueue ?? snapshot.queue,
    snapshot.summary?.queuePaused === true,
  );
  // Stop shows for the whole turn, typed prompt or not; Esc stops only from an empty prompt.
  const running = !shell && (snapshot.isWorking || holding || handingOver);
  // Whether the slot draws Stop: `running` with hysteresis (composer/turnPresence.ts, the Rust model's copy). A turn shorter than the dwell draws none, an end keeps it a moment, and no frame shows or hides it for less than the hold.
  // Only drawing reads it; Esc, resume and labels read `running`. SendSlot owns it, so timer wakes draw the slot alone and a turn's start and end draw the composer once each (#51225).
  const hasDraft = Boolean(!facts.empty || attachments.length || pending.length || annotationDraft.annotations.length);
  useEffect(() => onFilled?.(hasDraft), [hasDraft, onFilled]);
  // Queued prompts a Return already steered (`steerQueuedOnReturn`), so the next Return steers the one after them
  // instead of the same one again before acpmux's queue update arrives. Forgets the ones that left the queue, and
  // every one when the chat changes.
  const steeredOnReturn = useRef(new Set<string>());
  const steerChat = snapshot.summary?.sessionId || sessionId;
  useEffect(() => {
    const queued = new Set(snapshot.queue.map((entry) => entry.id));
    for (const id of steeredOnReturn.current) if (!queued.has(id)) steeredOnReturn.current.delete(id);
  }, [snapshot.queue]);
  useEffect(() => () => steeredOnReturn.current.clear(), [steerChat]);
  // Esc stops the turn on a double press (escapeStop.ts). The Quick Composer's page-level Esc hides its panel, so only the pane counts an Esc reaching the page.
  const escapeStop = useEscapeStop({
    stoppable: running && !stopping,
    session: sessionId,
    pageEscape: !onOpenInWindow,
    onStop: stopTurn,
  });
  // While a turn runs, what is sent waits behind it, so the empty prompt says so.
  const queues = !shell && snapshot.isWorking && remote.canSend && !blockSend && !blocked?.reason;
  // An agent that steers takes Return into the running turn at its current step's end; ⌘Return queues for after the turn (Claude's keys, Leo 2026-10-20). Attachments go along, so staged files alone can steer. An agent that cannot steer queues on both keys.
  // The agent's own slash commands always queue (cliOnlyCommands.ts): they run as their own turn, never a steer.
  const steeringUnknown = !snapshot.summary;
  const steers =
    queues &&
    (snapshot.summary?.steering === true || steeringUnknown) &&
    !commandWaitsForTurn(facts.command ?? "", snapshot.summary?.harness, commands);
  // Annotations alone are a prompt too (annotations/annotationModel.ts): they steer as words do.
  const returnSteers = steers && (!facts.empty || attachments.length > 0 || annotationDraft.annotations.length > 0);
  // Queueing off (ChatGPT's and Codex's "Turn off queueing", queueing.ts): ⌘Return and Send steer too. An agent that cannot steer still runs it after the turn.
  const steersAlways = steers && !queueing;
  // Before the pane hears a turn runs (another agent's message, a trigger or automatic retry), a send still goes as a steer to an agent that steers: acpmux steers into a running turn or starts one, so Return never waits behind an unseen turn (Leo, 2026-11-05: "hey what the is my thing auto queuing rn?").
  // While a new chat is still starting (`!snapshot.summary`), `summary.steering` has not arrived yet:
  // in steer mode (or with queueing off), Return keeps steer intent so a rapid follow-up steers once
  // the chat starts instead of sitting in the queue behind a later steer.
  const steersUnseen =
    !shell &&
    !snapshot.isWorking &&
    (snapshot.summary?.steering === true || (steeringUnknown && steersBeforeSummary(followUpMode, queueing))) &&
    !commandWaitsForTurn(facts.command ?? "", snapshot.summary?.harness, commands);
  const queuedAhead = running && !snapshot.summary?.queuePaused && ownQueue(turnQueue ?? snapshot.queue).length > 0;
  const followUp = { returnSteers, steersAlways, steersUnseen, queuedAhead };
  // The annotation editor's ⌘Return sends one annotation alone, as its own turn, and leaves the
  // draft as it is; closing the editor puts focus back in the prompt (annotations/AnnotationLayer.tsx).
  const annotationSend = useRef<(annotations: readonly ResponseAnnotation[], taken: () => void) => boolean>(
    () => false,
  );
  useInsertionEffect(() => {
    annotationSend.current = (annotations, onTaken) => {
      if (!remote.canSend || sending.current) return false;
      const taken = onSend(
        withAnnotations("", annotations, sessionId),
        annotationShots(annotations, sessionId),
        followUpSteers("return", followUpMode, {
          ...followUp,
          returnSteers: steers && (annotations.length > 0 || returnSteers),
        }),
      );
      if (taken === false) return false;
      trackSentAnnotations(sessionId, annotations);
      // A host that may still refuse it (a View Only chat's takeover): the annotation stays until it took it.
      if (taken instanceof Promise) taken.then(onTaken, () => untrackSentAnnotations(sessionId, annotations));
      else onTaken();
      return true;
    };
  });
  useEffect(
    () =>
      setAnnotationComposer(sessionId, {
        send: (annotations, taken) => annotationSend.current(annotations, taken),
        focusPrompt: () => focusRoute(field.current, "person", "annotation editor closed: back to the prompt"),
        takesImages: () => allowImages,
        ...(localPaths ? { localPaths } : {}),
        ...(upload ? { upload: (files: File[]) => upload(files) } : {}),
      }),
    [sessionId, allowImages, localPaths, upload],
  );
  const returnHolds = returnQueues(followUpMode, followUp);
  // Mid-turn an agent that steers keeps Claude desktop's "Type / for commands" (Leo 2026-11-03: "well the enter/cmd enter used to be claude code's placeholder... now they have this"); the Send tooltip names ↵ steer and ⌘↵ queue. In the Quick Composer ⌘Return opens the window, so it says Return steers; an agent that cannot steer says it queues.
  // While the double press is armed it says to press Esc again; once Stop is sent, that the turn is stopping.
  const placeholderKey = stopping
    ? COMPOSER_LABELS.stopping
    : escapeStop.armed
      ? COMPOSER_LABELS.escapeAgainToStop
      : !queues
        ? COMPOSER_LABELS.placeholder
        : !steers
          ? COMPOSER_LABELS.placeholderQueued
          : onOpenInWindow || steersAlways
            ? COMPOSER_LABELS.placeholderSteerQuick
            : COMPOSER_LABELS.placeholder;
  // A side session's idle prompt reads "Reply in this session…" (`placeholder` prop); mid-turn and Esc hints win, as they say what a key does now. Otherwise `agentPane.composerPlaceholder` (empty by default) replaces cmux's idle text.
  const idlePlaceholder = placeholder || composerPlaceholder;
  const placeholderText =
    idlePlaceholder && placeholderKey === COMPOSER_LABELS.placeholder ? idlePlaceholder : t(placeholderKey);
  // An idle new chat suggests the open PR another chat in this checkout made, Tab to take it (promptSuggestion.ts; Leo 2026-10-18). It never sends: Tab writes, Return sends.
  const cwd = snapshot.summary?.cwd;
  const branch = snapshot.summary?.branch;
  // The chat folder's own PR, which the App reads with gh for the header chip: no session summary reports a PR yet, so this is the live source.
  const headerPullRequest = useHeaderState().pullRequest;
  const headerHere = headerCwd === undefined || folder(headerCwd) === folder(cwd);
  const livePullRequest = useMemo<LivePullRequest | undefined>(
    () =>
      headerPullRequest && headerHere
        ? {
            number: headerPullRequest.number,
            title: headerPullRequest.title,
            state: headerPullRequest.state,
            checks: headerPullRequest.checks.state,
          }
        : undefined,
    [headerPullRequest, headerHere],
  );
  // A new chat before its first send (locationRow.ts) gets the location strip and suggested prompt; an existing chat opening or loading rows has neither.
  const locationVisible = showsLocationRow(snapshot, chatKnown);
  const suggestion = useMemo<PromptSuggestion | undefined>(
    () =>
      locationVisible &&
      !shell &&
      !snapshot.isWorking &&
      snapshot.rows.length === 0 &&
      remote.canSend &&
      !blockSend &&
      !blocked?.reason
        ? promptSuggestion(
            snapshot.sessions,
            { sessionId: snapshot.sessionId, cwd, branch },
            Date.now(),
            livePullRequest,
          )
        : undefined,
    [
      locationVisible,
      shell,
      snapshot.isWorking,
      snapshot.rows.length,
      remote.canSend,
      blockSend,
      blocked,
      snapshot.sessions,
      snapshot.sessionId,
      cwd,
      branch,
      livePullRequest,
    ],
  );
  // The agent's guess at the next prompt after a turn (Claude Code's prompt suggestions, acpmux's `prompt_suggestion`; Leo 2026-11-03: "suggested prompts that you can right arrow/tab to do stuff with"). The snapshot carries one only between turns; typing or arriving over a draft spends it (`agentSuggestionSpent`); the empty field shows it as ghost text.
  const agentSuggestion =
    !suggestion &&
    !shell &&
    snapshot.promptSuggestion &&
    !snapshot.isWorking &&
    remote.canSend &&
    !blockSend &&
    !blocked?.reason
      ? snapshot.promptSuggestion
      : undefined;
  const agentSuggestionKey = agentSuggestion && `${snapshot.sessionId ?? ""}|agent|${agentSuggestion.seq}`;
  const draftShown = !facts.blank || attachments.length > 0;
  // Typing (or an existing draft) spends the suggestion; emptying the field does not bring it back. Set during render so the hiding keystroke never lets Tab take it.
  const [agentSuggestionSpent, setAgentSuggestionSpent] = useState<string | undefined>();
  if (agentSuggestionKey && draftShown && agentSuggestionSpent !== agentSuggestionKey)
    setAgentSuggestionSpent(agentSuggestionKey);
  const suggestionKey = suggestion ? `${snapshot.sessionId ?? ""}|${cwd}|${suggestion.number}` : agentSuggestionKey;
  // Exactly empty, as the field draws its placeholder: a typed space hides the suggestion, so Tab must not take it.
  const suggestionOpen =
    !dictating && suggestionKey !== suggestionDismissed && suggestionKey !== agentSuggestionSpent && !draftShown;
  const suggested =
    suggestion && suggestionOpen
      ? t(
          suggestion.kind === "failing"
            ? COMPOSER_LABELS.suggestFailing
            : suggestion.kind === "draft"
              ? COMPOSER_LABELS.suggestDraft
              : COMPOSER_LABELS.suggestOpen,
          { number: String(suggestion.number), title: suggestion.title },
        )
      : agentSuggestion && suggestionOpen
        ? agentSuggestion.text
        : undefined;
  const agentSuggested = suggested !== undefined && !suggestion;
  const suggestionLook = experimentArm(promptSuggestionLook);
  // Cloud start out (`cloudStarting`): the prompt says typed text waits for the Cloud chat
  // (cloudStartComposer.experiment.ts). Looks stay inside field and Send, so nothing moves at start end.
  const startLook = experimentArm(cloudStartComposerLook);
  // Look climbs (composerClimbs.css): attribute only off the shipped arm.
  const climbArm = (arm: string) => (arm === "shipped" ? undefined : arm);
  const shellLook = climbArm(experimentArm(composerShellLook));
  const controlsLook = climbArm(experimentArm(composerFooterControls));
  const emptyHeight = climbArm(experimentArm(composerEmptyHeight));
  // A start that queues Return (`onCloudStartQueue`) holds nothing: reads as any chat's composer.
  const startQueues = cloudStarting && onCloudStartQueue !== undefined;
  const startingPlaceholder =
    !cloudStarting || startQueues || startLook === "dimmed"
      ? undefined
      : t(startLook === "status" ? "composer.cloudStartingStatus" : "composer.cloudStartingPlaceholder");
  const startHoldsSend = cloudStarting && !shell && !startQueues;
  // Dock edge lifts for the chat prompt only, not the shell; the form's mark waits for its ref on first commit.
  useLayoutEffect(() => {
    focusEdge.current = onFocusEdge;
    shellOn.current = shell;
    form.current?.toggleAttribute("data-focused", boxFocused.current);
    onFocusEdge?.(boxFocused.current && !shell);
  }, [shell, onFocusEdge]);
  // Focus leaving closes the menu and undoes what + wrote.
  const blur = (event: React.FocusEvent<HTMLFormElement>) => {
    if (event.currentTarget.contains(event.relatedTarget as Node | null)) return;
    flushTyped();
    unsentDraft.current?.flush();
    const unrendered = plusDraft.current?.shown === false;
    const original = unwrapped();
    plusDraft.current = undefined;
    if (unrendered) return;
    if (original !== promptRef.current.text) edit(original, original.length);
    // A `/word` with no list yet is dismissed too: a list that arrives later opens no menu over a field out of focus.
    else if (typedSlash) promptRef.current.dismiss("slash");
    else if (mentionAt) promptRef.current.dismiss("mention");
  };
  // Prompt context menu, as a text field's (POLISH.md): edit items, Select All, table edits when inside a table, Attach Files…, Insert Mention. Cut/Copy need a selection, Undo/Redo a history, read on open.
  const [fieldSelected, setFieldSelected] = useState(false);
  const [fieldHistory, setFieldHistory] = useState({ undo: false, redo: false });
  const [fieldTable, setFieldTable] = useState<TableEditCapabilities | null>(null);
  const noteSelection = (opening?: ContextMenuOpening) => {
    const shellInput = shellField.current;
    if (shell && shellInput) {
      setFieldTable(null);
      setFieldSelected(shellInput.selectionStart !== shellInput.selectionEnd);
      // A plain text area's history is unreadable by the page: both stay offered.
      setFieldHistory({ undo: true, redo: true });
      return;
    }
    const table = field.current?.tableCapabilities(opening) ?? null;
    setFieldTable(table);
    const selection = window.getSelection();
    const element = field.current?.element();
    setFieldSelected(Boolean(selection && !selection.isCollapsed && element?.contains(selection.anchorNode)));
    setFieldHistory(field.current?.history() ?? { undo: false, redo: false });
  };
  const runField = (command: "undo" | "redo" | "selectAll") => {
    const shellInput = shellField.current;
    if (shell && shellInput) {
      shellInput.focus();
      if (command === "selectAll") shellInput.select();
      else document.execCommand(command);
      return;
    }
    field.current?.focus();
    field.current?.[command]();
  };
  /// Focuses the visible prompt: the shell line in shell mode (Markdown field hidden).
  const focusPrompt = () => (shell ? shellField.current : field.current)?.focus();
  const runTable = (action: TableAction) => {
    focusPrompt();
    field.current?.runTableAction(action);
  };
  const runEdit = (command: ComposerEditCommand) => {
    focusPrompt();
    if (command === "pasteAsPlainText") box.current?.plainPaste();
    onEdit?.(command);
  };
  const tableMenu: ContextMenuItem[] =
    !shell && fieldTable?.inTable
      ? [
          ...(fieldTable.canAddRowAbove
            ? [
                {
                  id: "tableAddRowAbove",
                  label: t(COMPOSER_LABELS.tableAddRowAbove),
                  separatorBefore: true,
                  onSelect: () => runTable("addRowBefore"),
                },
              ]
            : []),
          {
            id: "tableAddRowBelow",
            label: t(COMPOSER_LABELS.tableAddRowBelow),
            separatorBefore: !fieldTable.canAddRowAbove,
            onSelect: () => runTable("addRowAfter"),
          },
          {
            id: "tableAddColumnLeft",
            label: t(COMPOSER_LABELS.tableAddColumnLeft),
            onSelect: () => runTable("addColumnBefore"),
          },
          {
            id: "tableAddColumnRight",
            label: t(COMPOSER_LABELS.tableAddColumnRight),
            onSelect: () => runTable("addColumnAfter"),
          },
          ...(fieldTable.canDeleteRow
            ? [
                {
                  id: "tableDeleteRow",
                  label: t(COMPOSER_LABELS.tableDeleteRow),
                  onSelect: () => runTable("deleteRow"),
                },
              ]
            : []),
          ...(fieldTable.canDeleteColumn
            ? [
                {
                  id: "tableDeleteColumn",
                  label: t(COMPOSER_LABELS.tableDeleteColumn),
                  onSelect: () => runTable("deleteColumn"),
                },
              ]
            : []),
          {
            id: "tableDeleteTable",
            label: t(COMPOSER_LABELS.tableDeleteTable),
            destructive: true,
            onSelect: () => runTable("deleteTable"),
          },
        ]
      : [];
  const fieldMenu: ContextMenuItem[] = [
    {
      id: "undo",
      label: t(COMPOSER_LABELS.undo),
      disabled: !fieldHistory.undo,
      onSelect: () => runField("undo"),
    },
    {
      id: "redo",
      label: t(COMPOSER_LABELS.redo),
      disabled: !fieldHistory.redo,
      onSelect: () => runField("redo"),
    },
    {
      id: "cut",
      label: t(COMPOSER_LABELS.cut),
      separatorBefore: true,
      disabled: !onEdit || !fieldSelected,
      onSelect: () => runEdit("cut"),
    },
    {
      id: "copy",
      label: t(COMPOSER_LABELS.copy),
      disabled: !onEdit || !fieldSelected,
      onSelect: () => runEdit("copy"),
    },
    {
      id: "paste",
      label: t(COMPOSER_LABELS.paste),
      disabled: !onEdit,
      onSelect: () => runEdit("paste"),
    },
    {
      id: "pasteAsPlainText",
      label: t(COMPOSER_LABELS.pasteAsPlainText),
      disabled: !onEdit,
      onSelect: () => runEdit("pasteAsPlainText"),
    },
    { id: "selectAll", label: t(COMPOSER_LABELS.selectAll), onSelect: () => runField("selectAll") },
    ...tableMenu,
    {
      id: "attach",
      label: t(COMPOSER_LABELS.attachFiles),
      separatorBefore: true,
      onSelect: () => chooser.current?.click(),
    },
    {
      id: "mention",
      label: t(COMPOSER_LABELS.insertMention),
      disabled: shell,
      onSelect: () => mention(),
    },
    {
      id: "scrollToBottomOnSend",
      label: t(COMPOSER_LABELS.scrollToBottomOnSend),
      checked: scrollToBottomOnSend,
      separatorBefore: true,
      onSelect: () => setScrollToBottomOnSend(!scrollToBottomOnSend),
    },
    ...(!shell && queueing && snapshot.summary?.steering !== false
      ? [
          {
            id: "queueFollowUpsOnReturn",
            label: t(COMPOSER_LABELS.queueFollowUpsOnReturn),
            checked: followUpMode === "queue",
            onSelect: () => setFollowUpMode(followUpMode === "queue" ? "steer" : "queue"),
          },
        ]
      : []),
  ];

  // Location strip: folder and computer chips over the card (hq#1957, composerLocation.css). Visible only on a new chat before its first send (locationRow.ts).
  // Keep a non-painting slot while the first prompt changes the transcript: the composer is bottom-anchored, so dropping it in the same render shifts every control by the strip's height (cx-ncc.58). Hidden when a queue is present, whose height becomes the top strip.
  const locationKey = snapshot.sessionId ?? snapshot.summary?.sessionId;
  // A gallery or reopened pane can render an unselected snapshot before its session arrives.
  // A slot counts only after the visible strip was seen for a known session, so it never reserves space for another started chat.
  const keepLocationSlot = useStripSlot({
    visible: locationVisible,
    session: locationKey,
    queued: ownQueue(snapshot.queue).length > 0,
    stackAbove,
    // The relaunch copy drew the slot: the live composer keeps it, so the swap moves nothing.
    readRestored: () => restoredStripSlot(locationKey),
  });
  // Page's route to its acpmux; ComposerContext keys lists on that name, not this object.
  const route = chatPlace(snapshot);
  const context = locationVisible ? (
    <ComposerContext
      projectChoices={projectChoices}
      machineFolders={machineFolders}
      onBrowseProject={onBrowseProject}
      {...(extraFolders ? { extraFolders } : {})}
      onNewWorktree={onNewWorktree}
      {...(onGitHubHere ? { onGitHubHere } : {})}
      onCloneRepository={onCloneRepository}
      onNoProject={onNoProject}
      onCloudFolderWaiting={onCloudFolderWaiting}
      onNewProject={onNewProject}
      noProject={noProject}
      sourceRepository={sourceRepository}
      cloningRepository={cloningRepository}
      {...(pendingRepository ? { pendingRepository } : {})}
      onBrowseFolder={onBrowseFolder}
      onConnect={onConnect}
      {...(onOffload ? { onOffload } : {})}
      {...(offloads ? { offloads } : {})}
      {...(offloadReasons ? { offloadReasons } : {})}
      summary={snapshot.summary}
      sessions={snapshot.sessions}
      peers={snapshot.peers}
      {...(snapshot.peerKinds ? { peerKinds: snapshot.peerKinds } : {})}
      {...(snapshot.peerConnected ? { peerConnected: snapshot.peerConnected } : {})}
      {...(snapshot.peerStates ? { peerStates: snapshot.peerStates } : {})}
      {...(snapshot.peerResources ? { peerResources: snapshot.peerResources } : {})}
      {...(snapshot.peerGroups ? { peerGroups: snapshot.peerGroups } : {})}
      {...(snapshot.peerLinks ? { peerLinks: snapshot.peerLinks } : {})}
      {...(onRefreshMachines ? { onRefreshMachines } : {})}
      {...(runMode ? { runMode } : {})}
      cloudV2={cloudV2On(snapshot.catalog)}
      environments={environments}
      {...(onComputer ? { onComputer } : {})}
      {...(onCloudMachinePicked ? { onCloudMachinePicked } : {})}
      onProject={
        onProject &&
        ((cwd, peer) => {
          onProject(cwd, peer);
          field.current?.focus();
        })
      }
      localName={localName}
      route={route}
      onNewChat={onNewChat}
      closeOnTrustAsk={closeOnTrustAsk}
      cloudStartOut={cloudStarting}
      branchBelow
    />
  ) : keepLocationSlot ? (
    <div className="acpmux-composer-strip-placeholder" aria-hidden="true" />
  ) : null;
  // Stop, while a turn runs and the prompt is empty, in the one send slot (sendControl). Once sent it turns until the turn ends so a press (or Esc) visibly takes (Leo 2026-10-21:
  // "IDK IF IM ACTUALLY STOPPING YOU"); pressing again re-sends Stop.
  const stopLabel = t(
    stopping ? COMPOSER_LABELS.stopping : escapeStop.armed ? COMPOSER_LABELS.escapeAgainToStop : COMPOSER_LABELS.stop,
  );
  // What the send slot drew last, so Send/Stop morph only on a real change, not first draw or chat switch (composer/SendSlotGlyph.tsx). Quick Composer can show both, so it draws at once.
  const morphMemory = onOpenInWindow ? undefined : slotMemory;
  const stopButtonFor = (stopPresence: StopPresence) =>
    !shell && stopPresence.shown ? (
      <button
        key="stop"
        ref={sendButton}
        type="button"
        className="acpmux-send acpmux-cancel"
        data-escape-armed={escapeStop.armed && !stopping ? "" : undefined}
        data-stopping={stopping ? "" : undefined}
        // A turn's end keeps Stop briefly (turnPresence.ts): dimmed, pulsing if a turn restarts.
        data-stop-lingering={stopPresence.lingering ? "" : undefined}
        aria-label={stopLabel}
        // tooltip-allow: names the icon-only Stop; says press Esc again once armed, stopping once sent.
        title={stopLabel}
        // Lingering: nothing to stop; a new turn makes it live again.
        onClick={running ? stopTurn : undefined}
      >
        {/* The first Esc of the double press keeps the glyph; its color and name say Esc again stops. */}
        <SendSlotGlyph
          glyph={stopping ? "stopping" : "stop"}
          state={stopping ? "stopping" : "stop"}
          memory={morphMemory}
          scope={sessionId}
        />
        <StopPulse pulses={stopPresence.pulses} />
      </button>
    ) : null;
  // Attachment-only drafts still get Send, never Stop alone. While dictating the slot is Send, draft or not (as Claude and ChatGPT): it ends the session and sends.
  const listening = !shell && dictation !== undefined && isActive(dictation.state);
  const canResume = canResumeFromComposer(snapshot, {
    offered: onResume !== undefined,
    blank: facts.blank,
    attachments: attachments.length,
    pending: pending.length,
    shell,
    running,
    readOnly,
    blocked: Boolean(
      authBlock || authBlocked || blockSend || blocked?.reason || startHoldsSend || switching || sendingShown,
    ),
    dictating: dictating || listening,
  });
  const resuming = resumePending !== undefined && resumePending.sessionId === sessionId;
  const runResume = useCallback(
    (eligible: boolean): boolean => {
      if (!eligible || !onResume || (resumeInFlight.current && resumeInFlight.current.sessionId === sessionId))
        return false;
      const attempt = { sessionId };
      sentAt.current = Date.now();
      resumeInFlight.current = attempt;
      setResumePending(attempt);
      const stillHere = () => resumeInFlight.current === attempt && swapState.current.sessionId === attempt.sessionId;
      void resumeOrFail(onResume, () => {
        if (stillHere()) setAttachError(t("notice.resumeFailed"));
      }).finally(() => {
        if (resumeInFlight.current === attempt) {
          resumeInFlight.current = undefined;
          setResumePending(undefined);
        }
      });
      return true;
    },
    [onResume, sessionId, setAttachError, t],
  );
  // Send's menu (composer/SendMenu.tsx): other ways to send, each only where it differs from Send.
  // Queue for later is ⌘Return's queue while Return steers; Steer now is ⌘Return's steer while Return queues.
  const sendChoices = shell
    ? []
    : sendMenuChoices({
        // Send refused for now (trust, sign-in, held send): no other way goes either.
        draft: hasDraft && !(authBlock || authBlocked || blockSend || blocked?.reason || startHoldsSend),
        sendSteers: returnSteers && !steersAlways && !returnHolds && !onOpenInWindow,
        sendQueues: returnHolds && !steersAlways && commandReturnSteers(followUpMode, followUp) && !onOpenInWindow,
        side: Boolean(sendsToSide) && remote.canSend && !onOpenInWindow,
      });
  const sendFollowUpToggle =
    !shell && !onOpenInWindow && snapshot.isWorking && queueing && snapshot.summary?.steering !== false
      ? {
          checked: followUpMode === "queue",
          onToggle: () => setFollowUpMode(followUpMode === "queue" ? "steer" : "queue"),
        }
      : undefined;
  const chooseSend = (choice: SendChoice) => {
    if (choice === "side") send(false, false, undefined, "side");
    else if (choice === "steer") send(false, followUpSteers("menuSteer", followUpMode, followUp));
    // Queue for later is ⌘Return in steer mode; Steer now is ⌘Return in queue mode; Send is the button's own send.
    else send(false, followUpSteers(choice === "queue" ? "menuQueue" : "return", followUpMode, followUp));
  };
  // Declared after every value they read: the React Compiler refuses a closure that reads one declared
  // below it.
  /// Sends the draft; false when there was nothing to send or the host refused it.
  const submit = (event: { preventDefault(): void }): boolean => {
    event.preventDefault();
    if (canResume) return runResume(canResume);
    // Send does what Return does: mid-turn steers an agent that steers, else queues (also when Follow-Up Messages is Queue).
    return send(false, followUpSteers("return", followUpMode, followUp));
  };
  // Enter sends unless it picks a command (slashCommands.ts returnPicks): with the list shown it takes the highlighted row, unless the typed word is that row's full name with no arguments (Return runs it) or a `$word` the arrows did not choose. Esc closes the list.
  const returnSends = () => !open || !returnPicks(matches[selected], query ?? "", arrowed, typedSlash?.mark);
  // A queued prompt that is one of the agent's own commands (its name in the chat's command list).
  const agentCommand = (prompt: string) => {
    const name = /^\/(\S+)/.exec(prompt.trim())?.[1]?.toLowerCase();
    return name !== undefined && (commands ?? []).some((command) => command.name.toLowerCase() === name);
  };
  // Return on an empty prompt mid-turn steers the person's first queued prompt into the turn, as the Claude app does
  // (https://github.com/manaflow-ai/cmux/issues/34765): the queued row's Steer, from the keyboard. Only for an agent
  // that steers (Return never stops a turn) and with Follow-Up Messages on Steer (on Queue, Return holds for the
  // turn's end), with nothing typed, staged or still being read, and not while dictating (that Return ends the
  // dictation and sends its words). It takes the first of the person's rows not already steering, never a later one
  // past it: one held for the folder's trust or a waking machine, one to retry, and one of the agent's own commands
  // (`/compact`, which acpmux runs by stopping the turn: hub/queue_edit.rs) are left to their own buttons. A row the
  // pane still holds steers through the pane's own path (PaneComposer `startingSends.steer`).
  const queuedToSteer = () => {
    // The same rule as a typed Return's (followUpMode.ts), asked as if Return steered a draft.
    if (
      !steers ||
      returnQueues(followUpMode, { ...followUp, returnSteers: true }) ||
      !onQueueChange ||
      hasDraft ||
      (dictation && isActive(dictation.state))
    )
      return;
    const first = ownQueue(snapshot.queue).find(
      (entry) => !entry.author && !entry.next && !steeredOnReturn.current.has(entry.id),
    );
    if (!first || first.held || first.retry || agentCommand(first.prompt)) return;
    return first;
  };
  const steerQueuedOnReturn = (event: { preventDefault(): void; repeat?: boolean }) => {
    const entry = queuedToSteer();
    if (!entry || !onQueueChange) return false;
    event.preventDefault();
    if (event.repeat) return true;
    const id = entry.id;
    steeredOnReturn.current.add(id);
    void onQueueChange(id, { op: "send_now" })
      .then(
        (ok) => ok,
        () => false,
      )
      .then((ok) => {
        // Refused or gone: a later Return may try it again.
        if (!ok) steeredOnReturn.current.delete(id);
      });
    return true;
  };
  const sendOnReturn = (event: { preventDefault(): void }) => {
    if (!returnSteers || returnHolds) return submit(event);
    event.preventDefault();
    return send(false, true);
  };
  // A Return passed on by an input method or Dictation (keyCode 229) reaches no key handler and the browser inserts a paragraph (Leo's dictated prompt, d5829ff). Return never adds a line here (Shift-Return does): it sends or picks the menu command.
  const returnInput = (repeat = false) => {
    if (shell) return;
    if (mentionAt) return mentions[mentionSelected] ? pickMention(mentions[mentionSelected]) : undefined;
    if (emoji.pickSelected()) return;
    // An empty prompt's Return steers a queued prompt here too (steerQueuedOnReturn): an input method's Return is a Return.
    if (!open && !onOpenInWindow && steerQueuedOnReturn({ preventDefault() {}, repeat })) return;
    if (returnSends()) return void sendOnReturn({ preventDefault() {} });
    if (matches.length > 0) pick(matches[selected].command);
  };
  const keyDown = (event: KeyboardEvent) => {
    const text = promptRef.current.text;
    // While an input method composes, every key is its, not only Enter.
    if (event.isComposing || event.keyCode === 229) return;
    // Vim keys (opt-in): normal mode takes plain keys, Esc in insert leaves it. An open menu keeps Esc; the shell line is its own field.
    if (vimKeys && !shell && !listShown && field.current) {
      const { value, selectionEnd } = field.current.text();
      const result = handleVimKey(vimState.current, event, value, selectionEnd);
      vimState.current = result.state;
      if (result.state.mode !== vimMode) setVimMode(result.state.mode);
      if (result.handled) {
        event.preventDefault();
        event.stopPropagation();
        if (result.undo) field.current.undo();
        else if (result.caret !== undefined) field.current.writeText(result.value ?? value, result.caret, result.caret);
        return;
      }
    }
    if (interrupt(event)) return;
    const plain = !event.shiftKey && !event.altKey && !event.metaKey && !event.ctrlKey;
    // ⌃S stashes the draft; on an empty prompt it restores the newest stash.
    if (isStashKey(event) && !shell) {
      event.preventDefault();
      toggleStash();
      return;
    }
    // Tab takes the suggested prompt into the field; next Tab moves focus. Esc dismisses it for this chat (and still does its usual job). Neither sends.
    // The agent's suggestion also takes Right-arrow, as Claude Code does: the field is empty, so the caret is at its end.
    if (suggested && plain && (event.key === "Tab" || (agentSuggestion && event.key === "ArrowRight"))) {
      event.preventDefault();
      if (agentSuggested) onSuggestionTaken?.();
      if (field.current) field.current.type(suggested);
      else {
        writeText(suggested, suggested.length);
      }
      return;
    }
    if (suggested && plain && event.key === "Escape") setSuggestionDismissed(suggestionKey);
    // During a turn ⌘Return queues the prompt, Return steers; Follow-Up Messages = Queue swaps them. Nothing sent from the composer stops the turn: only Stop and Esc (Leo 2026-10-20). Quick Composer keeps its own ⌘Return and Esc, below.
    const quick = Boolean(onOpenInWindow);
    const commandReturnKey = sendChoiceForKey(event, followUpMode);
    const commandReturn = (commandReturnKey === "queue" || commandReturnKey === "steer") && !quick;
    if (commandReturn) {
      const annotated = annotationsNow().length > 0;
      const hasContent = Boolean(text.trim()) || attachments.length > 0 || annotated;
      if (queues && hasContent) {
        event.preventDefault();
        send(false, followUpSteers("commandReturn", followUpMode, followUp));
        return;
      }
      // ⌘Return on an empty composer while a non-steering harness runs triggers Stop & send on the next queued follow-up.
      if (
        !event.repeat &&
        !shell &&
        running &&
        snapshot.summary?.steering === false &&
        !hasContent &&
        queueHandle.current?.stopAndSend()
      ) {
        event.preventDefault();
        return;
      }
      // ⌘Return on an empty prompt after a turn answers a waiting tagged ask (NextStepCard.tsx).
      if (onEmptyCommandReturn && !shell && remote.canSend && !snapshot.isWorking && !hasContent) {
        event.preventDefault();
        onEmptyCommandReturn();
        return;
      }
    }
    // The @ picker owns arrows (and Ctrl-N/P/J/K), Return, Tab and Esc while it lists files.
    if (mentionAt) {
      if (event.key === "Escape") {
        event.preventDefault();
        event.stopPropagation();
        promptRef.current.dismiss("mention");
        return;
      }
      const control = event.ctrlKey && !event.metaKey && !event.altKey && !event.shiftKey;
      const step =
        (event.key === "ArrowDown" && plain) || (control && (event.key === "n" || event.key === "j"))
          ? 1
          : (event.key === "ArrowUp" && plain) || (control && (event.key === "p" || event.key === "k"))
            ? -1
            : 0;
      if (step && mentions.length > 0) {
        event.preventDefault();
        const next = mentionSelected < 0 ? (step > 0 ? 0 : mentions.length - 1) : mentionSelected + step;
        setMentionActive(mentions[(next + mentions.length) % mentions.length]!.key);
        return;
      }
      if ((event.key === "Enter" || event.key === "Tab") && plain && mentions[mentionSelected]) {
        event.preventDefault();
        pickMention(mentions[mentionSelected]);
        return;
      }
      // List shown with no row yet ("Searching…", "No files"): Return waits, never sends the `@word`. Esc closes it, then Return sends.
      if (event.key === "Enter" && plain) {
        event.preventDefault();
        return;
      }
    }
    // The emoji menu owns arrows (and Ctrl-N/P/J/K), Return, Tab (highlighted row) and Esc.
    if (emoji.keyDown(event)) return;
    // ↑ at the upmost line of the composer pulls queued follow-up messages into the composer (ComposerQueue.tsx).
    if (event.key === "ArrowUp" && !event.repeat && plain && !open && !shell && ownQueue(snapshot.queue).length) {
      const state = field.current?.text();
      const atTopLine =
        !state || (state.selectionStart === state.selectionEnd && (field.current?.caretOnEdgeLine("up") ?? true));
      if (atTopLine) {
        if (queueHandle.current?.pullAllToComposer((items) => restoreAllNow.current(items))) {
          event.preventDefault();
          return;
        }
        if (!text.trim()) {
          const chat = form.current?.closest(".acpmux-main") ?? form.current;
          // A long queue's fold ("N more queued") sits under its rows, so ↑ reaches it first.
          const rows = chat?.querySelectorAll<HTMLElement>(".acpmux-queued, .acpmux-queue-foldbar .acpmux-queue-fold");
          const last = rows?.[rows.length - 1];
          if (last) {
            event.preventDefault();
            last.focus();
            return;
          }
        }
      }
    }
    // ↑/↓ on an empty (or recalled) prompt step through the chat's prompts. In a multi-line recalled prompt they move the caret first, recalling from its first (↑) or last (↓) line.
    if ((event.key === "ArrowUp" || event.key === "ArrowDown") && plain && !open && !shell) {
      const up = event.key === "ArrowUp";
      const lines = recalling ? field.current?.text() : undefined;
      const edge =
        !lines ||
        (up
          ? !lines.value.slice(0, lines.selectionStart).includes("\n")
          : !lines.value.slice(lines.selectionEnd).includes("\n"));
      const recalled = edge ? prompts.step(up ? -1 : 1, field.current?.agentText(text) ?? text) : undefined;
      if (recalled !== undefined) {
        event.preventDefault();
        if (recalled === null) return;
        pendingCaret.current = recalled.length;
        edit(recalled, recalled.length);
        notePickedIn(prompts.recalledRaw() ?? "");
        return;
      }
    }
    // Esc stops a running turn like Stop, with or without a draft (draft stays; Send takes Stop's slot when typed). By default the second of two presses stops (escapeStop.ts); the first arms Stop: same glyph, accent, named
    // "Press Esc again to stop". Menus, pickers and the @ list take Esc above.
    if (event.key === "Escape" && plain && !open && running && !stopping && !quick) {
      event.preventDefault();
      // Holding Esc is one press: auto-repeat is not the second.
      escapeStop.press(event.repeat);
      return;
    }
    // Esc with nothing to stop releases the keyboard, as Claude desktop: caret goes, a printed key or click restores it (composerFocus.ts). Menus and pickers took theirs above.
    if (event.key === "Escape" && plain && !open && !quick) {
      const focused = document.activeElement;
      if (focused instanceof HTMLElement && form.current?.contains(focused)) focused.blur();
      return;
    }
    // ⌘Return sends whatever is typed, even over an open command menu, then opens the window.
    if (
      onOpenInWindow &&
      event.key === "Enter" &&
      event.metaKey &&
      !event.shiftKey &&
      !event.altKey &&
      !event.ctrlKey
    ) {
      event.preventDefault();
      const typed = typedWords().trim() !== "";
      const sendAndOpen = (gesture?: SendGesture) => {
        const sent = submitNow.current(false, followUpSteers("quickOpen", followUpMode, followUp), gesture);
        // A prompt the host refused stays in the composer, and the chat stays here.
        if (typed && !sent) return;
        openInWindow.current?.(sent);
      };
      // Owned commands (esp. /import) open their picker at once, even while a screenshot is still being read. Ordinary prompts keep Return's attachment wait.
      const owned =
        composerCommand(typedWords().trim(), snapshot.summary?.harness, attachments.length)?.kind === "cmux";
      // Held for Computer Use on this key press, before a file wait reserves its gesture (CMUX-682).
      const quickDraft = withoutDeadTokens(unwrapped());
      if (sendsPrompt(quickDraft) && holdsSend?.(sentWords(quickDraft, attachments))) return;
      if (!owned && holdForAttachments((gesture) => resumeSend(() => sendAndOpen(gesture)))) return;
      sendAndOpen();
      return;
    }
    if (event.key === "Enter" && plain && !open && !quick && steerQueuedOnReturn(event)) return;
    if (event.key === "Enter" && plain && returnSends()) {
      sendOnReturn(event);
      return;
    }
    if (!open) return;
    if (event.key === "Escape") {
      event.preventDefault();
      event.stopPropagation();
      const plus = plusDraft.current;
      plusDraft.current = undefined;
      if (plus && plus.written === text) {
        edit(plus.original, plus.original.length);
        pendingCaret.current = plus.original.length;
        return;
      }
      promptRef.current.dismiss("slash");
      return;
    }
    if (matches.length === 0) return;
    const control = event.ctrlKey && !event.metaKey && !event.altKey && !event.shiftKey;
    if (event.key === "ArrowDown" || event.key === "ArrowUp" || (control && (event.key === "j" || event.key === "k"))) {
      event.preventDefault();
      const step = event.key === "ArrowDown" || event.key === "j" ? 1 : -1;
      setActive((selected + step + matches.length) % matches.length);
      // The arrows chose this row: a `$word`'s Return now picks it (returnPicks).
      setArrowed(true);
    } else if ((event.key === "Enter" || event.key === "Tab") && plain) {
      event.preventDefault();
      pick(matches[selected].command);
    }
  };

  // The field's handlers, set as the render commits (the field calls them from its own events).
  useInsertionEffect(() => {
    promptBeforeInput.current = (data, state) => {
      typedAt.current = performance.now();
      // The `:` closing a known `:code:` writes its emoji (composer/useEmojiCompletion.tsx).
      if (emoji.beforeInput(data, state)) return true;
      // `!` first: shell mode in place; a pasted `!cmd` keeps what follows. Not while a Cloud start is out: the started chat has no shell yet and only prompt text reaches it, so `!` stays text.
      // Never enter shell mode when the draft already carries attachments, pending uploads, or annotations/quotes.
      if (
        !onShell ||
        cloudStarting ||
        state.composing ||
        !state.empty ||
        attachments.length > 0 ||
        attachmentsRef.current.length > 0 ||
        pending.length > 0 ||
        pendingRef.current.length > 0 ||
        annotationDraft.annotations.length > 0 ||
        !data.startsWith("!")
      )
        return false;
      enterShell(data.slice(1));
      return true;
    };
    // Only the person's own edit is typing: a change right after their keystroke, text input or IME composition. Outside values (restored draft, failed prompt, field normalizing) come with none.
    promptChange.current = (value, at) => {
      const typing = performance.now() - typedAt.current < TYPED_WINDOW_MS;
      // The person's key: draft writes and typing presence wait (`flushTyped`). Not while a Cloud start is out: the host may open its chat any moment, seeded with what it holds.
      editWhileTyping(typingChange, typing && !cloudStarting, () => edit(value, at, true));
      if (!typing) return;
      if (hydratedSession.current !== sessionId) editedBeforeHydration.current = true;
      // Kept past this mount: a returning composer keeps the person's text over acpmux's.
      noteDraftEdited(sessionId);
      // One change per key: the field's later normalizing is not another.
      typedAt.current = Number.NEGATIVE_INFINITY;
      if (value.trim() && cloudStarting) onTyping?.(value, sessionId);
      else if (value.trim()) holdTyped("signal");
      // The key's gesture wakes a paused Cloud machine at once.
      if (value.trim()) onPromptEdit?.(value);
    };
    promptCaret.current = promptRef.current.setCaret;
    promptKeyDown.current = (event) => {
      const key = event.key.length === 1 ? event.key.toLowerCase() : event.key;
      const edits = event.metaKey
        ? CMD_EDIT_KEYS.has(key)
        : event.ctrlKey
          ? CTRL_EDIT_KEYS.has(key)
          : !NOT_AN_EDIT_KEY.has(event.key);
      if (edits) typedAt.current = performance.now();
      return keyDown(event);
    };
    promptReturnInput.current = returnInput;
    promptComposition.current = (value) => {
      typedAt.current = performance.now();
      composing.current = value;
    };
  });
  const emptyQuietSlot = quietActions && !shell && !hasDraft && !listening;
  // The slot's control when Stop does not take it.
  const sendOrResume = canResume ? (
    <button
      key="resume"
      ref={sendButton}
      type="button"
      className="acpmux-send acpmux-send-ready acpmux-resume"
      aria-label={t("composer.queueResume")}
      title={t("composer.queueResume")}
      aria-busy={resuming || undefined}
      disabled={resuming}
      onClick={() => runResume(canResume)}
    >
      <SendSlotGlyph glyph="play" state="queued" memory={morphMemory} scope={sessionId} />
    </button>
  ) : remote.canSend && (!emptyQuietSlot || buttonsVisible) ? (
    // One send control in both looks (Leo 2026-10-31: "The two send
    // BUTTONS"): mid-turn the empty prompt's slot is Stop, the first letter makes it Send (does what Return does: steers if the agent steers, else queues).
    // Quiet footer hides Send at rest unless Always Show Composer Buttons is on; its slot sits before the mic (Claude desktop's ↵), so the mic keeps the right edge. Codex's look always draws ↑ after the mic (quietActions off).
    // Right-click or long press opens its menu (composer/SendMenu.tsx).
    <SendMenu key="send" choices={sendChoices} onChoose={chooseSend} followUpToggle={sendFollowUpToggle}>
      <button
        ref={sendButton}
        type="submit"
        disabled={
          emptyQuietSlot ||
          (Boolean(authBlock || authBlocked || blockSend || blocked?.reason || startHoldsSend) && !shell)
        }
        className={`acpmux-send${(shell ? shellText.trim() : !authBlock && !authBlocked && !blockSend && !blocked?.reason && !startHoldsSend && hasDraft) ? " acpmux-send-ready" : ""}`}
        aria-label={shell ? t("composer.shellRun") : t(COMPOSER_LABELS.send)}
        title={
          shell
            ? t("composer.shellRun")
            : escapeStop.armed && !stopping
              ? t(COMPOSER_LABELS.escapeAgainToStop)
              : authBlock
                ? authBlock
                : startHoldsSend
                  ? t("composer.cloudStartingSend")
                  : blocked?.reason
                    ? t(blocked.reason)
                    : t(
                        !snapshot.isWorking
                          ? "composer.sendTooltip"
                          : returnHolds
                            ? !onOpenInWindow && commandReturnSteers(followUpMode, followUp)
                              ? COMPOSER_LABELS.queueSteerTooltip
                              : "composer.queueTooltip"
                            : returnSteers && !steersAlways && !onOpenInWindow
                              ? COMPOSER_LABELS.steerQueueTooltip
                              : steersAlways || returnSteers
                                ? "composer.steerTooltip"
                                : "composer.queueTooltip",
                      )
        }
      >
        <SendSlotGlyph
          glyph={quietActions && !shell ? "return" : "arrow"}
          // Slot state (composer/sendSlotTransitions.ts): draft to send, send not yet taken by host, or nothing.
          state={
            (shell ? Boolean(shellText.trim()) : !authBlock && !authBlocked && (hasDraft || listening))
              ? "send-ready"
              : sendingShown
                ? "sending"
                : "idle"
          }
          memory={morphMemory}
          scope={sessionId}
        />
      </button>
    </SendMenu>
  ) : null;
  // Quick Composer's Esc hides its panel, so it cannot stop a turn: with a draft it keeps Stop beside its one Send (never two sends).
  const sendControlFor = (stopPresence: StopPresence) => {
    const stopButton = stopButtonFor(stopPresence);
    const sendOrStop = stopButton && facts.empty && !hasDraft && !listening ? stopButton : sendOrResume;
    return onOpenInWindow && stopButton && hasDraft && sendOrStop ? (
      <>
        {stopButton}
        {sendOrStop}
      </>
    ) : (
      sendOrStop
    );
  };
  // The slot's one reserved cell: Stop comes and goes without moving the row, fading out when nothing replaces it (composer/SendSlotGlyph.tsx SendSlot).
  const slot = (
    <SendSlot memory={morphMemory} scope={sessionId} running={running} sentAt={lastSent}>
      {sendControlFor}
    </SendSlot>
  );
  // The + menu rows, same array until their inputs change. ComposerFrame is uncompiled by the React Compiler, so an inline array was new per keystroke and redrew the menu.
  const plusCanCapture = Boolean(capture && allowImages);
  const plusCanRecord = Boolean(capture && canRecord);
  const plusCanChooseProject = locationVisible && Boolean(projectChoices || onBrowseProject);
  const plusPlanId = planChoice && plan ? plan.id : undefined;
  const plusPlanName = planChoice?.name;
  const plusSearchesFiles = Boolean(searchFiles);
  const plusEntries = useMemo(
    () =>
      composerPlusRegistry({
        commands,
        recentCommands: recentCommands(recentCommandNames, commands),
        translate: t,
        extensions: plusExtensions,
        canCapture: plusCanCapture,
        canRecord: plusCanRecord,
        canChooseProject: plusCanChooseProject,
        ...(plusPlanId !== undefined && plusPlanName !== undefined
          ? { planMode: { id: plusPlanId, name: plusPlanName, description: t("picker.planHint") } }
          : {}),
      }).filter((entry) => {
        if (entry.id === "files.search") return plusSearchesFiles;
        if (entry.id === "add.commands") return Boolean(commands?.length);
        return true;
      }),
    [
      commands,
      recentCommandNames,
      t,
      plusExtensions,
      plusCanCapture,
      plusCanRecord,
      plusCanChooseProject,
      plusPlanId,
      plusPlanName,
      plusSearchesFiles,
    ],
  );
  // Why a failed turn paused the queue: the paused note names it (queuePause.ts).
  const pauseReason = snapshot.summary?.queuePaused === true ? queuePauseReason(snapshot.rows) : undefined;
  return (
    <form
      ref={form}
      className="acpmux-composer"
      // A web update's reload gives the prompt the keyboard back (pages/shared/webSwap.ts).
      {...{ [WEB_SWAP_FOCUS]: "composer" }}
      data-cmux-component="Composer"
      // Relay's (ComposerRelay) marker: same composer, for tests and gallery.
      data-composer-relay={relayed ? "" : undefined}
      data-cmux-source="webviews/src/agent-session/acpmux/Composer.tsx:1420"
      // Holds still while the chat streams, ticks and scrolls: dev budgets warn if anything but its own events changes its nodes (devkit/perfBudgets.ts `still-surface`).
      data-perf-still="composer"
      data-shell={shell ? "" : undefined}
      // Parts the composer's rules read, set where drawn, never `:has()` on the form (transcript-motion-model step 7): location strip (ComposerContext, `.acpmux-composer-strip`), quiet row (ComposerBox always draws ComposerFoot). Queue and focus marks are written on change (`markQueue`, `markFocus`).
      data-strip={locationVisible ? "" : undefined}
      data-foot=""
      // Gallery previews can stage the former Codex layout. Studio's look (Settings, opt-in) is that in-box layout plus its own sheet (composerLook.css data-composer-variant).
      data-composer-look={lookRowInBox(look) ? "codex" : undefined}
      data-composer-variant={look === "studio" ? "studio" : undefined}
      // The box draws the compact grid in both looks (ComposerBox.tsx, composerLocation.css).
      data-composer-grid=""
      data-composer-buttons-visible={buttonsVisible || undefined}
      data-shell-look={shellLook}
      data-footer-controls={controlsLook}
      data-empty-height={emptyHeight}
      onSubmit={(event) => {
        if (!shell) return submit(event);
        event.preventDefault();
        runShell();
      }}
      onBlur={blur}
      onContextMenuCapture={openChipMenu}
    >
      {remote.note && (
        <p className="acpmux-composer-remote-note" role="note">
          {t(remote.note)}
        </p>
      )}
      {!remote.note && !authBlock && blocked?.reason && !blocked.shownAbove && (
        <p className="acpmux-composer-remote-note acpmux-composer-trust-note" role="note">
          {t(blocked.reason)}
        </p>
      )}
      {findingFiles &&
        searchFiles &&
        createPortal(
          <FileSearch
            search={searchFiles}
            onClose={() => {
              setFindingFilesFor(undefined);
              field.current?.focus();
            }}
            onPick={(path) => {
              setFindingFilesFor(undefined);
              mention(path);
            }}
          />,
          findingFiles,
        )}
      <LazyComposerQueue
        // One per chat: a long queue keeps its fold state across chat switches.
        key={snapshot.summary?.sessionId || sessionId}
        chat={snapshot.summary?.sessionId || sessionId}
        queue={snapshot.queue}
        paused={snapshot.summary?.queuePaused === true}
        running={running}
        canSteer={snapshot.summary?.steering !== false}
        hasRunningSubagents={hasRunningSubagents}
        {...(snapshot.summary?.rateLimitedUntil ? { heldUntil: snapshot.summary.rateLimitedUntil } : {})}
        {...(pauseReason ? { pauseReason } : {})}
        t={t}
        onRemove={onQueueRemove}
        onCancelEdit={onQueueCancelEdit}
        onPullAll={onQueuePullAll}
        onChange={onQueueChange}
        onLost={onQueueLost}
        onSideChat={onQueueSideChat}
        readImage={queueImage}
        readLocalDraft={readLocalQueueDraft}
        onRestoreUnavailable={onQueueRestoreUnavailable}
        commands={commands}
        handle={queueHandle}
        onLeave={leaveQueue}
        onList={queueTranscriptTarget === undefined ? markQueue : undefined}
        transcriptTarget={queueTranscriptTarget}
      />
      {context}
      {dropHost && (
        <DropOverlay state={drop} onLanded={dropLanded} container={dropHost} landingTarget={landingTarget} />
      )}
      {outcomeAskEnabled && !shell && (
        <div className="acpmux-outcome-ask" data-outcome-ask="on">
          <label htmlFor={outcomeFieldId}>{t("composer.outcomeAskLabel")}</label>
          <textarea
            id={outcomeFieldId}
            rows={1}
            value={doneWhen}
            aria-label={t("composer.outcomeAskLabel")}
            placeholder={t("composer.outcomeAskPlaceholder")}
            onChange={(event) => {
              doneWhenRef.current = event.target.value;
              setDoneWhen(event.target.value);
            }}
          />
        </div>
      )}
      {!shell && <ExtensionChips chips={extensionChips} onPick={pickChip} />}
      <ComposerBox
        handle={box}
        topBanner={
          !remote.note && authBlock && !authChecking
            ? (() => {
                const verdict = signInCtx?.sessionAuth;
                const party = verdict && authBlocksSend(verdict) ? authParty(verdict, t) : undefined;
                const isPlainLocalLogin =
                  !verdict || !authBlocksSend(verdict) || (verdict.state === "signedOut" && party?.kind === "login");
                const isRouteAuthNeeded = verdict?.state === "routeAuthNeeded" || party?.kind === "route";
                const routeCanTerminalLogin = isRouteAuthNeeded && canSessionLogin(verdict);
                const harnessId = verdict?.harness ?? snapshot.summary?.harness ?? snapshot.summary?.family;
                const brand = shortUnsignedBrand(harnessId);
                const lead = isPlainLocalLogin && brand ? `No ${brand} account connected.` : undefined;
                const detail = isPlainLocalLogin && brand ? "Add an account to send messages." : authBlock;
                const preferFallback = party?.kind === "cmux" || party?.kind === "apiKey" || isRouteAuthNeeded;
                const actionLabel =
                  isRouteAuthNeeded && !routeCanTerminalLogin
                    ? "Switch account"
                    : preferFallback
                      ? authLoginText(verdict, t)
                      : t("picker.addAccount");
                const onFallbackAction =
                  isRouteAuthNeeded && !routeCanTerminalLogin
                    ? () => {
                        if (!openAccountsSwitcher() && !openAddAccount()) openModelSettings();
                      }
                    : () => signInCtx?.loginSession?.();
                return (
                  <UnsignedTopStrip
                    {...(lead ? { lead } : {})}
                    detail={detail}
                    actionLabel={actionLabel}
                    preferFallback={preferFallback}
                    onFallbackAction={onFallbackAction}
                  />
                );
              })()
            : undefined
        }
        onPersonEdit={() => {
          typedAt.current = performance.now();
        }}
        boxRef={setComposerBox}
        onFocusVisible={markFocus}
        fieldRef={fieldRef}
        field={{
          className: shell
            ? "acpmux-composer-prompt is-hidden"
            : `acpmux-composer-prompt${dictating ? " is-dictating" : ""}${agentSuggested && suggestionLook === "italic" ? " is-suggestion-italic" : ""}${cloudStarting && startLook === "dimmed" ? " is-cloud-starting" : ""}`,
          // The editor updates its own content per key; this is the frame's last drawn snapshot, so the box renders only on visible changes. Never `promptText.getText()` here: the React Compiler caches it on the unchanging `promptText` ref, so the field kept its first value and a send's clear never arrived
          // (test/composer-clears-after-send-compiled.test.tsx).
          value: facts.text,
          selectionKey: sessionId,
          placeholder: dictating ? t("dictation.listening") : (startingPlaceholder ?? suggested ?? placeholderText),
          placeholderKey:
            suggested && !dictating && !startingPlaceholder && (!agentSuggested || suggestionLook === "keycap")
              ? t(COMPOSER_LABELS.suggestionKey)
              : undefined,
          attributes: {
            "aria-description": suggested ? `${suggested}. ${t(COMPOSER_LABELS.suggestionHint)}` : undefined,
            role: "combobox",
            // A relay's prompt is named by where it goes ("Message <subagent>").
            "aria-label": relayed && placeholder ? placeholder : t(COMPOSER_LABELS.prompt),
            "aria-multiline": "true",
            "aria-expanded": String(open || Boolean(mentionAt) || Boolean(emojiAt)),
            "aria-controls": open
              ? "acpmux-slash-menu"
              : mentionAt
                ? "acpmux-mention-menu"
                : emojiAt
                  ? "acpmux-emoji-menu"
                  : undefined,
            "aria-autocomplete": "list",
            "aria-activedescendant":
              open && matches.length > 0
                ? `acpmux-slash-${selected}`
                : mentionAt && mentionSelected >= 0
                  ? `acpmux-mention-${mentionSelected}`
                  : emojiAt && emojiSelected >= 0
                    ? `acpmux-emoji-${emojiSelected}`
                    : undefined,
            // While a list shows it is the only completion: macOS's own (autocorrect bubble, inline
            // predictions) drew a second under the caret (Leo, 2026-11-20).
            spellcheck: String(spellChecking && !listShown),
            autocorrect: listShown ? "off" : undefined,
            writingsuggestions: listShown ? "false" : undefined,
            // Attached or still-reading files count as a draft: an ask's keys leave it alone (composerTyped.ts).
            "data-draft-attachments": attachments.length + pending.length > 0 ? "" : undefined,
            [WEB_SWAP_KEPT_TEXT]: "",
          },
          onBeforeInput: stablePromptCallbacks.onBeforeInput,
          onChange: stablePromptCallbacks.onChange,
          onCaret: stablePromptCallbacks.onCaret,
          onKeyDown: stablePromptCallbacks.onKeyDown,
          onReturnInput: stablePromptCallbacks.onReturnInput,
          onEmoji: stablePromptCallbacks.onEmoji,
          onMention: stablePromptCallbacks.onMention,
          transformPaste: stablePromptCallbacks.transformPaste,
          onCompositionChange: stablePromptCallbacks.onCompositionChange,
          onUnplacedQuotes: stablePromptCallbacks.onUnplacedQuotes,
          slashNames,
          onSlash: setSlash,
        }}
        attachments={attachments}
        pending={pending}
        setAttachments={setAttachments}
        attachmentsRef={attachmentsRef}
        // A held send says so under the prompt (Leo, 2026-11-30, the composer status dot removed).
        attachError={attachError ?? (heldForHost ? t("composer.sendingWhenReady") : undefined)}
        trailingChips={
          annotationDraft.annotations.length && sessionId ? (
            <AnnotationChip annotations={annotationDraft.annotations} sessionId={sessionId} />
          ) : undefined
        }
        codex={snapshot.summary?.family === "codex" || snapshot.summary?.harness === "codex"}
        onRemoveAttachment={(id) => {
          setAttachments((current) => current.filter((item) => item.id !== id));
          field.current?.focus();
        }}
        onCancelAttachment={(id) => {
          cancel(id);
          field.current?.focus();
        }}
        onReviveAttachment={revive}
        originalFailures={originalFailures}
        onPasteFile={(file) => void attach([file], true, "paste")}
        onPasteFiles={(files) => void attach(files, true, "paste")}
        pasteKeepsText={cloudStarting}
        onPasteRefused={() => setAttachError(t("composer.cloudStartingAttach"))}
        fieldMenu={fieldMenu}
        {...(vimKeys ? { vimMode } : {})}
        onFieldMenuOpen={noteSelection}
        fieldOverlay={
          shell && (
            <div className="acpmux-shell-prompt">
              <span className="acpmux-shell-glyph" aria-hidden="true">
                !
              </span>
              <textarea
                ref={shellField}
                className="acpmux-shell-field"
                rows={1}
                value={shellText}
                aria-label={t("composer.shell")}
                placeholder={t("composer.shellPlaceholder")}
                spellCheck={spellChecking}
                autoCapitalize="off"
                autoCorrect="off"
                onChange={(event) => setShellText(event.target.value)}
                // ui-allow: shell field's own keys (Enter runs, Esc/empty Backspace leaves, Ctrl-C stops).
                onKeyDown={shellKeyDown}
              />
            </div>
          )
        }
        top={
          <>
            <input
              ref={importInput}
              className="acpmux-import-input"
              type="file"
              accept=".jsonl,.json,text/plain,application/json"
              // /import picker: never shown or focused; the label is the command's language-neutral name.
              hidden
              aria-label="/import"
              onChange={(event) => {
                const file = event.currentTarget.files?.[0];
                event.currentTarget.value = "";
                if (importSandboxed) {
                  setAttachError(t("composer.cmuxImportSandbox"));
                  return;
                }
                if (file)
                  void Promise.resolve()
                    .then(() => onImportFile?.(file))
                    .catch((error: unknown) => setAttachError(error instanceof Error ? error.message : String(error)));
              }}
            />
            {/* Anchored to the field, like the picker menus, so a queue above it never pushes the menu up.
                Drawn out of the box's glass, so their own glass frosts the transcript (backdropLayer.tsx). */}
            {helpOpen && !open && (
              <ComposerListLayer>
                <HelpSheet
                  commands={listed}
                  onInsert={(command) => {
                    setHelpOpenFor(undefined);
                    pickFromPlus(command);
                  }}
                  onClose={() => {
                    setHelpOpenFor(undefined);
                    focusRoute(field.current, "person", "/help closed: the composer");
                  }}
                />
              </ComposerListLayer>
            )}
            {open && (
              <ComposerListLayer>
                <SlashMenu
                  key={query}
                  mark={typedSlash?.mark ?? "/"}
                  matches={matches}
                  active={selected}
                  empty={t(COMPOSER_LABELS.noMatchingCommands)}
                  fast={fastModeState(snapshot.summary?.configOptions)}
                  onHover={setActive}
                  onPick={pick}
                />
              </ComposerListLayer>
            )}
            {mentionAt && (
              <ComposerListLayer>
                <MentionMenu
                  state={searchFiles ? mentionSearch : undefined}
                  items={mentions}
                  active={mentionSelected}
                  onHover={(index) => setMentionActive(mentions[index]?.key)}
                  onPick={pickMention}
                />
              </ComposerListLayer>
            )}
            {emoji.menu && <ComposerListLayer>{emoji.menu}</ComposerListLayer>}
          </>
        }
        onCardPress={focusPrompt}
        leading={
          <>
            <input
              ref={chooser}
              className="acpmux-attach-input"
              type="file"
              multiple
              hidden
              aria-label={t(COMPOSER_LABELS.attach)}
              onChange={(event) => {
                const files = [...(event.currentTarget.files ?? [])];
                // Cleared, choosing the same file again still fires change.
                event.currentTarget.value = "";
                // The person chose these files: what can't attach is saved for the chat; the host reports each
                // file's origin (Screenshot, a download).
                void attach(files, true, "choose");
              }}
            />
            {leading !== undefined ? (
              leading
            ) : (
              <ComposerPlusMenu
                // Studio look draws the reference's paperclip before Send (composerLook.css).
                glyph={look === "studio" ? "paperclip" : "plus"}
                planning={planning}
                entries={plusEntries}
                onCommand={(action, modeId) => {
                  if (action === "composer.attachFiles") chooser.current?.click();
                  else if (CAPTURE_MODES[action]) {
                    void capture?.(CAPTURE_MODES[action])
                      .then(async (shot) => {
                        // Over the image cap goes as a paste does: preview plus original saved to the chat; send waits
                        // for the original (the preview is reduced). Never refused for size.
                        const over = Boolean(shot && shot.size > MAX_IMAGE_BYTES);
                        if (shot) await attach([shot], over, undefined, over);
                      })
                      .finally(() => {
                        const focused = document.activeElement;
                        if (!focused || focused === document.body || form.current?.contains(focused))
                          field.current?.focus();
                      });
                  } else if (action === "composer.chooseProject") openPicker("Location");
                  else if (action === "composer.planMode" && modeId) togglePlan(modeId);
                  else if (action === "composer.mention") mention();
                  else if (action === "searchFiles") openFileSearch();
                  else if (action === "composer.commands") openCommands();
                }}
                {...(onPlusCommand ? { onExtension: onPlusCommand } : {})}
                onSlash={pickFromPlus}
                onOpen={() => setRecentCommandNames(loadRecentCommandNames())}
              />
            )}
          </>
        }
        chips={
          <PromptFocusProvider focus={focusPrompt}>
            <Chips snapshot={snapshot} />
            {/* The branch, in the row that stays at the bottom as the draft grows (ComposerBranch). */}
            {locationVisible && snapshot.summary?.branch && <ComposerBranch branch={snapshot.summary.branch} />}
            <StashedChip drafts={stashed} onRestore={unstash} chat={stashChat} />
            {/* No status dot (Leo, 2026-11-30: "why have you not removed this yellow dot green red dot
                thing yet"): a remote chat's link says only a link a person must know about, in words. */}
            <MachineLinkStatus link={machineLink} look="bare" onReconnect={onReconnectMachine} />
          </PromptFocusProvider>
        }
        // Context ring sits left of the model chip (composerLocation.css; Lucas 2026-11-11).
        footCenter={<ComposerCustomizer />}
        // No ring in a new chat: it shows from the first send (chatHasFirstSend, locationRow.ts), when
        // the location strip goes, and holds its place (inert, ContextRing) before usage is reported so
        // nothing moves (hq#1957). The context-usage setting (showContextUsage) or its right-click hides
        // it, and the menu picks context or plan usage limits (composerRing; UsageRingMenu).
        ring={
          showContextUsage &&
          chatHasFirstSend(snapshot) && (
            <UsageRingMenu>
              <LiveContextRing
                // A usage update renders this ring alone, not the composer (liveSummary.ts).
                summary={snapshot.summary}
                // The chat the reading is of: switching chats shows the new one's at once, uneased.
                chat={snapshot.summary?.sessionId || sessionId}
                onOpenDetails={onOpenContext}
                onCompact={onCompact}
                // A turn or compaction (itself a turn) running: the row stays, inert.
                compactDisabled={running}
                {...(composerRing === "planUsage"
                  ? {
                      plan: {
                        limits:
                          typeof snapshot.summary?.usageLimits === "object" ? snapshot.summary.usageLimits : undefined,
                        family: snapshot.summary?.family ?? snapshot.summary?.harness,
                      },
                    }
                  : {})}
              />
            </UsageRingMenu>
          )
        }
        actionsLead={
          <>
            {dictation && <DictationStrip dictation={dictation} shown={!!listening} />}
            {quietActions && slot}
          </>
        }
        accessory={accessory}
        trailing={quietActions ? undefined : slot}
        chromeItems={chrome.all}
      />
    </form>
  );
}

const MemoComposer = React.memo(ComposerFrame);
