import { currentLanguage } from "../i18n";

/// A status tag's word as it draws: its first letter upper-cased ("failed" -> "Failed", "queued"
/// -> "Queued"). Done on the string, not with CSS `::first-letter`, which splits the text into two
/// boxes: selecting across a failed row then painted a separate highlight sliver over that one
/// letter (Leo, 2026-11-29: "bad highlight here"; "failed tasks make overlays we need to help this").
export function tagWord(word: string): string {
  const first = word.codePointAt(0);
  if (first === undefined) return word;
  const head = String.fromCodePoint(first);
  return head.toLocaleUpperCase(currentLanguage()) + word.slice(head.length);
}
