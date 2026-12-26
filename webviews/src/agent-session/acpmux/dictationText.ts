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
  permission?: "microphone" | "speechRecognition" | "accessibility";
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

const startsWord = (text: string) => text.length > 0 && STARTS_WORD_RE.test(text) && !unspaced.test(text[0]!);
const endsWord = (text: string) => text.length > 0 && ENDS_WORD_RE.test(text) && !unspaced.test(text[text.length - 1]!);
const wordChar = /[\p{L}\p{N}]/u;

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
    written: before + after,
    replaced: prompt.value.slice(start, end),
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
  const { rest, glued } = remainder(update.text, anchor);
  const own = glued ? rest : rest.replace(LEAD_WS_U_RE, "");
  const keep = { selectionStart: prompt.selectionStart, selectionEnd: prompt.selectionEnd };
  // A cancel drops the text; a session that ends with no words (denied, failed, or nothing new
  // after the user took the words over) leaves the prompt and its selection alone.
  if (update.cancelled || (!active && !own && anchor.length === 0)) {
    if (anchor.length === 0 && !anchor.replaced) return { value: prompt.value, ...keep, anchor: null, placed: false };
    const value =
      anchor.written.slice(0, anchor.start) + anchor.replaced + anchor.written.slice(anchor.start + anchor.length);
    // A selection before or after the words stays put (shifted); one in them goes after what is restored.
    const end = anchor.start + anchor.length;
    const restored = (position: number) =>
      position <= anchor.start
        ? position
        : position >= end
          ? position + anchor.replaced.length - anchor.length
          : anchor.start + anchor.replaced.length;
    return {
      value,
      selectionStart: restored(prompt.selectionStart),
      selectionEnd: restored(prompt.selectionEnd),
      anchor: null,
      placed: false,
    };
  }
  // After a spaced word: a space before a word, and before another script when the engine put one there.
  const spaced = startsWord(own) || (FIRST_WS_U_RE.test(rest) && own.length > 0 && unspaced.test(own[0]!));
  const lead = own && !glued && anchor.leadingSpace && spaced ? " " : "";
  const trail = own && anchor.trailingSpace && endsWord(own) ? " " : "";
  const inserted = lead + own + trail;
  const value = anchor.written.slice(0, anchor.start) + inserted + anchor.written.slice(anchor.start + anchor.length);
  // A caret at the end of the session's words (before a space it added) follows them; one the
  // user put anywhere else, even inside the words, stays there, shifted if the words before it
  // grew or shrank.
  const end = anchor.start + anchor.length;
  const following =
    fresh || (prompt.selectionStart === prompt.selectionEnd && prompt.selectionStart === end - anchor.tail);
  const shift = (position: number) => (position >= end ? position + inserted.length - anchor.length : position);
  const caret = anchor.start + lead.length + own.length;
  return {
    value,
    selectionStart: following ? caret : shift(prompt.selectionStart),
    selectionEnd: following ? caret : shift(prompt.selectionEnd),
    anchor: active
      ? { ...anchor, length: inserted.length, written: value, seen: update.text, tail: trail.length }
      : null,
    placed: own.length > 0,
  };
}

const lastWord = (text: string) => LAST_WORD_RE.exec(text)?.[0] ?? "";
function words(text: string): string[] {
  const trimmed = text.trim();
  return trimmed ? trimmed.split(WS_SPLIT_U_RE) : [];
}

/// A word as the engine might respell it: case, punctuation and spacing aside.
const plain = (text: string) => text.toLowerCase().replace(NON_WORD_RE, "");

/// The session text past what the user took over. A word the engine was still spelling when they
/// took it continues it (`glued`) if they left that word as it was, and is dropped if they changed
/// it. When the engine revises words they already have, theirs stay and only new words are added;
/// when it is unclear which words are new, nothing is, so nothing is ever written twice.
function remainder(text: string, anchor: DictationAnchor): { rest: string; glued: boolean } {
  const handed = anchor.handed;
  if (!handed) return { rest: text, glued: false };
  if (text.startsWith(handed)) {
    const rest = text.slice(handed.length);
    const last = handed.at(-1) ?? "",
      next = rest[0] ?? "";
    // Scripts without spaces have no half-spelled words: what follows is new.
    const midWord = wordChar.test(last) && wordChar.test(next) && !unspaced.test(last) && !unspaced.test(next);
    if (!midWord) return { rest, glued: false };
    return anchor.continues ? { rest, glued: true } : { rest: rest.replace(LEAD_WORD_RE, ""), glued: false };
  }
  // Scripts without spaces: by character (grapheme), after the handed text's last characters.
  if (unspaced.test(handed) && !ANY_WS_U_RE.test(handed.trim())) {
    const characters = graphemes(text);
    const at = anchorAfter(graphemes(handed), characters, (a, b) => a === b);
    return { rest: at < 0 ? "" : characters.slice(at + 1).join(""), glued: false };
  }
  const old = words(handed),
    next = words(text);
  const target = plain(old.join(""));
  // The revision's shortest run of words that spells the handed words ("ice cream" as
  // "icecream", "world" as "world."): the rest is new.
  let spelled = "";
  for (let index = 0; index < next.length && target; index += 1) {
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
      return wholeWords(next.slice(skip));
    }
    if (!target.startsWith(spelled)) break;
  }
  // Respelled ("I'm" as "I am", "21" as "twenty one"): what follows the handed text's last word
  // is new. Without that word nothing is.
  const at = plain(old.at(-1) ?? "") ? anchorAfter(old, next, (a, b) => plain(a) === plain(b)) : -1;
  return wholeWords(at < 0 ? [] : next.slice(at + 1));
}

const graphemes = (text: string) =>
  Array.from(intl.Segmenter(undefined, { granularity: "grapheme" }).segment(text), (part) => part.segment);

/// Where `handed` ends in `next`, or -1 when that is unclear (a revision then adds nothing): where
/// its last item follows its second-to-last one, when the revision has that pair as often as the
/// handed text (the latest); else its last item when that appears exactly once on both sides ("I'm
/// going" as "I am going"). An anchor short of half the handed text is a copy, not its end.
function anchorAfter(handed: string[], next: string[], same: (a: string, b: string) => boolean): number {
  const hLen = handed.length;
  if (hLen === 0) return -1;
  const last = handed[hLen - 1]!;
  const before = hLen >= 2 ? handed[hLen - 2] : undefined;
  let theirsCount = 0;
  let theirsLast = -1;
  if (before !== undefined) {
    for (let i = 1; i < next.length; i += 1) {
      if (same(next[i]!, last) && same(next[i - 1]!, before)) {
        theirsCount += 1;
        theirsLast = i;
      }
    }
  }
  let at = -1;
  if (theirsCount > 0) {
    let mineCount = 0;
    for (let i = 1; i < hLen; i += 1) {
      if (same(handed[i]!, last) && same(handed[i - 1]!, before!)) mineCount += 1;
    }
    if (theirsCount === mineCount) at = theirsLast;
  } else {
    let mineCount = 0;
    for (let i = 0; i < hLen; i += 1) {
      if (same(handed[i]!, last)) {
        mineCount += 1;
        if (mineCount > 1) break;
      }
    }
    if (mineCount === 1) {
      let nCount = 0;
      let nIdx = -1;
      for (let i = 0; i < next.length; i += 1) {
        if (same(next[i]!, last)) {
          nCount += 1;
          nIdx = i;
          if (nCount > 1) break;
        }
      }
      if (nCount === 1) at = nIdx;
    }
  }
  if (at < 0 || plain(next.slice(0, at + 1).join("")).length * 2 < plain(handed.join("")).length) return -1;
  return at;
}

/// Whole words: a word boundary goes before them.
function wholeWords(list: string[]): { rest: string; glued: boolean } {
  const added = list.join(" ");
  return { rest: added && " " + added, glued: false };
}

/// The anchor after an edit that left the session's words intact (typed before or after them).
function moved(anchor: DictationAnchor, value: string): DictationAnchor | null {
  // No words yet: where typing went is ambiguous; the hand-over puts later words after it.
  if (anchor.length === 0) return null;
  const owned = anchor.written.slice(anchor.start, anchor.start + anchor.length);
  const before = anchor.written.slice(0, anchor.start);
  const after = anchor.written.slice(anchor.start + anchor.length);
  // Typed after the words: everything up to their end is unchanged.
  if (value.startsWith(before + owned)) return { ...anchor, written: value };
  // Typed before them: everything from their start is unchanged.
  if (value.endsWith(owned + after))
    return { ...anchor, start: value.length - owned.length - after.length, written: value };
  return null;
}

/// An edit inside the session's words: what is there now is the user's, and later words go where
/// the session's words ended, or at the caret when the edit reached past them.
function handOver(anchor: DictationAnchor, prompt: PromptState): DictationAnchor {
  const before = anchor.written.slice(0, anchor.start);
  const after = anchor.written.slice(anchor.start + anchor.length);
  const value = prompt.value;
  const intact = value.length >= before.length + after.length && value.startsWith(before) && value.endsWith(after);
  let at = intact ? value.length - after.length : prompt.selectionStart;
  // The space the session put before the following word stays after the new words.
  if (intact && anchor.tail && value[at - 1] === " ") at -= 1;
  return anchorAt({ value, selectionStart: at, selectionEnd: at }, anchor.seen);
}
