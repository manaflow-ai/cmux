/// The host's dictation update (`cmuxAcpmuxBridge.dictation`, Swift `AgentPaneDictation.payload`).
import { intl } from "../../ui/intl";
export type DictationState = "idle" | "starting" | "listening" | "finalizing" | "failed" | "denied";
export type DictationUpdate = {
  state: DictationState;
  /// The chat at start, including omitted audio; empty means no chat yet.
  session?: string;
  /// The session's whole text so far: committed segments, then the live hypothesis.
  text: string;
  /// Input level, 0...1.
  level: number;
  /// The session was cancelled (Esc): drop its text.
  cancelled: boolean;
  permission?: "microphone" | "speechRecognition";
  message?: string;
  settingsLabel?: string;
  /// The session's recording, on the update that ends a session the host recorded because the
  /// chat's harness takes voice input (`dictation.audio`).
  audio?: DictationRecording;
  /// Why such a session's recording was left out (the mic was narrowband; `tooLong` from a host
  /// that stopped keeping audio at two minutes; `writeFailed`, the host could not save it): its
  /// prompt goes as text alone, with a notice.
  audioOmitted?: "tooLong" | "narrowband" | "writeFailed";
};

/// A finished session's recording, a WAV of any length: its bytes (base64) when it fits in a
/// prompt, else the file the host wrote on this Mac (`path`), and its size.
export type DictationRecording = {
  mimeType: string;
  data?: string;
  path?: string;
  byteCount?: number;
};

/// Where one session's text sits in the prompt. The session owns `value[start, start + length)`;
/// everything around it is the user's.
export type DictationAnchor = {
  start: number;
  length: number;
  /// What the prompt read after the last splice; a different value means the user edited it.
  written: string;
  /// The selection the session replaced, put back on cancel.
  replaced: string;
  /// Session text that is the user's now (they edited inside it mid-session); later updates add
  /// only what comes after it.
  handed: string;
  /// The session text the last splice placed.
  seen: string;
  /// The space the session added after its words, before the next word (0 or 1); the caret sits before it.
  tail: number;
  /// The prompt before the anchor still ends with the half-spelled word `handed` ends in, so the
  /// engine's continuation of that word joins it.
  continues: boolean;
  /// The text follows a word (a space goes before it) or precedes one (a space goes after it).
  leadingSpace: boolean;
  trailingSpace: boolean;
};

export type PromptState = { value: string; selectionStart: number; selectionEnd: number };
/// The prompt after an update: its value and selection, the session's anchor (null once it
/// ended), and whether this update put session words in the prompt.
export type Splice = {
  value: string;
  selectionStart: number;
  selectionEnd: number;
  anchor: DictationAnchor | null;
  placed: boolean;
};

/// Scripts written without spaces between words: no space goes next to them.
const unspaced =
  /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Thai}\p{Script=Lao}\p{Script=Khmer}\p{Script=Myanmar}、。，．！？「」『』（）]/u;
const STARTS_WORD_RE = /^[^\s.,;:!?)\]}'"’”]/u;
const ENDS_WORD_RE = /[^\s([{<"'‘“/\\@#-]$/u;
const LEAD_WS_U_RE = /^\s+/u;
const FIRST_WS_U_RE = /^\s/u;
const LAST_WORD_RE = /[\p{L}\p{N}]+$/u;
const LEAD_WORD_RE = /^[\p{L}\p{N}]+/u;
const WS_SPLIT_U_RE = /\s+/u;
const ANY_WS_U_RE = /\s/u;
const NON_WORD_RE = /[^\p{L}\p{N}]/gu;
const GRAPHEME_OPTIONS: Intl.SegmenterOptions = { granularity: "grapheme" };

function isAsciiWs(c: number): boolean {
  return c === 32 || (c >= 9 && c <= 13);
}

function isAsciiWord(c: number): boolean {
  return (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || (c >= 48 && c <= 57);
}

function startsWord(text: string): boolean {
  if (text.length === 0) return false;
  const c = text.charCodeAt(0);
  if (c < 128) {
    return !(
      isAsciiWs(c) ||
      c === 46 || // .
      c === 44 || // ,
      c === 59 || // ;
      c === 58 || // :
      c === 33 || // !
      c === 63 || // ?
      c === 41 || // )
      c === 93 || // ]
      c === 125 || // }
      c === 39 || // '
      c === 34 // "
    );
  }
  return STARTS_WORD_RE.test(text) && !unspaced.test(text[0]!);
}

function endsWord(text: string): boolean {
  const len = text.length;
  if (len === 0) return false;
  const c = text.charCodeAt(len - 1);
  if (c < 128) {
    return !(
      isAsciiWs(c) ||
      c === 40 || // (
      c === 91 || // [
      c === 123 || // {
      c === 60 || // <
      c === 34 || // "
      c === 39 || // '
      c === 47 || // /
      c === 92 || // \
      c === 64 || // @
      c === 35 || // #
      c === 45 // -
    );
  }
  return ENDS_WORD_RE.test(text) && !unspaced.test(text[len - 1]!);
}

function startsWithWs(text: string): boolean {
  if (text.length === 0) return false;
  const c = text.charCodeAt(0);
  if (c < 128) return isAsciiWs(c);
  return FIRST_WS_U_RE.test(text);
}

function stripLeadingWs(text: string): string {
  const len = text.length;
  let i = 0;
  while (i < len) {
    const c = text.charCodeAt(i);
    if (c < 128) {
      if (!isAsciiWs(c)) return i === 0 ? text : text.slice(i);
      i += 1;
    } else {
      return text.replace(LEAD_WS_U_RE, "");
    }
  }
  return "";
}

function stripLeadingWord(text: string): string {
  const len = text.length;
  let i = 0;
  while (i < len) {
    const c = text.charCodeAt(i);
    if (c < 128) {
      if (!isAsciiWord(c)) return i === 0 ? text : text.slice(i);
      i += 1;
    } else {
      return text.replace(LEAD_WORD_RE, "");
    }
  }
  return "";
}

const wordChar = /[\p{L}\p{N}]/u;

function isWordNonUnspaced(char: string): boolean {
  if (!char) return false;
  const c = char.charCodeAt(0);
  if (c < 128) return isAsciiWord(c);
  return wordChar.test(char) && !unspaced.test(char);
}

/// Starts a session at the prompt's selection. The selection is replaced, like system dictation.
export function anchorAt(prompt: PromptState, handed = ""): DictationAnchor {
  const start = Math.min(prompt.selectionStart, prompt.selectionEnd);
  const end = Math.max(prompt.selectionStart, prompt.selectionEnd);
  const before = prompt.value.slice(0, start);
  const after = prompt.value.slice(end);
  const tailWord = handed ? lastWord(handed) : "";
  return {
    start,
    length: 0,
    written: start === end ? prompt.value : before + after,
    replaced: start === end ? "" : prompt.value.slice(start, end),
    handed,
    seen: handed,
    tail: 0,
    continues: Boolean(tailWord) && before.endsWith(tailWord),
    leadingSpace: endsWord(before),
    trailingSpace: startsWord(after),
  };
}

/// Applies one update to the prompt. Returns null when the update changes nothing there.
export function applyDictation(
  prompt: PromptState,
  anchor: DictationAnchor | null,
  update: DictationUpdate,
): Splice | null {
  const active = update.state === "starting" || update.state === "listening" || update.state === "finalizing";
  const fresh = !anchor;
  if (!anchor) {
    if (!active || update.cancelled) return null;
    anchor = anchorAt(prompt);
  } else if (prompt.value !== anchor.written) {
    // The user edited mid-session. An edit around the session's words moves them; one inside
    // them makes what is there theirs.
    anchor = moved(anchor, prompt.value) ?? handOver(anchor, prompt);
  }
  let rest: string;
  let glued: boolean;
  if (!anchor.handed) {
    rest = update.text;
    glued = false;
  } else {
    const rem = remainder(update.text, anchor);
    rest = rem.rest;
    glued = rem.glued;
  }
  const own = glued ? rest : stripLeadingWs(rest);
  // A cancel drops the text; a session that ends with no words (denied, failed, or nothing new
  // after the user took the words over) leaves the prompt and its selection alone.
  if (update.cancelled || (!active && !own && anchor.length === 0)) {
    if (anchor.length === 0 && !anchor.replaced) {
      return {
        value: prompt.value,
        selectionStart: prompt.selectionStart,
        selectionEnd: prompt.selectionEnd,
        anchor: null,
        placed: false,
      };
    }
    const value =
      anchor.written.slice(0, anchor.start) + anchor.replaced + anchor.written.slice(anchor.start + anchor.length);
    // A selection before or after the words stays put (shifted); one in them goes after what is restored.
    const end = anchor.start + anchor.length;
    const delta = anchor.replaced.length - anchor.length;
    const pStart = prompt.selectionStart;
    const pEnd = prompt.selectionEnd;
    const selectionStart =
      pStart <= anchor.start ? pStart : pStart >= end ? pStart + delta : anchor.start + anchor.replaced.length;
    const selectionEnd =
      pEnd <= anchor.start ? pEnd : pEnd >= end ? pEnd + delta : anchor.start + anchor.replaced.length;
    return {
      value,
      selectionStart,
      selectionEnd,
      anchor: null,
      placed: false,
    };
  }
  // After a spaced word: a space before a word, and before another script when the engine put one there.
  let spaced = false;
  if (own.length > 0 && !glued && anchor.leadingSpace) {
    spaced = startsWord(own);
    if (!spaced && startsWithWs(rest)) {
      const c0 = own.charCodeAt(0);
      spaced = c0 >= 128 && unspaced.test(own[0]!);
    }
  }
  const lead = spaced ? " " : "";
  const trail = own && anchor.trailingSpace && endsWord(own) ? " " : "";
  const inserted = lead + own + trail;
  const written = anchor.written;
  const aStart = anchor.start;
  const aEnd = aStart + anchor.length;
  const value =
    aStart === 0 && aEnd === written.length
      ? inserted
      : aEnd === written.length
        ? written.slice(0, aStart) + inserted
        : written.slice(0, aStart) + inserted + written.slice(aEnd);
  // A caret at the end of the session's words (before a space it added) follows them; one the
  // user put anywhere else, even inside the words, stays there, shifted if the words before it
  // grew or shrank.
  const following =
    fresh || (prompt.selectionStart === prompt.selectionEnd && prompt.selectionStart === aEnd - anchor.tail);
  const delta = inserted.length - anchor.length;
  const caret = aStart + lead.length + own.length;
  return {
    value,
    selectionStart: following
      ? caret
      : prompt.selectionStart >= aEnd
        ? prompt.selectionStart + delta
        : prompt.selectionStart,
    selectionEnd: following ? caret : prompt.selectionEnd >= aEnd ? prompt.selectionEnd + delta : prompt.selectionEnd,
    anchor: active
      ? {
          start: aStart,
          length: inserted.length,
          written: value,
          replaced: anchor.replaced,
          handed: anchor.handed,
          seen: update.text,
          tail: trail.length,
          continues: anchor.continues,
          leadingSpace: anchor.leadingSpace,
          trailingSpace: anchor.trailingSpace,
        }
      : null,
    placed: own.length > 0,
  };
}

function lastWord(text: string): string {
  const len = text.length;
  if (len === 0) return "";
  let i = len;
  while (i > 0) {
    const c = text.charCodeAt(i - 1);
    if (c < 128) {
      if (!isAsciiWord(c)) break;
      i -= 1;
    } else {
      return LAST_WORD_RE.exec(text)?.[0] ?? "";
    }
  }
  return i === len ? "" : text.slice(i);
}

function words(text: string): string[] {
  const len = text.length;
  const out: string[] = [];
  let i = 0;
  while (i < len) {
    const c = text.charCodeAt(i);
    if (c >= 128) {
      const trimmed = text.trim();
      return trimmed ? trimmed.split(WS_SPLIT_U_RE) : [];
    }
    if (isAsciiWs(c)) {
      i += 1;
      continue;
    }
    const start = i;
    i += 1;
    while (i < len) {
      const ch = text.charCodeAt(i);
      if (ch >= 128) {
        const trimmed = text.trim();
        return trimmed ? trimmed.split(WS_SPLIT_U_RE) : [];
      }
      if (isAsciiWs(ch)) break;
      i += 1;
    }
    out.push(text.slice(start, i));
  }
  return out;
}

const ASCII_NON_WORD_RE = /[^a-z0-9]+/g;

/// A word as the engine might respell it: case, punctuation and spacing aside.
function plain(text: string): string {
  const len = text.length;
  let hasUpper = false;
  let hasNonWord = false;
  for (let i = 0; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c >= 128) return text.toLowerCase().replace(NON_WORD_RE, "");
    if ((c >= 97 && c <= 122) || (c >= 48 && c <= 57)) continue;
    if (c >= 65 && c <= 90) hasUpper = true;
    else hasNonWord = true;
  }
  if (!hasNonWord) return hasUpper ? text.toLowerCase() : text;
  return (hasUpper ? text.toLowerCase() : text).replace(ASCII_NON_WORD_RE, "");
}

function hasNonAscii(text: string): boolean {
  for (let i = 0; i < text.length; i += 1) {
    if (text.charCodeAt(i) >= 128) return true;
  }
  return false;
}

/// The session text past what the user took over. A word the engine was still spelling when they
/// took it continues it (`glued`) if they left that word as it was, and is dropped if they changed
/// it. When the engine revises words they already have, theirs stay and only new words are added;
/// when it is unclear which words are new, nothing is, so nothing is ever written twice.
function remainder(text: string, anchor: DictationAnchor): { rest: string; glued: boolean } {
  const handed = anchor.handed;
  if (!handed) return { rest: text, glued: false };
  if (text.startsWith(handed)) {
    const rest = text.slice(handed.length);
    const last = handed.length > 0 ? handed[handed.length - 1]! : "";
    const next = rest.length > 0 ? rest[0]! : "";
    // Scripts without spaces have no half-spelled words: what follows is new.
    const midWord = isWordNonUnspaced(last) && isWordNonUnspaced(next);
    if (!midWord) return { rest, glued: false };
    return anchor.continues ? { rest, glued: true } : { rest: stripLeadingWord(rest), glued: false };
  }
  // Scripts without spaces: by character (grapheme), after the handed text's last characters.
  if (hasNonAscii(handed) && unspaced.test(handed) && !ANY_WS_U_RE.test(handed.trim())) {
    const characters = graphemes(text);
    const handedChars = graphemes(handed);
    const at = anchorAfter(handedChars, characters, handedChars, characters);
    return { rest: at < 0 ? "" : characters.slice(at + 1).join(""), glued: false };
  }
  const old = words(handed);
  const next = words(text);
  const target = plain(handed);
  // The revision's shortest run of words that spells the handed words ("ice cream" as
  // "icecream", "world" as "world."): the rest is new.
  if (target) {
    let spelled = "";
    for (let index = 0; index < next.length; index += 1) {
      spelled += plain(next[index]!);
      if (spelled === target) {
        // Trailing punctuation-only words ("hello world .") were matched by nothing; skip their copies.
        let skip = index + 1;
        for (
          let trailing = old.length - 1;
          trailing >= 0 && !plain(old[trailing]!) && skip < next.length && !plain(next[skip]!);
          trailing -= 1
        )
          skip += 1;
        return wholeWords(next, skip);
      }
      if (!target.startsWith(spelled)) break;
    }
  }
  // Respelled ("I'm" as "I am", "21" as "twenty one"): what follows the handed text's last word
  // is new. Without that word nothing is.
  if (old.length === 0 || !plain(old[old.length - 1]!)) return { rest: "", glued: false };
  const plainOld: string[] = [];
  for (let i = 0; i < old.length; i += 1) plainOld.push(plain(old[i]!));
  const plainNext: string[] = [];
  for (let i = 0; i < next.length; i += 1) plainNext.push(plain(next[i]!));
  const at = anchorAfter(plainOld, plainNext, old, next, target.length);
  return at < 0 ? { rest: "", glued: false } : wholeWords(next, at + 1);
}

function graphemes(text: string): string[] {
  const out: string[] = [];
  for (const part of intl.Segmenter(undefined, GRAPHEME_OPTIONS).segment(text)) out.push(part.segment);
  return out;
}

/// Where `handed` ends in `next`, or -1 when that is unclear (a revision then adds nothing): where
/// its last item follows its second-to-last one, when the revision has that pair as often as the
/// handed text (the latest); else its last item when that appears exactly once on both sides ("I'm
/// going" as "I am going"). An anchor short of half the handed text is a copy, not its end.
function anchorAfter(
  handedKeys: readonly string[],
  nextKeys: readonly string[],
  handedRaw: readonly string[],
  nextRaw: readonly string[],
  precomputedHandedPlainLen?: number,
): number {
  const hLen = handedKeys.length;
  if (hLen === 0) return -1;
  const last = handedKeys[hLen - 1]!;
  const before = hLen >= 2 ? handedKeys[hLen - 2] : undefined;
  let theirsCount = 0;
  let theirsLast = -1;
  if (before !== undefined) {
    for (let i = 1; i < nextKeys.length; i += 1) {
      if (nextKeys[i] === last && nextKeys[i - 1] === before) {
        theirsCount += 1;
        theirsLast = i;
      }
    }
  }
  let at = -1;
  if (theirsCount > 0) {
    let mineCount = 0;
    for (let i = 1; i < hLen; i += 1) {
      if (handedKeys[i] === last && handedKeys[i - 1] === before) mineCount += 1;
    }
    if (theirsCount === mineCount) at = theirsLast;
  } else {
    let mineCount = 0;
    for (let i = 0; i < hLen; i += 1) {
      if (handedKeys[i] === last) {
        mineCount += 1;
        if (mineCount > 1) break;
      }
    }
    if (mineCount === 1) {
      let nCount = 0;
      let nIdx = -1;
      for (let i = 0; i < nextKeys.length; i += 1) {
        if (nextKeys[i] === last) {
          nCount += 1;
          nIdx = i;
          if (nCount > 1) break;
        }
      }
      if (nCount === 1) at = nIdx;
    }
  }
  if (at < 0) return -1;
  if (precomputedHandedPlainLen !== undefined) {
    let nextPlainLen = 0;
    for (let i = 0; i <= at; i += 1) nextPlainLen += nextKeys[i]!.length;
    return nextPlainLen * 2 < precomputedHandedPlainLen ? -1 : at;
  }
  return plain(nextRaw.slice(0, at + 1).join("")).length * 2 < plain(handedRaw.join("")).length ? -1 : at;
}

/// Whole words: a word boundary goes before them.
function wholeWords(list: readonly string[], from: number): { rest: string; glued: boolean } {
  if (from >= list.length) return { rest: "", glued: false };
  let added = " " + list[from]!;
  for (let i = from + 1; i < list.length; i += 1) added += " " + list[i]!;
  return { rest: added, glued: false };
}

function startsWithSlice(value: string, ref: string, refEnd: number): boolean {
  if (value.length < refEnd) return false;
  if (refEnd === 0) return true;
  if (value.charCodeAt(0) !== ref.charCodeAt(0) || value.charCodeAt(refEnd - 1) !== ref.charCodeAt(refEnd - 1)) {
    return false;
  }
  return value.startsWith(refEnd === ref.length ? ref : ref.slice(0, refEnd));
}

function endsWithSlice(value: string, ref: string, refStart: number): boolean {
  const tailLen = ref.length - refStart;
  if (value.length < tailLen) return false;
  if (tailLen === 0) return true;
  const offset = value.length - tailLen;
  if (
    value.charCodeAt(offset) !== ref.charCodeAt(refStart) ||
    value.charCodeAt(value.length - 1) !== ref.charCodeAt(ref.length - 1)
  ) {
    return false;
  }
  return value.endsWith(refStart === 0 ? ref : ref.slice(refStart));
}

/// The anchor after an edit that left the session's words intact (typed before or after them).
function moved(anchor: DictationAnchor, value: string): DictationAnchor | null {
  // No words yet: where typing went is ambiguous; the hand-over puts later words after it.
  if (anchor.length === 0) return null;
  const written = anchor.written;
  const end = anchor.start + anchor.length;
  // Typed after the words: everything up to their end is unchanged.
  if (startsWithSlice(value, written, end)) return { ...anchor, written: value };
  // Typed before them: everything from their start is unchanged.
  if (endsWithSlice(value, written, anchor.start)) {
    const afterLen = written.length - end;
    return { ...anchor, start: value.length - anchor.length - afterLen, written: value };
  }
  return null;
}

/// An edit inside the session's words: what is there now is the user's, and later words go where
/// the session's words ended, or at the caret when the edit reached past them.
function handOver(anchor: DictationAnchor, prompt: PromptState): DictationAnchor {
  const written = anchor.written;
  const beforeLen = anchor.start;
  const end = anchor.start + anchor.length;
  const afterLen = written.length - end;
  const value = prompt.value;
  const intact =
    value.length >= beforeLen + afterLen &&
    startsWithSlice(value, written, beforeLen) &&
    endsWithSlice(value, written, end);
  let at = intact ? value.length - afterLen : prompt.selectionStart;
  // The space the session put before the following word stays after the new words.
  if (intact && anchor.tail && value.charCodeAt(at - 1) === 32) at -= 1;
  return anchorAt({ value, selectionStart: at, selectionEnd: at }, anchor.seen);
}
