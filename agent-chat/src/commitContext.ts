// Whether a bare hex run in prose is written as a commit.
//
// The canonical rule is Rust: cmux-tui/crates/cmux-github-refs/src/agent_refs.rs
// `commit_context`, which the webviews call through wasm (githubRefsStore.ts
// `commitContext`). agent-chat has no wasm loader, so this is a line-for-line
// port; change both together. Leo, 2026-12-12: "can we have a more canonical
// representation/reference schema for helpers and such in acpmux/cmux so it's
// less weird in conjunction with the gihub linking?" A hex run with no commit
// context is an id of something else (a helper, a task, a file hash) and stays
// text: a link to a commit that does not exist is worse than no link.

/// Words that say the hex run after them is a commit, within the three words
/// before it in the same sentence.
const COMMIT_WORDS = new Set([
  "commit", "commits", "committed", "sha", "shas", "sha1", "hash", "merged", "merge", "landed", "land", "lands",
  "revert", "reverts", "reverted", "reverting", "cherry-pick", "cherry-picked", "picked", "rebased", "rebase",
  "fixup", "squash", "squashed", "pushed", "amend", "amended", "bisect", "blame", "tagged", "head", "git",
  "checkout", "tip", "pinned", "pin",
]);

/// Words that say so only right before it. Not `to` or `from`: "sent to
/// af6ac0a5" names a helper.
const NEXT_TO_WORDS = new Set(["at", "onto", "@"]);

/// Characters that end a word as whitespace does.
const WORD_BREAKS = new Set(["(", ")", ",", "`", '"', "'", "[", "]", "*", "="]);

/// Whether the hex run at `start..end` of `text` (UTF-16 offsets) is written as
/// a commit: a full 40-character SHA, either end of an `a..b` range, a commit
/// word in the three words before it (same sentence and line), `at`/`onto`
/// right before it, or right after an issue or pull request reference.
export function commitContext(text: string, start: number, end: number): boolean {
  if (end > text.length || start >= end) return false;
  if (end - start === 40) return true;
  if (text.slice(end, end + 2) === ".." || (start >= 2 && text.slice(start - 2, start) === "..")) return true;

  const words: string[] = [];
  let word = "";
  let at = start;
  while (at > 0 && words.length < 3) {
    at -= 1;
    const ch = text.charCodeAt(at) < 128 ? text[at] : " ";
    if (ch === "\n") break;
    const next = text[at + 1];
    const endsSentence = ".!?;".includes(ch) && (next === undefined || next === " " || next === "\n");
    if (/\s/.test(ch) || endsSentence || WORD_BREAKS.has(ch)) {
      if (word) {
        words.push(word);
        word = "";
      }
      if (endsSentence) break;
    } else {
      word = ch.toLowerCase() + word;
    }
  }
  if (word && words.length < 3) words.push(word);

  const trimmed = (w: string) => w.replace(/^[:-]+|[:-]+$/g, "");
  const first = words[0];
  if (first !== undefined) {
    if (NEXT_TO_WORDS.has(trimmed(first))) return true;
    const hash = first.lastIndexOf("#");
    if (hash >= 0 && /^[0-9]+$/.test(first.slice(hash + 1))) return true;
  }
  return words.some((w) => COMMIT_WORDS.has(trimmed(w)) || w.startsWith("--sha"));
}
