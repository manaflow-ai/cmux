// Read aloud under a message (Claude Code desktop's speaker), one message at a time. A second press
// on the message being read stops it, reading another stops the first, and Escape stops it.
//
// In the cmux app the app speaks (CmuxNextAgentPane AgentPaneReadAloud): one system voice for every
// chat, so Stop Reading Aloud in the palette, the CLI and MCP reach it, and closing the chat stops
// it. The page's own speech synthesis could not be stopped once its WebKit view closed or
// hibernated mid-message (user, 2026-10-29). The app announces itself with a `readAloud` event
// (pageHost.ts) and pushes every change; a page without that host keeps the web view's voice.
import { useSyncExternalStore } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { postNative } from "../native";

let speaking: string | undefined;
/// Whether the app speaks for this page: set by its first `readAloud` event.
let hosted = false;
const EMPTY_PARAMS: Record<string, unknown> = {};
const serverReadingAloud = (): boolean => false;
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;
const set = (id: string | undefined) => {
  if (speaking === id) return;
  speaking = id;
  followEscape(id !== undefined);
  if (listeners.size === 0) return;
  listenersSnapshot ??= Array.from(listeners);
  const snapshot = listenersSnapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
};

/// The app's request, through the page's direct actions when it has them (as App's callNative).
const callApp = (method: string, params: Record<string, unknown>) => {
  const direct = window.cmuxAcpmuxActions?.[method];
  return direct ? direct(params) : postNative(method, params);
};

/// Whether the page can speak: the app, or a web view with speech synthesis.
export const canReadAloud = () =>
  hosted ||
  (typeof window !== "undefined" && "speechSynthesis" in window && typeof SpeechSynthesisUtterance === "function");

/// The app's read-aloud state (`readAloud` host event, `{id}`): the message it reads, null for none.
export function setReadAloudState(value: unknown): void {
  hosted = true;
  const id = value && typeof value === "object" ? (value as { id?: unknown }).id : undefined;
  set(typeof id === "string" && id ? id : undefined);
}

/// Reads `text` (Markdown) aloud as message `id`, in `lang`; stops instead when `id` is being read.
export function readAloud(id: string, text: string, paneLanguage?: string): void {
  if (!canReadAloud()) return;
  const again = speaking === id;
  // The voice follows the message's script when it is not the pane's (a Japanese reply under an
  // English pane would go to an English voice).
  const spoken = again ? "" : spokenText(text);
  const lang = again ? paneLanguage : spokenLanguage(spoken, paneLanguage);
  if (hosted) {
    // Drawn at once; the app's next `readAloud` event is the truth (a refusal clears it).
    set(again ? undefined : id);
    let request: Promise<unknown>;
    if (again) {
      request = callApp("readAloud.stop", EMPTY_PARAMS);
    } else {
      const params: Record<string, unknown> = { id, text: spoken };
      if (lang) params.lang = lang;
      request = callApp("readAloud.speak", params);
    }
    void Promise.resolve(request).catch(() => {
      if (!again && speaking === id) set(undefined);
    });
    return;
  }
  const synth = window.speechSynthesis;
  synth.cancel();
  if (again) {
    set(undefined);
    return;
  }
  const utterance = new SpeechSynthesisUtterance(spoken);
  if (lang) utterance.lang = lang;
  // A cancelled utterance ends after the next one started: only its own end clears the state.
  utterance.onend = utterance.onerror = () => {
    if (speaking === id) set(undefined);
  };
  set(id);
  synth.speak(utterance);
}

/// Stops whatever message is being read: Escape, the chat moved to another session or left the page.
export function stopReadingAloud(): void {
  if (speaking === undefined) return;
  set(undefined);
  if (hosted) void Promise.resolve(callApp("readAloud.stop", EMPTY_PARAMS)).catch(() => undefined);
  else if ("speechSynthesis" in window) window.speechSynthesis.cancel();
}

/// Whether message `id` is being read now.
export function useReadingAloud(id: string): boolean {
  return useSyncExternalStore(subscribe, () => speaking === id, serverReadingAloud);
}

function subscribe(listener: () => void) {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}

/// Escape stops the reading: listened to only while something reads, first in the capture phase, so
/// the composer's Escape (stop the turn) waits for the next press.
let escapeOn = false;
let escapeBound = false;
let stopEscapeVisibility: (() => void) | undefined;
function onEscape(event: KeyboardEvent) {
  if (
    event.key !== "Escape" ||
    event.defaultPrevented ||
    event.isComposing ||
    event.keyCode === 229 ||
    event.metaKey ||
    event.ctrlKey ||
    event.altKey ||
    event.shiftKey ||
    speaking === undefined
  )
    return;
  event.preventDefault();
  event.stopImmediatePropagation();
  stopReadingAloud();
}
function setEscapeBound(bound: boolean) {
  if (bound === escapeBound || typeof window === "undefined") return;
  escapeBound = bound;
  if (bound) window.addEventListener("keydown", onEscape, true);
  else window.removeEventListener("keydown", onEscape, true);
}
function syncEscapeVisibility() {
  const hidden = typeof document !== "undefined" && isPageHidden(document);
  setEscapeBound(escapeOn && !hidden);
}
function followEscape(on: boolean) {
  if (on === escapeOn || typeof window === "undefined") return;
  escapeOn = on;
  if (on) {
    syncEscapeVisibility();
    if (typeof document !== "undefined") {
      stopEscapeVisibility = onPageVisibilityChange(syncEscapeVisibility, document);
    }
  } else {
    stopEscapeVisibility?.();
    stopEscapeVisibility = undefined;
    setEscapeBound(false);
  }
}

// Scripts that name their language well enough to pick a voice, tested on letters only (digits and
// punctuation of a script's block, such as Arabic-Indic digits, say nothing about the language). Latin
// text cannot tell English from Spanish by its letters, so it keeps the pane's language.
const SCRIPTS = [
  { id: "kana", pattern: /^[\p{scx=Hiragana}\p{scx=Katakana}]$/u, language: "ja", family: ["ja"] },
  { id: "hangul", pattern: /^\p{scx=Hangul}$/u, language: "ko", family: ["ko"] },
  // Han alone is ambiguous between Japanese and Chinese: a pane in either keeps its own voice.
  { id: "han", pattern: /^\p{scx=Han}$/u, language: "zh-CN", family: ["zh", "yue", "ja"] },
  {
    id: "cyrillic",
    pattern: /^\p{scx=Cyrillic}$/u,
    language: "ru",
    family: ["ru", "uk", "bg", "sr", "be", "mk", "kk"],
  },
  { id: "arabic", pattern: /^\p{scx=Arabic}$/u, language: "ar", family: ["ar", "fa", "ur"] },
  { id: "hebrew", pattern: /^\p{scx=Hebrew}$/u, language: "he", family: ["he"] },
  { id: "thai", pattern: /^\p{scx=Thai}$/u, language: "th", family: ["th"] },
  { id: "greek", pattern: /^\p{scx=Greek}$/u, language: "el", family: ["el"] },
  { id: "devanagari", pattern: /^\p{scx=Devanagari}$/u, language: "hi", family: ["hi", "mr", "ne"] },
] as const;

/// The language to speak `text` in: the pane's `fallback` unless the text's letters are mostly another
/// script (a Japanese reply read by an English voice is noise). Kana marks Japanese even among Han
/// characters; a fallback in the same script's family (zh-Hant for Han text) is kept.
const UNICODE_LETTER = /^\p{L}$/u;
const FENCED_CODE_RE = /```[\s\S]*?```/g;
const INLINE_CODE_RE = /`([^`]*)`/g;
const LINK_OR_IMAGE_RE = /!?\[([^\]]*)\]\([^)]*\)/g;
const BLOCK_PREFIX_RE = /^\s{0,3}(?:#{1,6}|>|[-*+]|\d+\.)\s+/gm;
const EMPHASIS_RE = /(\*{1,3}|_{1,3}|~~)(\S(?:.*?\S)?)\1/g;
const COLLAPSE_WS_RE = /\s+/g;

export function spokenLanguage(text: string, fallback?: string): string | undefined {
  let letters = 0;
  // Parallel to SCRIPTS: [kana, hangul, han, cyrillic, arabic, hebrew, thai, greek, devanagari]
  const counts = [0, 0, 0, 0, 0, 0, 0, 0, 0];
  const len = text.length;
  for (let i = 0; i < len; i += 1) {
    const code = text.charCodeAt(i);
    if (code < 0x80) {
      if ((code >= 65 && code <= 90) || (code >= 97 && code <= 122)) letters += 1;
      continue;
    }
    if (code >= 0x4e00 && code <= 0x9fff) {
      letters += 1;
      counts[2]! += 1;
      continue;
    }
    if (code >= 0xac00 && code <= 0xd7a3) {
      letters += 1;
      counts[1]! += 1;
      continue;
    }
    if ((code >= 0x3041 && code <= 0x3096) || (code >= 0x30a1 && code <= 0x30fa)) {
      letters += 1;
      counts[0]! += 1;
      continue;
    }
    if (code >= 0x0410 && code <= 0x044f) {
      letters += 1;
      counts[3]! += 1;
      continue;
    }
    let ch: string;
    if (code >= 0xd800 && code <= 0xdbff && i + 1 < len) {
      const next = text.charCodeAt(i + 1);
      if (next >= 0xdc00 && next <= 0xdfff) {
        ch = text.slice(i, i + 2);
        i += 1;
      } else {
        continue;
      }
    } else if (code >= 0xdc00 && code <= 0xdfff) {
      continue;
    } else {
      ch = text[i]!;
    }
    if (!UNICODE_LETTER.test(ch)) continue;
    letters += 1;
    for (let s = 0; s < SCRIPTS.length; s += 1) {
      if (SCRIPTS[s]!.pattern.test(ch)) {
        counts[s]! += 1;
        break;
      }
    }
  }
  if (!letters) return fallback;
  // Japanese mixes Han with kana, which Chinese has none of, so with enough kana among the CJK letters
  // the Han are Japanese too. A stray quoted kana word in a Chinese sentence is too few to turn it.
  const kana = counts[0]!;
  const han = counts[2]!;
  const japanese = kana > 0 && kana * 5 >= kana + han;
  if (japanese) counts[0] = kana + han;
  let best: (typeof SCRIPTS)[number] | undefined;
  let bestCount = 0;
  for (let s = 0; s < SCRIPTS.length; s += 1) {
    if (s === 2 && japanese) continue;
    const count = counts[s]!;
    if (count > bestCount) {
      best = SCRIPTS[s]!;
      bestCount = count;
    }
  }
  // Under a third of the letters is a quoted word or name, not the message's language.
  if (!best || bestCount * 3 < letters) return fallback;
  const dash = fallback ? fallback.indexOf("-") : -1;
  const base = fallback ? (dash < 0 ? fallback : fallback.slice(0, dash)).toLowerCase() : undefined;
  return base && (best.family as readonly string[]).includes(base) ? fallback : best.language;
}

/// Markdown as it should be heard: link and image text without their addresses, no emphasis or
/// heading marks, code blocks left out.
export function spokenText(markdown: string): string {
  let out = markdown;
  if (out.includes("```")) out = out.replace(FENCED_CODE_RE, " ");
  if (out.includes("`")) out = out.replace(INLINE_CODE_RE, "$1");
  if (out.includes("](")) out = out.replace(LINK_OR_IMAGE_RE, "$1");
  out = out.replace(BLOCK_PREFIX_RE, "");
  if (out.includes("*") || out.includes("_") || out.includes("~~")) out = out.replace(EMPHASIS_RE, "$2");
  return out.replace(COLLAPSE_WS_RE, " ").trim();
}
