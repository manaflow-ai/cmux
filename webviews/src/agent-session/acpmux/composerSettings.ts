// `agentPane.showContextUsage`, `agentPane.showDictation` and `agentPane.spellChecking` in cmux.json (Swift CmuxNextSettings
// AgentPaneComposerSetting), pushed by the host as the `composer` event: whether every composer
// (the chat's and the New Tab page's) shows its context usage ring and its dictation mic. Each
// hides the macOS way (composerChrome.tsx): its right-click offers Hide, and a right-click on the
// composer's button row offers Show. The page sets the value at once and asks the host to write it
// (`pane.showContextUsage`, `pane.showDictation`), which pushes it back, also on the next launch.
// `agentPane.attachmentView` rides the same event as `attachmentView`: how pictures and files show
// in every composer and in sent messages, "inline" (in the text where each was added, the default)
// or "strip" (in a row over the text, chosen in Settings). "both" (text and
// row, which showed each attachment twice) reads as "inline". It is only a look: a draft's text,
// its attachment marks and their order are the same in every view, so switching never changes what
// is sent. Anything else reads as "inline".
// One writer: Settings' Attachment View (General > Agent Chat; the right-click menus no longer offer
// it, #76346) writes `agentPane.attachmentView`, and every composer, New Tab and every sent message
// follow it at once. No view keeps one per message. Each view puts an attachment in one place
// (Leo, 2026-11-27: inline was showing "inline + top bar"): "inline", in the text where it was
// placed, and one with no recorded place at the end of its message, never in a row over it; "strip",
// in the row over the text and never in it. A message of attachments alone draws them alone in either.
// `agentPane.composerVimKeys` (`composerVimKeys`) is off by default: on, the chat's prompt takes the minimal
// modal vim of composer/vimKeys.ts (Esc for normal mode); off, the composer never reads those keys.
// `agentPane.scrollToBottomOnSend` is on by default and preserves the existing send-to-latest
// behavior. When off, an up-scrolled reader stays anchored while new rows arrive below; a reader at
// the bottom continues following streaming output.
// The same event carries `reasoningSlider`, the Debug Settings toggle `agent.reasoningSlider`
// (DEV and NIGHTLY, off by default; not a cmux.json key): the reasoning menu draws a stepped
// slider instead of its list of levels. Only Debug Settings changes it. The model chip always opens
// the compact menu (Leo 2026-10-20: one "Opus 5.5  Medium" button in every composer); the full
// picker is its More models row, so the host's old `modelMenu` value is ignored.
// `plainFooter` is no cmux.json key either: Debug Settings' "Agent composer: plain footer" (Swift
// AgentPaneTunables.composerPlainFooter, DEV and NIGHTLY builds) rides the same event and draws the
// footer's chips as plain text at rest (composerLocation.css, [data-footer-look="plain"]).
// `harnessSwitch` is Debug Settings' "Allow switching harness in a started chat" (Swift
// AgentPaneTunables.harnessSwitchInStartedChat, off by default; no cmux.json key): off, a chat with
// a message keeps its harness and its model menu lists that harness's models alone (ComposerPickers).
// `boundedChatWindow` is an optional agent-chat history window (off by default; no cmux.json key):
// when enabled, a daemon offering `turn-window-v1` serves older history in whole-turn windows and
// the scrollbar follows the loaded window. The host may set it through the same composer event.
// `showMachineLoadWarnings` is the user setting for the Computer menu's cached host-health detail.
// `composerRing` is `agentPane.composerRing` ("context" by default): what the ring at the end of the
// quiet row shows, the chat's context window or the account's plan usage limits (5-hour, weekly;
// PlanUsageCard.tsx), picked from the ring's right-click (Leo 2026-11-04: "i guess we can turn that
// into a 5h/weekly usage type thing instead as well for some people"). The page sets it at once and
// asks the host to write it (`pane.setComposerRing {ring}`). Anything else reads as "context".
// `dictationSource` is `agentPane.dictationSource` ("cmux" by default): what the mic dictates with,
// cmux's own dictation or the dictation app the person already uses, whose shortcut the host sends
// (dictationSources.ts, design/composer-dictation.md). The mic's right-click picks it
// (`pane.setDictationSource {source}`). `dictationShortcut` (`agentPane.dictationShortcut`) is only
// read: the chord the host sends, empty for the app's own. Anything else reads as "cmux".
// `newChatsIn` is `agentPane.newChatsIn` ("Start New Chats In", "local" by default): "cloud" makes a
// new chat's run location Cloud unless its composer picks another (runLocationDefault.ts).
// `composerLook` is `agentPane.composerLook` ("auto" by default): "studio" draws Studio's look in
// every chat (composerLook.ts); "auto" keeps the app's own. The New Tab page always draws Claude's
// look. Anything else reads as "auto".
// `emptyChatComposerPosition` is `agentPane.emptyChatComposerPosition` ("bottom" by default): "center"
// sits a chat's composer in the middle of the pane until its first message (styles.css,
// [data-empty-chat-composer="center"]). Anything else reads as "bottom".
// `composerPlaceholder` is `agentPane.composerPlaceholder` ("" by default): the idle prompt's text in
// every chat; empty keeps cmux's own. A profile sets its reference app's (examples/looks/t3code).
// `followUpMode` is `agentPane.followUpMode` ("steer" by default): what Return and Send do with a
// message sent while an agent that steers is mid-turn, "steer" it into the turn or "queue" it for after
// (followUpMode.ts); ⌘Return does the other. The composer and Send right-click menus ask the host to
// write it (`pane.setFollowUpMode {mode}`). Anything else reads as "steer".
// `cloudEnvironments` is the launch flag CLOUD_ENVIRONMENTS_ENABLED (Swift
// AgentPaneCloudEnvironmentsFlag, read from the bundle's LSEnvironment, else the launch
// environment; no cmux.json key): on, a Cloud start names the environment Settings > Cloud > Default
// Image picked (chatCloudEnvironment.ts). On by default, as the host's flag is: only the host's
// `false` (CLOUD_ENVIRONMENTS_ENABLED=0 or false) turns it off, and every Cloud start runs on Auto.
import { useSyncExternalStore } from "react";

// `symbols`: one row of harness symbols atop the model picker, names on hover (Leo 2026-10-30: "honestly we had a pretty good thing going with teh symbols of the harneses at the top :("). Others stay as choices.
export type { HarnessPlacement } from "../../ui/harnessPlacement";
import type { HarnessPlacement } from "../../ui/harnessPlacement";
import { readFollowUpMode, type FollowUpMode } from "./followUpMode";
export type ReasoningSliderStyle = "accent" | "minimal";
export type AttachmentView = "inline" | "strip" | "both";
export type NewChatPlace = "local" | "cloud";
export type ComposerRing = "context" | "planUsage";
export type ComposerLookSetting = "auto" | "studio";
export type EmptyChatComposerPosition = "bottom" | "center";
export const DICTATION_SOURCES = ["cmux", "macos", "chatgpt", "claude", "gemini", "wisprFlow", "superwhisper"] as const;
const DICTATION_SOURCE_SET: ReadonlySet<string> = new Set(DICTATION_SOURCES);
const EMPTY_RAW: Record<string, unknown> = {};
export type DictationSource = (typeof DICTATION_SOURCES)[number];
export type ComposerSettings = {
  showContextUsage: boolean;
  showDictation: boolean;
  dictationSource: DictationSource;
  dictationShortcut: string;
  spellChecking: boolean;
  composerVimKeys: boolean;
  attachmentView: AttachmentView;
  scrollToBottomOnSend: boolean;
  reasoningSlider: boolean;
  reasoningSliderStyle: ReasoningSliderStyle;
  plainFooter: boolean;
  harnessPlacement: HarnessPlacement;
  harnessSwitch: boolean;
  boundedChatWindow: boolean;
  showMachineLoadWarnings: boolean;
  newChatsIn: NewChatPlace;
  composerRing: ComposerRing;
  composerLook: ComposerLookSetting;
  emptyChatComposerPosition: EmptyChatComposerPosition;
  composerPlaceholder: string;
  followUpMode: FollowUpMode;
  cloudEnvironments: boolean;
};

export const DEFAULT_COMPOSER: ComposerSettings = {
  showContextUsage: true,
  showDictation: true,
  dictationSource: "cmux",
  dictationShortcut: "",
  spellChecking: false,
  composerVimKeys: false,
  attachmentView: "inline",
  scrollToBottomOnSend: true,
  reasoningSlider: false,
  reasoningSliderStyle: "accent",
  plainFooter: true,
  harnessPlacement: "symbols",
  harnessSwitch: false,
  boundedChatWindow: false,
  showMachineLoadWarnings: true,
  newChatsIn: "local",
  composerRing: "context",
  composerLook: "auto",
  emptyChatComposerPosition: "bottom",
  composerPlaceholder: "",
  followUpMode: "steer",
  cloudEnvironments: true,
};
const KEYS = Object.keys(DEFAULT_COMPOSER) as (keyof ComposerSettings)[];
type ComposerFlag =
  | "showContextUsage"
  | "showDictation"
  | "spellChecking"
  | "composerVimKeys"
  | "reasoningSlider"
  | "plainFooter"
  | "harnessSwitch"
  | "boundedChatWindow"
  | "scrollToBottomOnSend"
  | "showMachineLoadWarnings"
  | "cloudEnvironments";

export function readComposerSettings(value: unknown): ComposerSettings {
  const raw = (value && typeof value === "object" ? value : EMPTY_RAW) as Record<string, unknown>;
  const flag = (key: ComposerFlag) => (typeof raw[key] === "boolean" ? raw[key] : DEFAULT_COMPOSER[key]);
  const reasoningSliderStyle: ReasoningSliderStyle = raw.reasoningSliderStyle === "minimal" ? "minimal" : "accent";
  // "both" drew every attachment twice, in the text and in the tray (Leo, 2026-11-25: "why are there
  // both"): it reads as the default inline view, one place only.
  const attachmentView: AttachmentView = raw.attachmentView === "strip" ? "strip" : "inline";
  return {
    showContextUsage: flag("showContextUsage"),
    showDictation: flag("showDictation"),
    dictationSource:
      typeof raw.dictationSource === "string" && DICTATION_SOURCE_SET.has(raw.dictationSource)
        ? (raw.dictationSource as DictationSource)
        : "cmux",
    dictationShortcut: typeof raw.dictationShortcut === "string" ? raw.dictationShortcut : "",
    composerPlaceholder: typeof raw.composerPlaceholder === "string" ? raw.composerPlaceholder : "",
    spellChecking: flag("spellChecking"),
    composerVimKeys: flag("composerVimKeys"),
    attachmentView,
    scrollToBottomOnSend: flag("scrollToBottomOnSend"),
    reasoningSlider: flag("reasoningSlider"),
    reasoningSliderStyle,
    plainFooter: flag("plainFooter"),
    harnessPlacement:
      raw.harnessPlacement === "left" || raw.harnessPlacement === "top" || raw.harnessPlacement === "compact"
        ? raw.harnessPlacement
        : "symbols",
    harnessSwitch: flag("harnessSwitch"),
    boundedChatWindow: flag("boundedChatWindow"),
    showMachineLoadWarnings: flag("showMachineLoadWarnings"),
    newChatsIn: raw.newChatsIn === "cloud" ? "cloud" : "local",
    composerRing: raw.composerRing === "planUsage" ? "planUsage" : "context",
    composerLook: raw.composerLook === "studio" ? "studio" : "auto",
    emptyChatComposerPosition: raw.emptyChatComposerPosition === "center" ? "center" : "bottom",
    followUpMode: readFollowUpMode(raw.followUpMode),
    cloudEnvironments: flag("cloudEnvironments"),
  };
}

let current = DEFAULT_COMPOSER;
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;
const attachment = composerChoice("attachmentView");
const followUp = composerChoice("followUpMode");
let confirmedScrollToBottomOnSend = current.scrollToBottomOnSend;
let scrollWrite = 0;

function notifyComposerSettings(): void {
  const size = listeners.size;
  if (size === 0) return;
  if (size === 1) {
    listeners.values().next().value!();
    return;
  }
  let snapshot = listenersSnapshot;
  if (snapshot === null) {
    snapshot = [...listeners];
    listenersSnapshot = snapshot;
  }
  for (let i = 0; i < snapshot.length; i += 1) {
    const listener = snapshot[i]!;
    if (listeners.has(listener)) listener();
  }
}

function publishComposerSettings(value: unknown) {
  const next = readComposerSettings(value && typeof value === "object" ? { ...current, ...value } : current);
  let changed = false;
  for (let i = 0; i < KEYS.length; i += 1) {
    const key = KEYS[i]!;
    if (next[key] !== current[key]) {
      changed = true;
      break;
    }
  }
  if (!changed) return;
  current = next;
  notifyComposerSettings();
}

/// The host's whole value, or a partial page change (the rest stay).
export function setComposerSettings(value: unknown) {
  if (value && typeof value === "object") {
    const raw = value as Record<string, unknown>;
    if ("scrollToBottomOnSend" in raw) {
      confirmedScrollToBottomOnSend =
        typeof raw.scrollToBottomOnSend === "boolean"
          ? raw.scrollToBottomOnSend
          : DEFAULT_COMPOSER.scrollToBottomOnSend;
      // Host snapshot is authoritative: invalidate older bridge replies so a late success can't overwrite it (the legacy bridge has no call context).
      scrollWrite += 1;
    }
    if ("attachmentView" in raw) {
      attachment.confirm(raw.attachmentView === "strip" ? "strip" : "inline");
    }
    if ("followUpMode" in raw) {
      followUp.confirm(readFollowUpMode(raw.followUpMode));
    }
  }
  publishComposerSettings(value);
}

/// Calls `listener` on every settings change; returns the unsubscribe.
export function subscribeComposerSettings(listener: () => void): () => void {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}

export function useComposerSettings(): ComposerSettings {
  return useSyncExternalStore(
    subscribeComposerSettings,
    composerSettingsSnapshot,
    // A static render (renderToStaticMarkup) reads the same page value.
    composerSettingsSnapshot,
  );
}

/// Current value for non-React bridges and tests.
export function composerSettingsSnapshot(): ComposerSettings {
  return current;
}

declare global {
  interface Window {
    /// Old host's script for the `composer` event (CmuxNextAgentPane AgentPaneView).
    cmuxAcpmuxComposer?: (value: unknown) => void;
  }
}
if (typeof window !== "undefined") window.cmuxAcpmuxComposer = setComposerSettings;

/// The host's write of a composer setting with `show`.
type ComposerHost = (
  method: "pane.showContextUsage" | "pane.showDictation" | "pane.setScrollToBottomOnSend",
  show: boolean,
) => unknown;
let composerHost: ComposerHost | undefined;

/// App's route to the host; with none (gallery, test) the choice stays in the page.
export function registerComposerHost(write: ComposerHost | undefined) {
  composerHost = write;
}

/// Host write of `agentPane.attachmentView` (`pane.setAttachmentView {view}`).
let attachmentViewHost: ((view: AttachmentView) => unknown) | undefined;

/// App's route to the host; with none (gallery, test) the choice stays in the page.
export function registerAttachmentViewHost(write: ((view: AttachmentView) => unknown) | undefined) {
  attachmentViewHost = write;
}

/// Sets inline or strip in every composer and sent message, and asks the host to persist it. Look only; no draft or message changes.
export function setAttachmentView(view: AttachmentView) {
  attachment.set(view, attachmentViewHost);
}

/// Display the selection immediately. A host snapshot supersedes pending replies, and
/// a refusal rolls back to the last accepted selection, even if writes settled out of order.
function composerChoice<K extends "attachmentView" | "followUpMode">(key: K) {
  type Choice = ComposerSettings[K];
  let confirmed = current[key];
  let sequence = 0;
  let confirmedWrite = 0;
  let pendingWrite = 0;
  return {
    confirm(value: Choice) {
      confirmed = value;
      confirmedWrite = ++sequence;
      pendingWrite = 0;
    },
    set(value: Choice, host?: (value: Choice) => unknown) {
      if (!host) {
        setComposerSettings({ [key]: value });
        return;
      }
      const write = ++sequence;
      pendingWrite = write;
      publishComposerSettings({ [key]: value });
      const settle = (accepted: boolean) => {
        if (accepted && write > confirmedWrite) {
          confirmed = value;
          confirmedWrite = write;
        }
        if (pendingWrite === write) pendingWrite = 0;
        if (!pendingWrite) publishComposerSettings({ [key]: confirmed });
      };
      try {
        void Promise.resolve(host(value)).then(
          () => settle(true),
          () => settle(false),
        );
      } catch {
        settle(false);
      }
    },
  };
}

/// Shows or hides a composer control everywhere and asks the host to persist it.
export function showComposerControl(key: "showContextUsage" | "showDictation", show: boolean) {
  setComposerSettings({ [key]: show });
  composerHost?.(key === "showDictation" ? "pane.showDictation" : "pane.showContextUsage", show);
}

/// Sets whether sending scrolls to the latest row and asks the host to persist it. The page updates at once so the menu is current while the write is in flight.
export function setScrollToBottomOnSend(show: boolean) {
  const write = ++scrollWrite;
  publishComposerSettings({ scrollToBottomOnSend: show });
  if (!composerHost) {
    confirmedScrollToBottomOnSend = show;
    return;
  }
  let result: unknown;
  try {
    result = composerHost("pane.setScrollToBottomOnSend", show);
  } catch {
    if (write === scrollWrite) publishComposerSettings({ scrollToBottomOnSend: confirmedScrollToBottomOnSend });
    return;
  }
  void Promise.resolve(result).then(
    () => {
      if (write === scrollWrite) confirmedScrollToBottomOnSend = show;
    },
    () => {
      if (write === scrollWrite) publishComposerSettings({ scrollToBottomOnSend: confirmedScrollToBottomOnSend });
    },
  );
}

/// Host write of `agentPane.composerRing` (`pane.setComposerRing {ring}`).
let composerRingHost: ((ring: ComposerRing) => unknown) | undefined;

/// App's route to the host; with none (gallery, test) the choice stays in the page.
export function registerComposerRingHost(write: ((ring: ComposerRing) => unknown) | undefined) {
  composerRingHost = write;
}

/// Sets the ring to context or plan limits everywhere and asks the host to persist it. Applies at once and stays even if the write fails (older host): it is only a look and the host's next value wins.
export function setComposerRing(ring: ComposerRing) {
  setComposerSettings({ composerRing: ring });
  try {
    void Promise.resolve(composerRingHost?.(ring)).catch(() => undefined);
  } catch {
    // The page keeps its choice (above).
  }
}

/// Host write of `agentPane.dictationSource` (`pane.setDictationSource {source}`).
let dictationSourceHost: ((source: DictationSource) => unknown) | undefined;

/// App's route to the host; with none (gallery, test) the choice stays in the page.
export function registerDictationSourceHost(write: ((source: DictationSource) => unknown) | undefined) {
  dictationSourceHost = write;
}

/// Sets what every mic dictates with and asks the host to persist it. Applies at once like the ring; the host's next value wins.
export function setDictationSource(source: DictationSource) {
  setComposerSettings({ dictationSource: source });
  try {
    void Promise.resolve(dictationSourceHost?.(source)).catch(() => undefined);
  } catch {
    // The page keeps its choice (above).
  }
}

/// Host write of `agentPane.followUpMode` (`pane.setFollowUpMode {mode}`).
let followUpModeHost: ((mode: FollowUpMode) => unknown) | undefined;

/// App's route to the host; with none (gallery, test) the choice stays in the page.
export function registerFollowUpModeHost(write: ((mode: FollowUpMode) => unknown) | undefined) {
  followUpModeHost = write;
}

/// Sets whether Return mid-turn steers or queues in every composer.
export function setFollowUpMode(mode: FollowUpMode) {
  followUp.set(mode, followUpModeHost);
}
