import { type Translate } from "../i18n";
import { type WhoElseAnswer, type WhoElseSession } from "./whoElseCalls";

/// Files listed per row; the count says the rest.
const FILES_SHOWN = 3;

/// A row that matched by topic alone: no file, worktree or branch in common.
export function topicOnly(s: WhoElseSession): boolean {
  return s.topicWords.length > 0 && s.filesInCommon === 0 && !s.sameWorktree && !s.sameBranch;
}

/// The sessions acpmux named in its answer (a few, up to its row cap), and whether each matched by topic alone.
export function answered(answer: WhoElseAnswer | undefined): { named: WhoElseSession[]; allTopicOnly: boolean } {
  const named = answer?.sessions ?? [];
  return { named, allTopicOnly: named.every(topicOnly) };
}

/// What the session has in common: `edited a.rs, b.rs · read c.rs · +2 more`, or why it matched.
/// A topic match names what the session works on (its title), never the daemon's matched words:
/// Leo, 2026-11-21, on a row reading "topic: above, background, message, rows, summary, tasks,
/// wait": "we cannot afford to have this kind of formatting".
function baseName(path: string): string {
  const slash = path.lastIndexOf("/");
  return slash >= 0 ? path.slice(slash + 1) : path;
}

export function whatText(t: Translate, s: WhoElseSession): string {
  let editedNames = "";
  let editedCount = 0;
  const readPaths: string[] = [];
  for (let i = 0; i < s.files.length; i += 1) {
    const file = s.files[i]!;
    if (file.edited) {
      if (editedCount < FILES_SHOWN) {
        const name = baseName(file.path);
        editedNames = editedNames ? `${editedNames}, ${name}` : name;
        editedCount += 1;
      }
    } else if (readPaths.length < FILES_SHOWN) {
      readPaths.push(file.path);
    }
  }
  const readLimit = Math.max(0, FILES_SHOWN - editedCount);
  const readCount = Math.min(readPaths.length, readLimit);
  let readNames = "";
  for (let i = 0; i < readCount; i += 1) {
    const name = baseName(readPaths[i]!);
    readNames = readNames ? `${readNames}, ${name}` : name;
  }
  const parts: string[] = [];
  if (editedCount > 0) parts.push(t("whoElse.edited", { files: editedNames }));
  if (readCount > 0) parts.push(t("whoElse.read", { files: readNames }));
  const rest = s.filesInCommon - editedCount - readCount;
  if (rest > 0) parts.push(t("whoElse.more", { count: String(rest) }));
  if (s.sameWorktree) parts.push(t("whoElse.sameWorktree"));
  if (s.sameBranch) parts.push(t("whoElse.sameBranch"));
  if (s.topicWords.length) parts.push(s.title?.trim() || t("whoElse.similar"));
  return parts.join(" · ");
}
