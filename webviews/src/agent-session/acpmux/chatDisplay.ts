// The chat's look (plans/cmux-next/chat-display-settings-DESIGN.md, user 2026-10-20: "make almost
// everything configurable in markdown viewer to be configurable in the [chat]... like max width,
// fonts, ... code fonts configurable separately"). The host pushes a `display` event: a flat map of
// accepted cmux.json keys (`agentPane.display.*` plus the Markdown viewer keys the chat follows;
// Swift CmuxNextSettings AgentPaneDisplaySetting). This module resolves them, sets the CSS variables
// (conversation/conversation.css) and gives the row estimator (model.ts) the same metrics.
//
// Resolution: the chat's own key, else the viewer's for font preset, code font and code size, else
// the default. Sizes and width never follow the viewer, so an upgrade can't move anyone's chat.
// Code follows the terminal font (`--cmux-diff-code-font-family`) unless a code font is set.
import { COMPACT_SHORT_TURNS_KEY, setCompactShortTurns } from "./conversation/compactShortTurns";
import {
  DEFAULT_RAIL_SHOW,
  isRailShow,
  RAIL_CONTROL_KEY,
  RAIL_SHOW_KEY,
  type RailShow,
} from "./threadMinimap/railShow";
import { useSyncExternalStore } from "react";
import { LABS_AUTO_CLOUD_KEY, setAutoCloudLab } from "./autoCloudLab";
import type { SessionInfoPlacement } from "./session-info/sessionInfoModel";
import {
  defaultDetailOf,
  presentationOfDetail,
  transcriptViewOfDetail,
  type ChatDetail,
  type Presentation,
  type TranscriptView,
} from "./chatDetail";
import { configureSenderIconLook } from "./subagents/senderIconLook";
import { HARNESS_PLACEMENT_KEY, harnessPlacement, type HarnessPlacement } from "../../ui/harnessPlacement";
import { experimentArm, isArm } from "../../experiments/experiment";
import { readingLook, readingLookValues } from "./readingLook.experiment";
import {
  HIGH_CONTRAST_CHAT_VARIABLES,
  highContrastLook,
  highContrastLookValues,
  type HighContrastChatVariable,
} from "./highContrastLook.experiment";
import { threadMinimapLayout } from "./threadMinimap/layout.experiment";
import {
  CHAT_UI_FONT_KEY,
  chatUiFontVariables,
  chatUiMeasureStack,
  DEFAULT_CHAT_UI_FONT,
  isChatUiFont,
  loadChatUiFont,
  type ChatUiFont,
} from "./chatUiFont";
import {
  applyChatFontFaces,
  CHAT_FONT_FACES_KEY,
  chatFontFacesKey,
  measurableStack,
  quoteFamilyStack,
  declaresFirstFamily,
  resolveChatFontFaces,
} from "./chatFontFaces";
import { configureStatusVerbs } from "./statusVerbs";
import { configureLiveLineTokens } from "./conversation/liveLineTokens";
import { hiddenSessionInfoSections, type PickableSessionInfoSection } from "./session-info/shownSections";
import { configureKeyStyle } from "../../ui/keyStyle";
import { configureChatLayout } from "./chatLayout";
import { configureThinkingLook } from "./conversation/thinkingLook";
import { configureStreamingStyle } from "./conversation/streamingStyle";
import { isUnreadBannerMode, type UnreadBannerMode } from "./conversation/unreadState";
import {
  DEFAULT_RESOLVED_TRANSCRIPT_LOOK,
  gapScaleOf,
  resolveTranscriptLook,
  transcriptLookAttributes,
  transcriptLookDisplayFallbacks,
  transcriptLookVariables,
  transcriptPartType,
  transcriptPartTypeFromTokens,
  type ResolvedTranscriptLook,
  type TranscriptPartType,
} from "./conversation/transcriptLook";

/// An arm of the thread minimap experiment (`off`, `full`, `compact`, ...).
export type ThreadMinimapArm = keyof typeof threadMinimapLayout.arms;

export type ChatFontPreset = "system" | "serif" | "mono";
/// Chat font keys: `markdown` follows the Markdown viewer's font.
export type ChatFontChoice = ChatFontPreset | "markdown";
/// A Session Info chip value a cmux.json may still hold (Left, Right, Off). The header no longer draws
/// a machine · folder label (Leo, 2026-10-26: "i thought we said to remove this?"), so no value draws
/// one; Session Info's Environment says where a chat runs.
export type EnvironmentPlacement = "left" | "right" | "off";

export interface ChatDisplay {
  /** Null keeps the existing Debug placement until an ordinary preference is saved. */
  harnessPlacement: HarnessPlacement | null;
  managedHarnessPlacement: HarnessPlacement | null;
  /// The column's cap in px; `fullWidth` fills the pane instead.
  width: number;
  fullWidth: boolean;
  font: ChatFontPreset;
  /// The whole chat's face (chatUiFont.ts): `--font-ui`, which the System preset's text follows.
  uiFont: ChatUiFont;
  /// A font pack's interface family (UI_FAMILY_KEY); wins over `uiFont`; null for none.
  uiFamily: string | null;
  /// A font pack's family for agent reply prose (PROSE_FAMILY_KEY); wins over `font` there only; null for none.
  proseFamily: string | null;
  /// A font pack's weight for the chat's text that draws at the normal weight (UI_WEIGHT_KEY, 100 to
  /// 900), or null for the face's normal. Bold, headings and controls with a weight keep theirs.
  uiWeight: number | null;
  /// The weight of the agent's reply prose (PROSE_WEIGHT_KEY), or null to follow `uiWeight`.
  proseWeight: number | null;
  /// The reply prose's size as a share of `fontSize` (PROSE_SCALE_KEY, 0.8 to 1.4), or null for 1:
  /// a pack matches its face's x-height to a reference with it. Code, tables and chrome keep theirs.
  proseScale: number | null;
  fontSize: number;
  /// Unitless, times `fontSize`.
  lineHeight: number;
  /// A CSS font family, or null for the terminal font.
  codeFamily: string | null;
  /// Code as a share of text size, or null for the chat's own sizes (13px inline, 12px blocks at 14px text).
  codeScale: number | null;
  /// False when the code family is a font pack's own face (first family in the faces map): code then
  /// draws without ligatures so `=>` and `===` read as typed. An installed font keeps its ligatures.
  codeLigatures: boolean;
  /// Where open Session Info goes (session-info/SessionInfo.tsx): `overlay` (default) floats in the
  /// right gutter so it never reflows the chat (Leo, 2026-10-20), pushing the chat aside only when the
  /// gutter lacks room, never lying over text (Leo, 2026-10-21); `push` always moves the chat aside;
  /// `inline` is a band atop the transcript (sessionInfoModel.ts). Not a look: Reset leaves it.
  sessionInfo: SessionInfoPlacement;
  /// The prompt rail edge; its context menu writes the same saved setting.
  railSide: "left" | "right";
  /// cmux's Minimal Mode (`sidebar.minimal`), which the chat follows: another agent's message reads as
  /// one line until opened (IncomingMessageCard.tsx; Leo 2026-10-24: "in minimal mode ... one line is
  /// kind of enough sometimes for the ... preview of the message"). Not a look: Reset leaves it.
  minimal: boolean;
  /// The saved Session Info chip setting (EnvironmentPlacement), kept for compatibility; draws nothing.
  environmentPlacement: EnvironmentPlacement;
  /// The transcript's look (conversation/transcriptLook.ts). Part of the measured look: bubble padding, share and gaps move rows.
  transcriptLook: ResolvedTranscriptLook;
  /// Agent reply prose apart from the chat's text (the look's `reply.font`, `reply.fontSize`; Claude's replies are serif): null for the chat's own.
  replyFont: ChatFontPreset | null;
  replyFontSize: number | null;
  /// The person's prompts apart from the chat's text (`userMessage.font`, `userMessage.fontSize`).
  promptFont: ChatFontPreset | null;
  promptFontSize: number | null;
}

/// Settings > Agent Chat > Session Info (Swift AgentPaneDisplaySettingsSchema has the same row).
/// The host maps a value saved under the old key to this one (Swift RenamedSettingKeys).
export const SESSION_INFO_PLACEMENT_KEY = "agentPane.display.sessionInfo.placement";
/// A saved Session Info placement; anything else is `overlay`.
export const sessionInfoPlacementOf = (value: unknown): SessionInfoPlacement =>
  value === "push" || value === "inline" ? value : "overlay";
export const RAIL_SIDE_KEY = "agentPane.display.rail.side";
/// Settings > Agent Chat: the machine · folder chip's placement.
export const ENVIRONMENT_PLACEMENT_KEY = "agentPane.display.environment.placement";
/// cmux's Minimal Mode, sent with the chat's keys (Swift AgentPaneDisplaySetting).
export const MINIMAL_MODE_KEY = "sidebar.minimal";
/// Settings > Agent Chat > VS Code Minimap (chatMinimap/ChatMinimap.tsx), off by default. Not in
/// ChatDisplay: toggling it must not re-measure rows.
export const CHAT_MINIMAP_KEY = "agentPane.display.vscodeMinimap";
/// Settings > Agent Chat > Status Pills in All Chats (newtab/AllChatsList.tsx ChatStatusPill), off by
/// default: a taste prototype (Taste Board #19). Not in ChatDisplay.
export const CHAT_LIST_STATUS_PILLS_KEY = "agentPane.display.chatListStatusPills";
/// Settings > Agent Chat > Header Path, off by default (Taste Board #20): the header title as one
/// monospace path, `repo / branch / title` (header/ThreadTitle.tsx). Off, the plain title. Not in ChatDisplay.
export const HEADER_BREADCRUMB_KEY = "agentPane.display.headerBreadcrumb";
/// Settings > Agent Chat > Subagent Of in Header, off by default: a subagent's own pane says whose it is,
/// "Subagent of <chat>" muted beside its name in the header (subagents/subagentPanes.ts `paneHeading`; Leo,
/// 2026-11-22: "it is prob ok to somehow denote the \"subagent of\"... at the top i feel like"). Off, the
/// header names the subagent alone. Not part of ChatDisplay: switching it measures no row again.
export const SUBAGENT_OF_KEY = "agentPane.display.subagentOf";
/// Settings > Agent Chat > Tuck Away Running Tray, off by default: the hat over the composer
/// (subagents/SubagentTray.tsx) tucks to a chevron at the composer's top middle, shown on hover
/// (subagents/TrayPullTab.tsx; Leo, 2026-11-04: "what if you wanted to collapse that one line?"). The
/// hat's chevron, palette, CLI and MCP write the same key. Not in ChatDisplay.
export const TRAY_TUCKED_KEY = "agentPane.display.trayTucked";
/// Settings > Agent Chat > Pop In Sent Prompts, off by default: a sent prompt pops in and settles
/// (conversation.css SEND-POP); on, the root carries `data-send-pop="claude"`, the rule's gate. Off
/// because Leo, 2026-11-22: "hm im not necessarily sure if people will be wanting to do the send pop by
/// default". Not in ChatDisplay.
export const SEND_POP_KEY = "agentPane.display.sendPop";
/// A sent prompt scrolls to the transcript's top, with room under it for the reply (off by default;
/// Leo, cmux#56827: "sent message scrolls to top"). Read by VirtualTranscript's room under the rows.
export const SEND_SCROLLS_TO_TOP_KEY = "agentPane.display.sendScrollsToTop";
/// Settings > Agent Chat > Running Tray Handle, middle by default: where on the composer's top edge the
/// tuck chevron and pull tab sit (subagents/TrayPullTab.tsx; Leo, 2026-11-04: "I also wonder if we'd
/// want the grabber/dogear/whatever design thing on maybe the left… or the right…"). Not in ChatDisplay.
export const TRAY_HANDLE_KEY = "agentPane.display.trayHandle";
export type TrayHandleSide = "left" | "middle" | "right";
/// Settings > Agent Chat > Unread Banner, off by default (Lawrence, 2026-11-11 standup: the "where you
/// left off" arrow "I don't think that's good", match Codex): the floating "3 new turns since 3:42"
/// banner while the "New" line is off screen (conversation/SinceDivider.tsx UnreadBanner; Leo,
/// 2026-11-10: "you can have the collapsed view. You can have the expanded view. You can have, like,
/// right click to just hide it completely"). Its chevron and both right-click menus write it. Not in ChatDisplay.
export const UNREAD_BANNER_KEY = "agentPane.display.unreadBanner";
/// Settings > Agent Chat > Chat Minimap (Swift AgentPaneDisplaySettingsSchema has the same row).
export const MINIMAP_KEY = "agentPane.display.minimap";
/// Settings > Updates > Show Feature Tips (featureTips.tsx), off unless true. Sent with the chat's keys
/// (Swift AgentPaneDisplaySetting.followedAppPaths). Not in ChatDisplay.
export const FEATURE_TIPS_KEY = "updates.showFeatureTips";
/// AutoCloud (autoCloud.ts): hidden in cmux-next.json, off unless true. Sent with the chat's keys
/// (Swift AgentPaneDisplaySetting.followedAppPaths). Not in ChatDisplay.
export const AUTO_CLOUD_KEY = "cloud.autoCloud";
/// The AutoCloud feature flag (autoCloudLab.ts, Labs, default off): off, AutoCloud is gated for launch and AUTO_CLOUD_KEY counts as off.
export { LABS_AUTO_CLOUD_KEY };
/// Settings > Cloud > Default Image: the environment a new Cloud chat starts from, "auto" (default) or
/// an id (chatCloudEnvironment.ts). Sent with the chat's keys (Swift AgentPaneDisplaySetting.followedAppPaths).
/// Not in ChatDisplay.
export const DEFAULT_IMAGE_KEY = "cloud.defaultImage";
/// A Cloud environment id, as the cmux platform makes them.
const CLOUD_ENVIRONMENT_ID = /^d?env_[0-9a-f]{24}$/;
/// cmux-next.json only: command rules and presets naming background commands in the running tray
/// (session-info/commandLabelSettings.ts; Swift CommandLabelsSetting). Not in ChatDisplay.
export const COMMAND_LABELS_KEY = "agentPane.display.commandLabels";
/// Settings > Agent Chat > Prompt Coach, on unless false: after a chat that took several corrections,
/// a card shows how the first prompt could have said it at once (conversation/PromptCoachCard.tsx).
/// Off, the page asks acpmux for no rewrite and draws no card. Not in ChatDisplay.
export const PROMPT_COACH_KEY = "agentPane.display.promptCoach";
/// Settings > Agent Chat > Environment Card, off by default: a floating top-right card with changes,
/// branch or worktree, Commit or push and Create PR (session-info/EnvironmentCard.tsx), after the Codex
/// app's Environment panel. A look turns it on. Not in ChatDisplay.
export const ENVIRONMENT_CARD_KEY = "agentPane.display.environmentCard";
/// Settings > Agent Chat > Changes Pill, off by default: "1 file changed +2 -2" over the composer
/// (session-info/EnvironmentCard.tsx ChangesPill); opens the diff beside the chat. Not in ChatDisplay.
export const CHANGES_PILL_KEY = "agentPane.display.changesPill";
/// Settings > Agent Chat > Floating Turn Preview, off by default and the person's alone (an agent can't
/// set it): the floating Preview window of the chat's newest turn frame (liveFrames/FramesDock.tsx).
/// Off, the chat draws no window and never asks acpmux for a frame (issue 73995: it opened by itself
/// over the chat with a picture of the cmux window). Not in ChatDisplay.
export const FRAMES_PREVIEW_KEY = "agentPane.display.framesPreview";
/// Settings > Agent Chat > Model Logo in Composer (modelChipIcon.ts), on unless false; the model chip's
/// right-click writes it. Agent page storage ends with the launch (AgentPaneView.sharedDataStore,
/// off-the-record profile), so a pick kept only there was lost on restart (Leo, 2026-11-14: "if i picked
/// the claude style composer it should remember it after restart instead of always only going to the
/// codex mode"). Not in ChatDisplay.
export const MODEL_CHIP_ICON_KEY = "agentPane.display.modelChipIcon";
/// Settings > Agent Chat > Queue Prompts During a Turn (queueing.ts), on unless false; a queued row's
/// menu and the composer's button row write it. Not in ChatDisplay.
export const QUEUEING_KEY = "agentPane.display.queueing";
/// The model picker's harness tab order (modelPickerOrder.ts), written by a drag on the rail. Not in ChatDisplay.
export const MODEL_PICKER_ORDER_KEY = "agentPane.display.modelPickerOrder";
/// Settings > Agent Chat > Model Picker Style: what the model chip opens (ModelPicker.tsx). "list"
/// (default): on a New Tab or harness-switchable chat, the harness rail and model columns. "menu": the
/// compact menu (QuickModelMenu.tsx) with the harness's models, Effort submenu and Fast mode, after the
/// Claude Code app. A look turns it on. Not in ChatDisplay.
export const MODEL_PICKER_STYLE_KEY = "agentPane.display.modelPickerStyle";
export type ModelPickerStyle = "list" | "menu";
/// Settings > Agent Chat > Only This Chat's Agent Updates (harnessUpdateList.ts `ownOnly`): the model
/// menus' update footer offers only the chat's own agent CLI, like a one-agent app (customize-app-profiles).
/// Off by default: every outdated CLI (Leo 2026-11-12, ask-3fdf0982ec). A look turns it on. Not in ChatDisplay.
export const OWN_HARNESS_UPDATES_KEY = "agentPane.display.ownHarnessUpdatesOnly";
/// Settings > Agent Chat > Model Menu Search Field (QuickModelMenu.tsx `searchField`): "always"
/// (default) the field on top; "typed" only once a key is typed, a plain list otherwise (codex-app
/// reference; customize-app-profiles); "long" past 8 models or once typed. A look sets it. Not in ChatDisplay.
export const MODEL_MENU_SEARCH_FIELD_KEY = "agentPane.display.modelMenu.searchField";
export type ModelMenuSearchField = "always" | "typed" | "long";
/// Settings > Agent Chat > Account Row in Model Menu (ComposerPickers.tsx `quickAccount`): on by
/// default; off, the compact menu has no Account row, as in the codex-app reference. A look turns it off. Not in ChatDisplay.
export const MODEL_MENU_ACCOUNT_ROW_KEY = "agentPane.display.modelMenu.accountRow";
/// Viewer picks the page makes and the host keeps (`pane.setDisplay`): owning modules read them with
/// `pickedDisplayValue` and follow `subscribeChatDisplay`.
const PICKED_KEYS = [MODEL_CHIP_ICON_KEY, QUEUEING_KEY, MODEL_PICKER_ORDER_KEY] as const;

/// A font pack's families (a community typography theme; Swift AgentPaneDisplaySetting sends them with the chat's keys): a CSS family or comma stack, unquoted.
/// The interface family wins over the Interface Font (`--font-ui`, chatUiFont.ts); the prose family over the Chat Font for agent replies only (`--cv-reply-font`, conversation.css).
/// Faces come in `CHAT_FONT_FACES_KEY` (chatFontFaces.ts). Not in CHAT_DISPLAY: the popover's Reset leaves them to the pack.
export const UI_FAMILY_KEY = "agentPane.display.font.uiFamily";
export const PROSE_FAMILY_KEY = "agentPane.display.font.proseFamily";
export { CHAT_FONT_FACES_KEY };
/// A font pack's weights and reply size (Swift AgentPaneDisplaySettingsSchema has the same rows), not
/// in CHAT_DISPLAY either. A pack's face differs from the reference look it copies in stroke and
/// x-height, so the pack sets the interface weight (`--cv-ui-weight`, conversation.css `:root`), the
/// reply prose's weight (`--cv-reply-weight`) and the reply prose's size as a share of the chat's
/// (`--cv-reply-font-size`, `.cv-reply`). The Claude look: its sans at 430, replies at 1.095, for the
/// reference's 0.540 em x-height.
export const UI_WEIGHT_KEY = "agentPane.display.font.uiWeight";
export const PROSE_WEIGHT_KEY = "agentPane.display.font.proseWeight";
export const PROSE_SCALE_KEY = "agentPane.display.font.proseScale";
/// What the page clamps a pack's values to.
export const FONT_WEIGHT_RANGE = { min: 100, max: 900 } as const;
export const PROSE_SCALE_RANGE = { min: 0.8, max: 1.4 } as const;

/// Settings > Agent Chat > Chat Detail (chatDetail.ts, conversation/chatDetailChoice.ts): the detail level of a chat without its own.
/// The old Presentation and Transcript View keys still read (defaultDetailOf). Not in ChatDisplay: a switch doesn't re-measure rows.
export {
  DETAIL_KEY,
  TRANSCRIPT_VIEW_KEY,
  TRANSCRIPT_VIEWS,
  isTranscriptView,
  PRESENTATION_KEY,
  PRESENTATIONS,
  isPresentation,
  type TranscriptView,
  type Presentation,
  type ChatDetail,
} from "./chatDetail";

/// Settings > Agent Chat > Working Status Verbs. Mode defaults to `thinking`; `rotate` uses per-turn -ing verbs; `custom` reads the comma list in `STATUS_VERB_CUSTOM_KEY`.
export const STATUS_VERB_MODE_KEY = "agentPane.display.statusVerbs.mode";
export const STATUS_VERB_CUSTOM_KEY = "agentPane.display.statusVerbs.custom";

/// Each option's cmux.json key, range and default; mirrors the Swift AgentPaneDisplaySettingsSchema.
export const CHAT_DISPLAY = {
  width: { key: "agentPane.display.width", min: 480, max: 4000, step: 10, fallback: 800 },
  fullWidth: { key: "agentPane.display.fullWidth", fallback: false },
  font: { key: "agentPane.display.font.preset", fallback: "markdown" as ChatFontChoice },
  fontSize: { key: "agentPane.display.font.size", min: 10, max: 28, step: 1, fallback: 14 },
  lineHeight: { key: "agentPane.display.font.lineHeight", min: 1.2, max: 2.4, step: 0.05, fallback: 1.625 },
  codeFamily: { key: "agentPane.display.code.family" },
  codeScale: { key: "agentPane.display.code.scale", min: 0.6, max: 1.25, step: 0.025, fallback: 0.875 },
} as const;
export type ChatDisplayOption = keyof typeof CHAT_DISPLAY;

/// The Markdown viewer keys the chat follows when its own is unset.
export const MARKDOWN_FOLLOWED = {
  font: "markdown.font.preset",
  codeFamily: "markdown.code.family",
  codeScale: "markdown.code.scale",
} as const;

export const DEFAULT_CHAT_DISPLAY: ChatDisplay = {
  harnessPlacement: null,
  managedHarnessPlacement: null,
  width: CHAT_DISPLAY.width.fallback,
  fullWidth: false,
  font: "system",
  uiFont: DEFAULT_CHAT_UI_FONT,
  uiFamily: null,
  proseFamily: null,
  uiWeight: null,
  proseWeight: null,
  proseScale: null,
  fontSize: CHAT_DISPLAY.fontSize.fallback,
  lineHeight: CHAT_DISPLAY.lineHeight.fallback,
  codeFamily: null,
  codeScale: null,
  codeLigatures: true,
  sessionInfo: "overlay",
  railSide: "left",
  minimal: false,
  environmentPlacement: "left",
  transcriptLook: DEFAULT_RESOLVED_TRANSCRIPT_LOOK,
  replyFont: null,
  replyFontSize: null,
  promptFont: null,
  promptFontSize: null,
};

/// The body font stacks, as the Markdown viewer's presets (pages/markdown/settings.ts).
const FONT_STACKS: Record<ChatFontPreset, string> = {
  system: "var(--font-ui)",
  serif: '"New York", ui-serif, "Iowan Old Style", Georgia, serif',
  mono: "var(--cv-mono)",
};
/// What the estimator's canvas measures each preset as (a canvas can't read CSS variables).
const MEASURE_STACKS: Record<ChatFontPreset, string> = {
  system: "-apple-system, BlinkMacSystemFont, system-ui, sans-serif",
  serif: '"New York", Georgia, serif',
  mono: '"SF Mono", Menlo, monospace',
};

type Values = Record<string, unknown>;
const isPreset = (value: unknown): value is ChatFontPreset =>
  value === "system" || value === "serif" || value === "mono";
const isEnvironmentPlacement = (value: unknown): value is EnvironmentPlacement =>
  value === "left" || value === "right" || value === "off";
const number = (value: unknown, range: { min: number; max: number }): number | null =>
  typeof value === "number" && Number.isFinite(value) ? Math.min(range.max, Math.max(range.min, value)) : null;
/// The person's own width (named or px), or null so a look's width stands in.
function transcriptWidth(value: unknown): number | null {
  switch (value) {
    case "narrow":
      return 640;
    case "medium":
      return CHAT_DISPLAY.width.fallback;
    case "wide":
      return 960;
    default:
      return number(value, CHAT_DISPLAY.width);
  }
}

/// A font weight: a whole number clamped to FONT_WEIGHT_RANGE; anything but a finite number is
/// none (the face's normal).
const weight = (value: unknown): number | null => {
  const clamped = number(value, FONT_WEIGHT_RANGE);
  return clamped === null ? null : Math.round(clamped);
};
/// The reply prose's scale, clamped to PROSE_SCALE_RANGE in thousandths; exactly 1 is no scale.
const proseScale = (value: unknown): number | null => {
  const clamped = number(value, PROSE_SCALE_RANGE);
  if (clamped === null) return null;
  const rounded = Math.round(clamped * 1000) / 1000;
  return rounded === 1 ? null : rounded;
};
/// A font family name safe to put in a CSS value: no quotes, braces or semicolons.
const family = (value: unknown): string | null => {
  if (typeof value !== "string") return null;
  const trimmed = value.trim();
  if (!trimmed || /[;{}"\\<>]/.test(trimmed)) return null;
  return trimmed;
};

/// The Chat Minimap key's arm, or null to let the experiment decide. The key was once an on/off toggle: `true` meant the full map, and off (like no value now) left it to the experiment. Swift reads it the same (AgentPaneDisplaySettingsSchema `pageValue`).
export function resolveThreadMinimapArm(raw: unknown): ThreadMinimapArm | null {
  const value = raw && typeof raw === "object" && !Array.isArray(raw) ? (raw as Values)[MINIMAP_KEY] : undefined;
  const arm = value === true ? "full" : value;
  return isArm(threadMinimapLayout, arm) ? arm : null;
}

/// The host's map (or anything else: the defaults).
export function resolveChatDisplay(raw: unknown): ChatDisplay {
  const values = (raw && typeof raw === "object" && !Array.isArray(raw) ? raw : {}) as Values;
  // The look's width, font and sizes replace the defaults; the person's own key still wins (even an explicit `markdown` font).
  const transcriptLook = resolveTranscriptLook(values);
  const lookFallback = transcriptLookDisplayFallbacks(transcriptLook);
  const own = values[CHAT_DISPLAY.font.key];
  const font = isPreset(own)
    ? own
    : own !== "markdown" && lookFallback.font
      ? lookFallback.font
      : isPreset(values[MARKDOWN_FOLLOWED.font])
        ? (values[MARKDOWN_FOLLOWED.font] as ChatFontPreset)
        : "system";
  const codeFamily = family(values[CHAT_DISPLAY.codeFamily.key]) ?? family(values[MARKDOWN_FOLLOWED.codeFamily]);
  // Reply and prompt face and size: the person's tokens, else the look's, unless the person set the chat's font or size (then that wins over the look).
  const partType = transcriptPartType(transcriptLook);
  const partFromTokens = transcriptPartTypeFromTokens(values);
  const ownFont = isPreset(own) || own === "markdown";
  const ownSize = number(values[CHAT_DISPLAY.fontSize.key], CHAT_DISPLAY.fontSize) !== null;
  const part = <K extends keyof TranscriptPartType>(key: K, personSet: boolean) =>
    (partFromTokens[key] || !personSet ? partType[key] : undefined) ?? null;
  return {
    harnessPlacement: harnessPlacement(values[HARNESS_PLACEMENT_KEY]),
    managedHarnessPlacement: harnessPlacement(values[`${HARNESS_PLACEMENT_KEY}.managed`]),
    width: transcriptWidth(values[CHAT_DISPLAY.width.key]) ?? lookFallback.width ?? DEFAULT_CHAT_DISPLAY.width,
    fullWidth: values[CHAT_DISPLAY.fullWidth.key] === true,
    font,
    uiFont: isChatUiFont(values[CHAT_UI_FONT_KEY]) ? values[CHAT_UI_FONT_KEY] : DEFAULT_CHAT_UI_FONT,
    uiFamily: family(values[UI_FAMILY_KEY]),
    proseFamily: family(values[PROSE_FAMILY_KEY]),
    uiWeight: weight(values[UI_WEIGHT_KEY]),
    proseWeight: weight(values[PROSE_WEIGHT_KEY]),
    proseScale: proseScale(values[PROSE_SCALE_KEY]),
    fontSize:
      number(values[CHAT_DISPLAY.fontSize.key], CHAT_DISPLAY.fontSize) ??
      lookFallback.fontSize ??
      DEFAULT_CHAT_DISPLAY.fontSize,
    lineHeight:
      number(values[CHAT_DISPLAY.lineHeight.key], CHAT_DISPLAY.lineHeight) ??
      lookFallback.lineHeight ??
      DEFAULT_CHAT_DISPLAY.lineHeight,
    codeFamily,
    codeScale:
      number(values[CHAT_DISPLAY.codeScale.key], CHAT_DISPLAY.codeScale) ??
      number(values[MARKDOWN_FOLLOWED.codeScale], CHAT_DISPLAY.codeScale),
    codeLigatures: !declaresFirstFamily(values[CHAT_FONT_FACES_KEY], codeFamily),
    sessionInfo: sessionInfoPlacementOf(values[SESSION_INFO_PLACEMENT_KEY]),
    railSide: values[RAIL_SIDE_KEY] === "right" ? "right" : "left",
    minimal: values[MINIMAL_MODE_KEY] === true,
    environmentPlacement: isEnvironmentPlacement(values[ENVIRONMENT_PLACEMENT_KEY])
      ? values[ENVIRONMENT_PLACEMENT_KEY]
      : DEFAULT_CHAT_DISPLAY.environmentPlacement,
    transcriptLook,
    replyFont: part("replyFont", ownFont),
    replyFontSize: part("replyFontSize", ownSize),
    promptFont: part("promptFont", ownFont),
    promptFontSize: part("promptFontSize", ownSize),
  };
}

/// One part of the transcript's text as the estimator measures it.
export interface PartMetrics {
  measureFont: string;
  lineHeight: number;
}

/// Sizes the conversation draws at, in px, for the estimator and CSS.
export interface ChatMetrics {
  /// The canvas font the estimator measures prose with.
  measureFont: string;
  /// Canvas font of agent replies: `measureFont` unless a pack's prose family, weight or scale, or the look's reply face or size, is set.
  replyMeasureFont: string;
  /// Reply and prompt canvas font and line: the chat's unless the look sets its own (`reply.*`, `userMessage.font*`). model.ts measures each row kind with its own.
  reply: PartMetrics;
  prompt: PartMetrics;
  lineHeight: number;
  /// A reply's prose size in px: the look's reply size (else the drawn size) times the pack's scale, in quarter pixels.
  replyFontSize: number;
  inlineCodeSize: number;
  blockCodeSize: number;
  /// A code block line (20px at 12px code).
  codeLineHeight: number;
  /// A monospace cell (7.3px at 12px code).
  codeCharWidth: number;
}

const round = (value: number) => Math.round(value * 100) / 100;

/// The chat's text scale (host `--cmux-chat-text-scale`, Typography+PageDensity.swift): Default's at and below Default, so Compact draws like Default (user 2026-11-16: "make it so compact and default density have
/// same size of both imessage and chat trajectory"), the page's above it; Text Size grows it at every density.
/// 1 without the host's value (gallery, tests). The person's own font size is stored and drawn as is.
const readDensityTextScale = (): number => {
  if (typeof document === "undefined") return 1;
  const parsed = Number.parseFloat(document.documentElement?.style?.getPropertyValue?.("--cmux-chat-text-scale") ?? "");
  return Number.isFinite(parsed) && parsed > 0 ? parsed : 1;
};
let densityTextScale = readDensityTextScale();

/// The chat's drawn font size: the person's, at the density's text scale, in quarter pixels.
export const drawnFontSize = (display: ChatDisplay, scale: number = densityTextScale): number =>
  drawnSize(display.fontSize, scale);
const drawnSize = (size: number, scale: number): number => Math.round(size * scale * 4) / 4;

export function chatMetrics(display: ChatDisplay, density: number = densityTextScale): ChatMetrics {
  const fontSize = drawnFontSize(display, density);
  const scale = fontSize / DEFAULT_CHAT_DISPLAY.fontSize;
  const inline = display.codeScale === null ? 13 * scale : fontSize * display.codeScale;
  const block = display.codeScale === null ? 12 * scale : fontSize * display.codeScale;
  // The System preset's text is the interface font.
  const stack =
    display.font === "system" ? chatUiMeasureStack(display.uiFont, display.uiFamily) : MEASURE_STACKS[display.font];
  // A reply in a pack's prose family falls back to the chat's font (`--cv-reply-font`); the family counts once its face loads.
  const prose = display.proseFamily ? measurableStack(display.proseFamily) : "";
  const faceStack = (face: ChatFontPreset | null) =>
    face === null
      ? stack
      : face === "system"
        ? chatUiMeasureStack(display.uiFont, display.uiFamily)
        : MEASURE_STACKS[face];
  const sized = (size: number | null) => (size === null ? fontSize : drawnSize(size, density));
  // The look's reply size (else the chat's) times a pack's scale, in quarter pixels as the drawn size is, so the canvas and the page round alike.
  const lookReplySize = sized(display.replyFontSize);
  const replySize =
    display.proseScale === null ? lookReplySize : Math.round(lookReplySize * display.proseScale * 4) / 4;
  // The canvas font shorthand takes a weight first; none is the face's normal, as before.
  const uiWeight = display.uiWeight === null ? "" : `${display.uiWeight} `;
  const replyWeight = display.proseWeight === null ? uiWeight : `${display.proseWeight} `;
  const replyStack = faceStack(display.replyFont);
  const replyMeasureFont = `${replyWeight}${replySize}px ${prose ? `${prose}, ${replyStack}` : replyStack}`;
  const promptSize = sized(display.promptFontSize);
  return {
    measureFont: `${uiWeight}${fontSize}px ${stack}`,
    replyMeasureFont,
    reply: { measureFont: replyMeasureFont, lineHeight: round(replySize * display.lineHeight) },
    prompt: {
      measureFont: `${uiWeight}${promptSize}px ${faceStack(display.promptFont)}`,
      lineHeight: round(promptSize * display.lineHeight),
    },
    lineHeight: round(fontSize * display.lineHeight),
    replyFontSize: replySize,
    inlineCodeSize: round(inline),
    blockCodeSize: round(block),
    codeLineHeight: round((block * 20) / 12),
    codeCharWidth: (block * 7.3) / 12,
  };
}

/// Code block size and line the chat sets (`--cv-codeblock-size`, `--cv-codeblock-line-height`), or null at default text size and code scale, where code keeps the page's (`--cmux-diff-font-size`, `--cmux-diff-line-height`). The diff card rows (conversation/editDiffBox.ts) draw and estimate with it.
export function chatCodeBlock(
  display: ChatDisplay = current,
  density: number = densityTextScale,
): { size: number; line: number } | null {
  if (
    drawnFontSize(display, density) === DEFAULT_CHAT_DISPLAY.fontSize &&
    display.codeScale === DEFAULT_CHAT_DISPLAY.codeScale
  )
    return null;
  const metrics = chatMetrics(display, density);
  return { size: metrics.blockCodeSize, line: metrics.codeLineHeight };
}

/// CSS variables for `display`; null removes the variable (stylesheet default).
export function chatDisplayVariables(
  display: ChatDisplay,
  density: number = densityTextScale,
): Record<string, string | null> {
  const metrics = chatMetrics(display, density);
  const code = chatCodeBlock(display, density);
  const fontSize = drawnFontSize(display, density);
  const isDefault = (key: keyof ChatDisplay) =>
    key === "fontSize" ? fontSize === DEFAULT_CHAT_DISPLAY.fontSize : display[key] === DEFAULT_CHAT_DISPLAY[key];
  const codeFont = display.codeFamily ? `${quoteFamily(display.codeFamily)}, var(--cv-mono-default)` : null;
  return {
    ...chatUiFontVariables(display.uiFont, display.uiFamily),
    "--cv-font": isDefault("font") ? null : FONT_STACKS[display.font],
    // Agent reply prose (conversation.css `.cv-reply`): the chat's font unless a pack or the look's `reply.font` sets one (pack family first, look face behind).
    "--cv-reply-font": display.proseFamily
      ? `${quoteFamilyStack(display.proseFamily)}, ${display.replyFont ? FONT_STACKS[display.replyFont] : "var(--cv-font)"}`
      : display.replyFont
        ? FONT_STACKS[display.replyFont]
        : null,
    // Designed spacing, as for a pack's interface family, whatever the Interface Font tracks.
    "--cv-reply-tracking": display.proseFamily || (display.replyFont && display.replyFont !== "system") ? "0px" : null,
    // The reply's own size and line (conversation.css `:root[data-transcript-reply-size] .cv-reply`).
    // A pack's scale multiplies it (the look's size, else the chat's).
    "--cv-reply-font-size": replySetApart(display) ? `${metrics.replyFontSize}px` : null,
    "--cv-reply-line-height": replySetApart(display) ? `${metrics.reply.lineHeight}px` : null,
    // A pack's weights: the page's root (conversation.css `:root`), and the reply's over it.
    "--cv-ui-weight": display.uiWeight === null ? null : String(display.uiWeight),
    "--cv-reply-weight": display.proseWeight === null ? null : String(display.proseWeight),
    // Prompt face, size and line (conversation.css `.cv-user__bubble`).
    "--cv-prompt-font": display.promptFont ? FONT_STACKS[display.promptFont] : null,
    "--cv-prompt-tracking": display.promptFont && display.promptFont !== "system" ? "0px" : null,
    "--cv-prompt-font-size": display.promptFontSize === null ? null : `${drawnSize(display.promptFontSize, density)}px`,
    "--cv-prompt-line-height": display.promptFontSize === null ? null : `${metrics.prompt.lineHeight}px`,
    // A pack's code face draws as typed (conversation.css `.cv-code`, `.cv-codeblock__body`).
    "--cv-code-ligatures": display.codeLigatures ? null : "none",
    "--cv-code-features": display.codeLigatures ? null : '"calt" 0, "liga" 0',
    "--cv-font-size": isDefault("fontSize") ? null : `${fontSize}px`,
    // New Tab applies density with zoom, so its prompt needs the unscaled preference.
    "--cv-base-font-size": display.fontSize === DEFAULT_CHAT_DISPLAY.fontSize ? null : `${display.fontSize}px`,
    "--cv-base-line-height":
      display.fontSize === DEFAULT_CHAT_DISPLAY.fontSize && isDefault("lineHeight")
        ? null
        : `${round(display.fontSize * display.lineHeight)}px`,
    "--cv-line-height": isDefault("fontSize") && isDefault("lineHeight") ? null : `${metrics.lineHeight}px`,
    "--cv-code-size": isDefault("fontSize") && isDefault("codeScale") ? null : `${metrics.inlineCodeSize}px`,
    "--cv-codeblock-size": code ? `${code.size}px` : null,
    "--cv-codeblock-line-height": code ? `${code.line}px` : null,
    "--cv-mono": codeFont,
    // The stylesheet default is the default width's column, so only another width or Full Width sets it; chatWidth.ts displayColumn mirrors this for the estimator.
    "--cv-column": display.fullWidth
      ? "100%"
      : isDefault("width")
        ? null
        : `clamp(calc(${Math.min(720, display.width)}px / var(--cmux-ui-scale, 1)), 100%, calc(${display.width}px / var(--cmux-ui-scale, 1)))`,
    // The look's primitives (conversation/transcriptLook.ts); all null for cmux.
    ...transcriptLookVariables(display.transcriptLook),
  };
}

/// Quotes a family name with spaces; generics and stacks stay as written.
const quoteFamily = (name: string) => (/[,\s]/.test(name) && !name.includes(",") ? `"${name}"` : name);

let current = DEFAULT_CHAT_DISPLAY;
let raw: Values = {};
let minimapOn = false;
let renderPipelineOn = false;
let statusPillsOn = false;
let headerBreadcrumbOn = false;
let subagentOfOn = false;
let sendScrollsToTopOn = false;
let trayTuckedOn = false;
let sendPopOn = false;
let trayHandle: TrayHandleSide = "middle";
let railShow: RailShow = DEFAULT_RAIL_SHOW;
let railControlOn = false;
let unreadBanner: UnreadBannerMode = "off";
let threadMinimapArm: ThreadMinimapArm | null = null;
let chatDetail: ChatDetail = "normal";
let featureTipsOn = false;
let autoCloudOn = false;
let autoCloudLab = false;
let defaultImage = "auto";
let commandLabels = "null";
let promptCoachOn = true;
/// Session Info sections the person turned off (session-info/shownSections.ts); none by default.
const NO_HIDDEN_SECTIONS: readonly PickableSessionInfoSection[] = [];
let sessionInfoHidden: readonly PickableSessionInfoSection[] = NO_HIDDEN_SECTIONS;
let environmentCardOn = false;
let changesPillOn = false;
let framesPreviewOn = false;
let modelPickerStyle: ModelPickerStyle = "list";
let ownHarnessUpdatesOnly = false;
let modelMenuSearchField: ModelMenuSearchField = "always";
let modelMenuAccountRow = true;
/// PICKED_KEYS values as JSON, so a change to one reaches its listeners alone.
let picked = "[]";
/// Whether a `display` value has come (host's or the page's own change); until then picks are unknown and modules keep the page's copy.
let received = false;
let highContrastArm: keyof typeof highContrastLook.arms = "off";
/// The faces value last applied (CHAT_FONT_FACES_KEY), by its cheap key (chatFontFacesKey).
let appliedFacesKey = "";
const listeners = new Set<() => void>();

/// Sets the variables on `root` (the page's document root).
export function applyChatDisplay(
  root: HTMLElement,
  display: ChatDisplay,
  look: keyof typeof highContrastLook.arms = highContrastArm,
): void {
  for (const [name, value] of Object.entries(chatDisplayVariables(display))) {
    if (value === null) root.style.removeProperty(name);
    else root.style.setProperty(name, value);
  }
  for (const name of Object.keys(HIGH_CONTRAST_CHAT_VARIABLES) as HighContrastChatVariable[]) {
    if (look === "high") root.style.setProperty(name, HIGH_CONTRAST_CHAT_VARIABLES[name]);
    else root.style.removeProperty(name);
  }
  // The look's choices the stylesheet draws by selector (data-transcript-*); none for cmux. A style-only root (a test shim) has no attributes.
  if (typeof root.setAttribute !== "function") return;
  for (const [name, value] of Object.entries({
    ...transcriptLookAttributes(display.transcriptLook),
    ...chatPartAttributes(display),
  })) {
    if (value === null) root.removeAttribute(name);
    else root.setAttribute(name, value);
  }
}

/// Whether the reply draws at its own size: the look sets one or a pack scales it.
const replySetApart = (display: ChatDisplay): boolean => display.replyFontSize !== null || display.proseScale !== null;

/// Root attributes that rebind the chat's type in the reply or prompt (conversation.css `:root[data-transcript-reply-size] .cv-md.cv-reply`, `data-transcript-prompt-*`), each only while the look sets that part apart; cmux sets none.
export function chatPartAttributes(display: ChatDisplay): Record<string, string | null> {
  return {
    "data-transcript-reply-size": replySetApart(display) ? "" : null,
    "data-transcript-prompt-font": display.promptFont === null ? null : display.promptFont,
    "data-transcript-prompt-size": display.promptFontSize === null ? null : "",
  };
}

/// The page's own changes to a held key (HELD_KEYS) the host may not have echoed yet: value and hold end time.
/// The host echoes a write 1 s or more later, and an echo of an earlier write can land after a newer change (tucking the hat, then restoring it); that stale echo undid the change and the next redid it, so the hat's entrance played twice.
/// While held, the page's value wins for that key; after, the host's last value counts.
const held = new Map<string, { value: unknown; until: number }>();
/// Longer than the host's slowest echo seen (about 3.3 s after the write).
const HOLD_MS = 5_000;
/// Keys held: toggles flipped by hand whose flip plays motion (the hat's tuck). Other keys follow the host at once, so Settings, CLI or other-pane changes show immediately.
const HELD_KEYS: ReadonlySet<string> = new Set([TRAY_TUCKED_KEY]);
let heldTimer: ReturnType<typeof setTimeout> | undefined;
/// The host's last `display` value, as it sent it.
let hostValues: Values = {};

/// The host's values with the page's held changes on top; drops ended holds.
function withHeld(values: Values): Values {
  if (held.size === 0) return values;
  const now = Date.now();
  const next = { ...values };
  for (const [key, mine] of held) {
    if (mine.until <= now) held.delete(key);
    else if (mine.value === null || mine.value === undefined) delete next[key];
    else next[key] = mine.value;
  }
  return next;
}

/// When the last hold ends, the host's last value shows again (a change made elsewhere meanwhile).
function scheduleHoldEnd(): void {
  if (heldTimer !== undefined) clearTimeout(heldTimer);
  heldTimer = undefined;
  if (held.size === 0) return;
  const last = Math.max(...[...held.values()].map((mine) => mine.until));
  heldTimer = setTimeout(
    () => {
      heldTimer = undefined;
      // Only keys whose hold ended take the host's last value; others stay as shown (an edit awaiting its write, a value from another pane).
      const now = Date.now();
      const next = { ...raw };
      for (const [key, mine] of held) {
        if (mine.until > now) continue;
        held.delete(key);
        if (key in hostValues) next[key] = hostValues[key];
        else delete next[key];
      }
      showChatDisplay(next);
      scheduleHoldEnd();
    },
    Math.max(0, last - Date.now()),
  );
}

/// The host's `display` event: the page follows at once, except its own held changes.
export function setChatDisplay(value: unknown): void {
  hostValues = (value && typeof value === "object" && !Array.isArray(value) ? { ...(value as Values) } : {}) as Values;
  showChatDisplay(withHeld(hostValues));
}

/// Shows `values` as the chat's keys.
function showChatDisplay(values: Values): void {
  raw = values;
  configureStatusVerbs(raw);
  configureLiveLineTokens(raw);
  configureChatLayout(raw);
  configureThinkingLook(raw);
  configureStreamingStyle(raw);
  configureSenderIconLook(raw);
  // `app.keyStyle` and `app.shortcutLayout` (Swift AgentPaneDisplaySetting.followedAppPaths): every list here.
  configureKeyStyle(raw);
  const readingValues = readingLookValues(raw, experimentArm(readingLook));
  const nextHighContrastArm = experimentArm(highContrastLook);
  const next = resolveChatDisplay(highContrastLookValues(readingValues, nextHighContrastArm));
  const minimap = raw[CHAT_MINIMAP_KEY] === true;
  const renderPipeline = raw["experiments.chat_render_pipeline"] === true;
  const statusPills = raw[CHAT_LIST_STATUS_PILLS_KEY] === true;
  const headerBreadcrumb = raw[HEADER_BREADCRUMB_KEY] === true;
  const subagentOf = raw[SUBAGENT_OF_KEY] === true;
  const sendScrollsToTop = raw[SEND_SCROLLS_TO_TOP_KEY] === true;
  const trayTucked = raw[TRAY_TUCKED_KEY] === true;
  // Read by turns.ts at shaping time and part of each turn's cache key, so a change reshapes the turns.
  setCompactShortTurns(raw[COMPACT_SHORT_TURNS_KEY] === true);
  // The pop's gate: written only on change, so a page that set its own `data-send-pop` (gallery variants, bench arms) keeps it.
  const sendPop = raw[SEND_POP_KEY] === true;
  if (sendPop !== sendPopOn) {
    sendPopOn = sendPop;
    if (typeof document !== "undefined") {
      if (sendPop) document.documentElement.setAttribute("data-send-pop", "claude");
      else document.documentElement.removeAttribute("data-send-pop");
    }
  }
  const storedBanner = raw[UNREAD_BANNER_KEY];
  const banner: UnreadBannerMode = isUnreadBannerMode(storedBanner) ? storedBanner : "off";
  const show = isRailShow(raw[RAIL_SHOW_KEY]) ? (raw[RAIL_SHOW_KEY] as RailShow) : DEFAULT_RAIL_SHOW;
  const railControl = raw[RAIL_CONTROL_KEY] === true;
  const handle = raw[TRAY_HANDLE_KEY] === "left" || raw[TRAY_HANDLE_KEY] === "right" ? raw[TRAY_HANDLE_KEY] : "middle";
  const threadMinimap = resolveThreadMinimapArm(raw);
  const detail = defaultDetailOf(raw);
  const tips = raw[FEATURE_TIPS_KEY] === true;
  // Feature flag: AutoCloud is gated for launch; `cloud.autoCloud` counts only with `labs.autoCloud` on.
  const lab = raw[LABS_AUTO_CLOUD_KEY] === true;
  const autoCloud = lab && raw[AUTO_CLOUD_KEY] === true;
  const storedImage = raw[DEFAULT_IMAGE_KEY];
  // Only a Cloud environment id (`env_` or `denv_` plus 24 hex digits, cmux-tui start_chat_cli.rs valid_environment); any other value (e.g. a CLI typo) would fail every Cloud send, so it reads as Auto.
  const image = typeof storedImage === "string" && CLOUD_ENVIRONMENT_ID.test(storedImage) ? storedImage : "auto";
  const labels = JSON.stringify(raw[COMMAND_LABELS_KEY] ?? null);
  const coach = raw[PROMPT_COACH_KEY] !== false;
  const hiddenSections = hiddenSessionInfoSections(raw);
  const sameHiddenSections = hiddenSections.join(",") === sessionInfoHidden.join(",");
  const environmentCard = raw[ENVIRONMENT_CARD_KEY] === true;
  const changesPill = raw[CHANGES_PILL_KEY] === true;
  const framesPreview = raw[FRAMES_PREVIEW_KEY] === true;
  const pickerStyle: ModelPickerStyle = raw[MODEL_PICKER_STYLE_KEY] === "menu" ? "menu" : "list";
  const ownUpdates = raw[OWN_HARNESS_UPDATES_KEY] === true;
  const storedSearchField = raw[MODEL_MENU_SEARCH_FIELD_KEY];
  const menuSearchField: ModelMenuSearchField =
    storedSearchField === "typed" || storedSearchField === "long" ? storedSearchField : "always";
  const menuAccountRow = raw[MODEL_MENU_ACCOUNT_ROW_KEY] !== false;
  const pickedNow = JSON.stringify(PICKED_KEYS.map((key) => raw[key] ?? null));
  const first = !received;
  received = true;
  const same = JSON.stringify(next) === JSON.stringify(current);
  const sameLook = nextHighContrastArm === highContrastArm;
  // A font pack's faces (chatFontFaces.ts): a new map replaces the declared faces; once loaded the estimate measures them (measure stacks change), and a new look makes the transcript re-measure every row, like a bundled face load below.
  // An unchanged map (same key; a host push brings a new object each time) applies nothing.
  const rawFaces = raw[CHAT_FONT_FACES_KEY];
  const facesKey = chatFontFacesKey(rawFaces);
  const facesChanged =
    facesKey !== appliedFacesKey &&
    applyChatFontFaces(resolveChatFontFaces(rawFaces), () => {
      current = { ...current };
      for (const listener of listeners) listener();
    });
  appliedFacesKey = facesKey;
  if (
    same &&
    !first &&
    pickedNow === picked &&
    sameLook &&
    !facesChanged &&
    minimap === minimapOn &&
    renderPipeline === renderPipelineOn &&
    statusPills === statusPillsOn &&
    headerBreadcrumb === headerBreadcrumbOn &&
    subagentOf === subagentOfOn &&
    sendScrollsToTop === sendScrollsToTopOn &&
    trayTucked === trayTuckedOn &&
    handle === trayHandle &&
    show === railShow &&
    railControl === railControlOn &&
    banner === unreadBanner &&
    threadMinimap === threadMinimapArm &&
    detail === chatDetail &&
    tips === featureTipsOn &&
    autoCloud === autoCloudOn &&
    lab === autoCloudLab &&
    image === defaultImage &&
    labels === commandLabels &&
    coach === promptCoachOn &&
    environmentCard === environmentCardOn &&
    changesPill === changesPillOn &&
    framesPreview === framesPreviewOn &&
    pickerStyle === modelPickerStyle &&
    ownUpdates === ownHarnessUpdatesOnly &&
    menuSearchField === modelMenuSearchField &&
    menuAccountRow === modelMenuAccountRow &&
    sameHiddenSections
  )
    return;
  if (!sameHiddenSections) sessionInfoHidden = hiddenSections.length === 0 ? NO_HIDDEN_SECTIONS : hiddenSections;
  picked = pickedNow;
  commandLabels = labels;
  promptCoachOn = coach;
  environmentCardOn = environmentCard;
  changesPillOn = changesPill;
  framesPreviewOn = framesPreview;
  modelPickerStyle = pickerStyle;
  ownHarnessUpdatesOnly = ownUpdates;
  modelMenuSearchField = menuSearchField;
  modelMenuAccountRow = menuAccountRow;
  minimapOn = minimap;
  renderPipelineOn = renderPipeline;
  statusPillsOn = statusPills;
  headerBreadcrumbOn = headerBreadcrumb;
  subagentOfOn = subagentOf;
  sendScrollsToTopOn = sendScrollsToTop;
  trayTuckedOn = trayTucked;
  trayHandle = handle;
  railShow = show;
  railControlOn = railControl;
  unreadBanner = banner;
  threadMinimapArm = threadMinimap;
  chatDetail = detail;
  featureTipsOn = tips;
  autoCloudOn = autoCloud;
  autoCloudLab = lab;
  setAutoCloudLab(lab);
  defaultImage = image;
  if (same) {
    // The faces changed what the measure stacks name until they load.
    if (facesChanged) current = { ...current };
    highContrastArm = nextHighContrastArm;
    if (typeof document !== "undefined") applyChatDisplay(document.documentElement, current, nextHighContrastArm);
    for (const listener of listeners) listener();
    return;
  }
  current = next;
  highContrastArm = nextHighContrastArm;
  // A bundled face loads after this event: then the estimate measures it (its measure stack changes), and a new look (same values) makes the transcript re-measure every row, offscreen too (App.tsx `measuredLook`).
  const uiFont = next.uiFont;
  loadChatUiFont(uiFont, () => {
    if (current.uiFont !== uiFont) return;
    current = { ...current };
    for (const listener of listeners) listener();
  });
  if (typeof document !== "undefined") applyChatDisplay(document.documentElement, next, nextHighContrastArm);
  for (const listener of listeners) listener();
}

/// The host's write of one chat key (`pane.setDisplay {key, value}`); a page without one (gallery, test) keeps the change locally.
type DisplayHost = (key: string, value: unknown) => void;
let displayHost: DisplayHost | undefined;
const unsent = new Map<string, ReturnType<typeof setTimeout>>();
/// A slider drag writes once, this long after its last step.
const WRITE_DELAY_MS = 250;

/// App's route to the host.
export function registerChatDisplayHost(write: DisplayHost | undefined): void {
  displayHost = write;
  // With no host nothing echoes, so no change waits for one.
  if (!write) {
    held.clear();
    scheduleHoldEnd();
  }
}

/// A change from the page's own popover: shows at once (the host's event confirms). `null` removes the key, so the chat follows the Markdown viewer or default again.
export function changeChatDisplay(key: string, value: unknown): void {
  const next = { ...raw };
  if (value === null || value === undefined) delete next[key];
  else next[key] = value;
  showChatDisplay(next);
  if (!displayHost) return;
  if (HELD_KEYS.has(key)) {
    held.set(key, { value: value ?? null, until: Date.now() + HOLD_MS });
    scheduleHoldEnd();
  }
  const pending = unsent.get(key);
  if (pending !== undefined) clearTimeout(pending);
  const write = displayHost;
  unsent.set(
    key,
    setTimeout(() => {
      unsent.delete(key);
      write(key, value ?? null);
    }, WRITE_DELAY_MS),
  );
}

/// Removes every chat key: default look, following the Markdown viewer.
export function resetChatDisplay(): void {
  for (const option of Object.values(CHAT_DISPLAY)) changeChatDisplay(option.key, null);
  changeChatDisplay(CHAT_UI_FONT_KEY, null);
}

/// The chat keys the page set, as the host last sent them (the popover shows which follow the viewer).
export const chatDisplayValues = (): Readonly<Values> => raw;
export const chatDisplay = (): ChatDisplay => current;
export const currentChatMetrics = (): ChatMetrics => chatMetrics(current);
/// The chat's current text scale (`drawnFontSize`, `--cmux-chat-text-scale`); bubble padding follows it too.
export const chatDensityTextScale = (): number => densityTextScale;
/// Factor on every gap between transcript rows: the look's density times row spacing (conversation/transcriptLook.ts gapScaleOf), 1 at cmux. model.ts places rows with it.
export const transcriptGapScale = (): number => gapScaleOf(current.transcriptLook);

/// The host changed density or Text Size (its scale script ends with `cmux-ui-scale-change`): the chat redraws text at the new size, and a new look (same values) makes the transcript re-measure every row.
if (typeof window !== "undefined") {
  // The host can set the scale before this module runs, and a default-look chat never writes its variables (setChatDisplay returns while the look is unchanged): draw the host's size from the start.
  if (densityTextScale !== 1 && typeof document !== "undefined") applyChatDisplay(document.documentElement, current);
  window.addEventListener("cmux-ui-scale-change", () => {
    const next = readDensityTextScale();
    if (next === densityTextScale) return;
    densityTextScale = next;
    current = { ...current };
    if (typeof document !== "undefined") applyChatDisplay(document.documentElement, current);
    for (const listener of listeners) listener();
  });
}

const subscribe = (listener: () => void) => {
  listeners.add(listener);
  return () => void listeners.delete(listener);
};
/// Calls `listener` on every change to the chat's keys (a pick's module re-reads its value).
export const subscribeChatDisplay = subscribe;
/// A host-kept pick (PICKED_KEYS): its value as last sent by the host or set by the page; null when the file has none (default), undefined before any `display` value.
export function pickedDisplayValue(key: (typeof PICKED_KEYS)[number]): unknown {
  if (!received) return undefined;
  return raw[key] ?? null;
}
/// Another page of this launch picked (its `storage` event): show it at once, as the host's push will, without writing again (that page's write does). `null` is the default.
export function notePickedElsewhere(key: (typeof PICKED_KEYS)[number], value: unknown): void {
  if (!received) return;
  const next = { ...raw };
  if (value === null || value === undefined) delete next[key];
  else next[key] = value;
  showChatDisplay(next);
}
/// Tests: restart the page as new, with no `display` value yet.
export function resetChatDisplayForTests(): void {
  for (const pending of unsent.values()) clearTimeout(pending);
  unsent.clear();
  held.clear();
  if (heldTimer !== undefined) clearTimeout(heldTimer);
  heldTimer = undefined;
  hostValues = {};
  displayHost = undefined;
  raw = {};
  chatDetail = "normal";
  picked = "[]";
  received = false;
}
const snapshot = () => current;
const minimapSnapshot = () => minimapOn;
const threadMinimapSnapshot = () => threadMinimapArm;
const chatDetailSnapshot = () => chatDetail;
const transcriptViewSnapshot = () => transcriptViewOfDetail(chatDetail);
const presentationSnapshot = () => presentationOfDetail(chatDetail);
/// The Chat Detail setting: the level of a chat without its own (conversation/chatDetailChoice.ts).
export const defaultChatDetail = (): ChatDetail => chatDetail;
export const useDefaultChatDetail = (): ChatDetail =>
  useSyncExternalStore(subscribe, chatDetailSnapshot, chatDetailSnapshot);
/// The default level as the old Transcript View the disclosure reads.
export const defaultTranscriptView = (): TranscriptView => transcriptViewOfDetail(chatDetail);
export const useDefaultTranscriptView = (): TranscriptView =>
  useSyncExternalStore(subscribe, transcriptViewSnapshot, transcriptViewSnapshot);
/// The default level as the old presentation (Messages or Transcript).
export const defaultPresentation = (): Presentation => presentationOfDetail(chatDetail);
export const useDefaultPresentation = (): Presentation =>
  useSyncExternalStore(subscribe, presentationSnapshot, presentationSnapshot);
const featureTipsSnapshot = () => featureTipsOn;
const autoCloudSnapshot = () => autoCloudOn;
/// Whether `cloud.autoCloud` is on in cmux-next.json (AUTO_CLOUD_KEY): the Where menu's Auto chevron and Cloud leg (autoCloud.ts) show only with it and the plan.
export const useAutoCloudKey = (): boolean => useSyncExternalStore(subscribe, autoCloudSnapshot, autoCloudSnapshot);
const autoCloudLabSnapshot = () => autoCloudLab;
/// Whether the AutoCloud feature flag (LABS_AUTO_CLOUD_KEY, default off) is on: off, no Auto / AutoCloud place is offered anywhere.
export const useAutoCloudLab = (): boolean =>
  useSyncExternalStore(subscribe, autoCloudLabSnapshot, autoCloudLabSnapshot);
/// Settings > Cloud > Default Image (DEFAULT_IMAGE_KEY): "auto" or the environment id a new Cloud chat starts from when it picks none (chatCloudEnvironment.ts).
export const defaultCloudImage = (): string => defaultImage;
export const useDefaultCloudImage = (): string => useSyncExternalStore(subscribe, defaultCloudImage, defaultCloudImage);
/// Whether the prompt coach is on (PROMPT_COACH_KEY): the client checks it before requesting or drawing a rewrite (direct.ts); a drawn card hides when it goes off (rows/PromptCoachRow.tsx).
export const promptCoachEnabled = (): boolean => promptCoachOn;
const promptCoachSnapshot = () => promptCoachOn;
export const usePromptCoachOn = (): boolean =>
  useSyncExternalStore(subscribe, promptCoachSnapshot, promptCoachSnapshot);
const renderPipelineSnapshot = () => renderPipelineOn;
export const useChatRenderPipeline = (): boolean =>
  useSyncExternalStore(subscribe, renderPipelineSnapshot, renderPipelineSnapshot);
const sessionInfoHiddenSnapshot = () => sessionInfoHidden;
/// Session Info sections turned off (`agentPane.display.sessionInfo.sections.<id>` false); SessionInfo.tsx omits them. Not in ChatDisplay: no transcript row moves.
export const useSessionInfoHiddenSections = (): readonly PickableSessionInfoSection[] =>
  useSyncExternalStore(subscribe, sessionInfoHiddenSnapshot, sessionInfoHiddenSnapshot);
const environmentCardSnapshot = () => environmentCardOn;
/// Whether the chat draws its Environment card at top right (ENVIRONMENT_CARD_KEY).
export const useEnvironmentCardOn = (): boolean =>
  useSyncExternalStore(subscribe, environmentCardSnapshot, environmentCardSnapshot);
const changesPillSnapshot = () => changesPillOn;
/// Whether the chat draws its changes pill over the composer (CHANGES_PILL_KEY).
export const useChangesPillOn = (): boolean =>
  useSyncExternalStore(subscribe, changesPillSnapshot, changesPillSnapshot);
const framesPreviewSnapshot = () => framesPreviewOn;
/// Whether the chat may draw its floating turn Preview window (FRAMES_PREVIEW_KEY), off by default.
export const useFramesPreviewOn = (): boolean =>
  useSyncExternalStore(subscribe, framesPreviewSnapshot, framesPreviewSnapshot);
const sendScrollsToTopSnapshot = () => sendScrollsToTopOn;
/// Whether a sent prompt scrolls to the transcript's top (SEND_SCROLLS_TO_TOP_KEY).
export const useSendScrollsToTop = (): boolean =>
  useSyncExternalStore(subscribe, sendScrollsToTopSnapshot, sendScrollsToTopSnapshot);
const modelPickerStyleSnapshot = () => modelPickerStyle;
const ownHarnessUpdatesSnapshot = () => ownHarnessUpdatesOnly;
/// Whether the model menus' update footer offers only the chat's own agent (OWN_HARNESS_UPDATES_KEY).
export const useOwnHarnessUpdatesOnly = (): boolean =>
  useSyncExternalStore(subscribe, ownHarnessUpdatesSnapshot, ownHarnessUpdatesSnapshot);
/// What a click on the model chip opens (MODEL_PICKER_STYLE_KEY): harness columns or compact menu.
export const useModelPickerStyle = (): ModelPickerStyle =>
  useSyncExternalStore(subscribe, modelPickerStyleSnapshot, modelPickerStyleSnapshot);
const modelMenuSearchFieldSnapshot = () => modelMenuSearchField;
/// When the compact model menu shows its search field (MODEL_MENU_SEARCH_FIELD_KEY).
export const useModelMenuSearchField = (): ModelMenuSearchField =>
  useSyncExternalStore(subscribe, modelMenuSearchFieldSnapshot, modelMenuSearchFieldSnapshot);
const modelMenuAccountRowSnapshot = () => modelMenuAccountRow;
/// Whether the compact model menu draws its Account row (MODEL_MENU_ACCOUNT_ROW_KEY).
export const useModelMenuAccountRow = (): boolean =>
  useSyncExternalStore(subscribe, modelMenuAccountRowSnapshot, modelMenuAccountRowSnapshot);
const trayTuckedSnapshot = () => trayTuckedOn;
/// Whether a sent prompt pops in, read on row entry (VirtualTranscript.tsx): the root's
/// `data-send-pop` gate (SEND_POP_KEY, or a bench's manual arm), as the CSS reads it.
export const sendPopEnabled = (): boolean => {
  const gate = typeof document === "undefined" ? null : document.documentElement.getAttribute("data-send-pop");
  return gate !== null && gate !== "none";
};
export const useTrayTucked = (): boolean => useSyncExternalStore(subscribe, trayTuckedSnapshot, trayTuckedSnapshot);
export const setTrayTucked = (tucked: boolean): void => changeChatDisplay(TRAY_TUCKED_KEY, tucked || null);
const unreadBannerSnapshot = () => unreadBanner;
/// Unread banner mode (UNREAD_BANNER_KEY): expanded, collapsed, or off.
export const useUnreadBannerMode = (): UnreadBannerMode =>
  useSyncExternalStore(subscribe, unreadBannerSnapshot, unreadBannerSnapshot);
/// Sets the unread banner mode in the page at once; the host persists it. Off removes the key.
export const setUnreadBannerMode = (mode: UnreadBannerMode): void =>
  changeChatDisplay(UNREAD_BANNER_KEY, mode === "off" ? null : mode);
const trayHandleSnapshot = () => trayHandle;
/// Side of the composer's top edge for the hat's tuck chevron and pull tab (TRAY_HANDLE_KEY).
export const useTrayHandle = (): TrayHandleSide =>
  useSyncExternalStore(subscribe, trayHandleSnapshot, trayHandleSnapshot);
const statusPillsSnapshot = () => statusPillsOn;
/// Whether All Chats shows status pills on live chats (CHAT_LIST_STATUS_PILLS_KEY).
export const useChatListStatusPills = (): boolean =>
  useSyncExternalStore(subscribe, statusPillsSnapshot, statusPillsSnapshot);
const railShowSnapshot = () => railShow;
const railControlSnapshot = () => railControlOn;
/// What the prompt rail shows (RAIL_SHOW_KEY); separate from the measured look, so no row remeasures.
export const useRailShow = (): RailShow => useSyncExternalStore(subscribe, railShowSnapshot, railShowSnapshot);
export const useRailControl = (): boolean => useSyncExternalStore(subscribe, railControlSnapshot, railControlSnapshot);
export const setRailShow = (show: RailShow): void =>
  changeChatDisplay(RAIL_SHOW_KEY, show === DEFAULT_RAIL_SHOW ? null : show);
/// Whether the chat minimap is on (CHAT_MINIMAP_KEY).
export const useChatMinimap = (): boolean => useSyncExternalStore(subscribe, minimapSnapshot, minimapSnapshot);
const headerBreadcrumbSnapshot = () => headerBreadcrumbOn;
/// Whether the header draws its title as a slash path (HEADER_BREADCRUMB_KEY).
export const useHeaderBreadcrumb = (): boolean =>
  useSyncExternalStore(subscribe, headerBreadcrumbSnapshot, headerBreadcrumbSnapshot);
const subagentOfSnapshot = () => subagentOfOn;
/// Whether a subagent pane's header says "Subagent of <chat>" (SUBAGENT_OF_KEY).
export const useSubagentOf = (): boolean => useSyncExternalStore(subscribe, subagentOfSnapshot, subagentOfSnapshot);
/// The rail's arm; separate from the measured look, so no transcript row remeasures.
export const useThreadMinimapArm = (): ThreadMinimapArm | null =>
  useSyncExternalStore(subscribe, threadMinimapSnapshot, threadMinimapSnapshot);
/// Whether feature tips may show (FEATURE_TIPS_KEY).
export const useFeatureTipsOn = (): boolean =>
  useSyncExternalStore(subscribe, featureTipsSnapshot, featureTipsSnapshot);
/// The live look; layouts measured at old metrics are remeasured.
export const useChatDisplay = (): ChatDisplay => useSyncExternalStore(subscribe, snapshot, snapshot);
