// One detail ladder for every chat surface (Leo, 2026-11-01: "whatever stuff im capable of seeing and
// doing in the gui i should be able to do in the chief and likewise the minimalist imessage (for now)
// ui of chief should be doable"). The agent chat (conversation/chatDetailChoice.ts, the chat menu) and
// Home Channels (pages/home-channels/presentation.tsx) read these four levels and nothing else:
//
//   Messages  text bubbles, questions, permission asks; a subagent report is one line.
//   Normal    adds the tool rows and groups, folded.
//   Thinking  adds the thoughts, opened.
//   Verbose   adds every tool group opened, with its raw output, and each hook run (conversation/hookRun.ts).
//
// A pending question or permission ask shows at every level (messagesRows keeps them).
//
// The ladder replaces two knobs, `agentPane.display.presentation` (Transcript | Messages) and
// `agentPane.display.transcriptView` (Normal | Thinking | Verbose). Both still read
// (detailFromLegacy): Messages wins, else the old view carries over. New choices go to DETAIL_KEY.
import type { AcpmuxRow } from "./model";
import { agentBrand } from "../shared/agentBrand";
import { providerMark } from "./chipFace";
import { messagesRows } from "./conversation/messagesRows";

export type ChatDetail = "messages" | "normal" | "thinking" | "verbose";
export const CHAT_DETAILS: readonly ChatDetail[] = ["messages", "normal", "thinking", "verbose"];
export const isChatDetail = (value: unknown): value is ChatDetail =>
  value === "messages" || value === "normal" || value === "thinking" || value === "verbose";

/// Settings > Agent Chat > Chat Detail: the level of a chat with none of its own.
export const DETAIL_KEY = "agentPane.display.detail";
/// The two settings the ladder replaced; they keep reading (defaultDetailOf).
export const TRANSCRIPT_VIEW_KEY = "agentPane.display.transcriptView";
export const PRESENTATION_KEY = "agentPane.display.presentation";

/// Normal: the compact transcript. Thinking: thoughts open. Verbose: tool output open too.
export type TranscriptView = "normal" | "thinking" | "verbose";
export const TRANSCRIPT_VIEWS: readonly TranscriptView[] = ["normal", "thinking", "verbose"];
export const isTranscriptView = (value: unknown): value is TranscriptView =>
  value === "normal" || value === "thinking" || value === "verbose";

export type Presentation = "transcript" | "messages";
export const PRESENTATIONS: readonly Presentation[] = ["transcript", "messages"];
export const isPresentation = (value: unknown): value is Presentation => value === "transcript" || value === "messages";

/// What a level shows: tool rows at all, thoughts at all and opened, tool groups opened.
export interface DetailParts {
  tools: boolean;
  /// The model's thoughts draw at all: Thinking and Verbose only. Normal, the default, draws the
  /// tool rows with no reasoning between them (https://github.com/manaflow-ai/cmux/issues/66574).
  thoughts: boolean;
  thoughtsOpen: boolean;
  toolsOpen: boolean;
  /// The hooks' runs draw (acpmux `hook_run`): what they added to the context, printed, decided.
  hooks: boolean;
}

const DETAIL_PARTS_MESSAGES: DetailParts = Object.freeze({
  tools: false,
  thoughts: false,
  thoughtsOpen: false,
  toolsOpen: false,
  hooks: false,
});
const DETAIL_PARTS_NORMAL: DetailParts = Object.freeze({
  tools: true,
  thoughts: false,
  thoughtsOpen: false,
  toolsOpen: false,
  hooks: false,
});
const DETAIL_PARTS_THINKING: DetailParts = Object.freeze({
  tools: true,
  thoughts: true,
  thoughtsOpen: true,
  toolsOpen: false,
  hooks: false,
});
const DETAIL_PARTS_VERBOSE: DetailParts = Object.freeze({
  tools: true,
  thoughts: true,
  thoughtsOpen: true,
  toolsOpen: true,
  hooks: true,
});

export function detailParts(detail: ChatDetail): DetailParts {
  switch (detail) {
    case "messages":
      return DETAIL_PARTS_MESSAGES;
    case "thinking":
      return DETAIL_PARTS_THINKING;
    case "verbose":
      return DETAIL_PARTS_VERBOSE;
    default:
      return DETAIL_PARTS_NORMAL;
  }
}

/// The rows a level draws: Messages keeps the speakers, pending asks and failed turns; every other
/// level keeps them all (and opens more of them, detailParts).
export const detailRows = (rows: AcpmuxRow[], detail: ChatDetail): AcpmuxRow[] =>
  detail === "messages" ? messagesRows(rows) : rows;

/// A level from the two old knobs: Messages wins, else the old view; undefined when neither says.
export function detailFromLegacy(presentation: unknown, view: unknown): ChatDetail | undefined {
  if (presentation === "messages") return "messages";
  return isTranscriptView(view) ? view : undefined;
}

/// The default level from the settings: the new key, else the two old ones, else Normal.
export function defaultDetailOf(raw: Readonly<Record<string, unknown>>): ChatDetail {
  const own = raw[DETAIL_KEY];
  if (isChatDetail(own)) return own;
  return detailFromLegacy(raw[PRESENTATION_KEY], raw[TRANSCRIPT_VIEW_KEY]) ?? "normal";
}

/// Whether a chat at this level draws its hooks' runs (`detailParts`).
export const showsHooks = (detail: ChatDetail): boolean => detail === "verbose";

/// Session identity read by `showsThoughts` so Gemini / Antigravity thinking stays visible in
/// Normal mode instead of getting removed as tool calls arrive.
export interface ThoughtSession {
  family?: string;
  harness?: string;
  model?: string;
}

const THOUGHT_CACHE_MAX = 128;
// 0 = unknown mark, 1 = gemini, 2 = other provider
const MODEL_MARK_CACHE = new Map<string, 0 | 1 | 2>();
const BRAND_GEMINI_CACHE = new Map<string, boolean>();

function cachedModelMark(model: string): 0 | 1 | 2 {
  const hit = MODEL_MARK_CACHE.get(model);
  if (hit !== undefined) return hit;
  const mark = providerMark(model);
  const code: 0 | 1 | 2 = mark === undefined ? 0 : mark === "gemini" ? 1 : 2;
  if (MODEL_MARK_CACHE.size >= THOUGHT_CACHE_MAX) {
    const oldest = MODEL_MARK_CACHE.keys().next().value;
    if (oldest !== undefined) MODEL_MARK_CACHE.delete(oldest);
  }
  MODEL_MARK_CACHE.set(model, code);
  return code;
}

function cachedIsGeminiBrand(value: string): boolean {
  const hit = BRAND_GEMINI_CACHE.get(value);
  if (hit !== undefined) return hit;
  const result = isGeminiThoughtBrand(agentBrand(value));
  if (BRAND_GEMINI_CACHE.size >= THOUGHT_CACHE_MAX) {
    const oldest = BRAND_GEMINI_CACHE.keys().next().value;
    if (oldest !== undefined) BRAND_GEMINI_CACHE.delete(oldest);
  }
  BRAND_GEMINI_CACHE.set(value, result);
  return result;
}

/// Whether `session` runs a Gemini model (or a Gemini / Antigravity harness whose model is not
/// another provider's).
export function isGeminiThoughtSession(session?: ThoughtSession): boolean {
  if (!session) return false;
  const model = session.model;
  if (model) {
    const code = cachedModelMark(model);
    if (code !== 0) return code === 1;
  }
  const family = session.family;
  if (family && cachedIsGeminiBrand(family)) return true;
  const harness = session.harness;
  return !!harness && harness !== family && cachedIsGeminiBrand(harness);
}

/// Antigravity runs Gemini models but has had its own mark since #81247, so its brand counts too.
const isGeminiThoughtBrand = (brand: string | undefined): boolean => brand === "gemini" || brand === "antigravity";

/// Whether a chat at this level draws the model's thoughts (`detailParts`). Normal keeps thoughts
/// for Gemini / Antigravity sessions so streaming thinking is not repeatedly removed as tool calls
/// arrive; Messages still hides tools and thoughts.
export const showsThoughts = (detail: ChatDetail, session?: ThoughtSession): boolean =>
  detail === "thinking" || detail === "verbose" || (detail === "normal" && isGeminiThoughtSession(session));

/// The level as the old two knobs the rows still draw by (PresentationContext, the disclosure view).
export const presentationOfDetail = (detail: ChatDetail): Presentation =>
  detail === "messages" ? "messages" : "transcript";
export const transcriptViewOfDetail = (detail: ChatDetail): TranscriptView =>
  detail === "messages" ? "normal" : detail;
