// What Markdown reads off a reply's whole text (its footnote order and the folders its paths are
// in), for a streaming reply at the cost of its tail. The reveal draws a reply again on every
// display frame, and reading the whole text each time made a frame's cost grow with the reply:
// at 20,000 words the folder scan alone ran its path pattern over 120 KB a frame. Both closed
// blocks and complete lines inside long streaming lists, tables, and code blocks are scanned once
// as newlines arrive; only the active incomplete line (and any unsealed backtick span) is read on
// each frame. The results equal a scan of the whole text (replyScan.test.ts): no folder pattern
// matches across a newline, a piece adds its footnotes only once its fences and code spans close
// inside it (`footnotePiece`), and while inside an unclosed code fence no new footnote ids can
// appear until another triple-backtick arrives.
import { MAX_REPLY_FOLDERS, replyFolders } from "../chips/replyFolders";
import { footnoteOrder, footnotePiece } from "./markdownModel";

export type ReplyScanResult = { noteIds: string; folderKey: string };

const FENCE_LINE = /^\s*```/gm;

export class ReplyScan {
  private generation = -1;
  /// The last source string scanned; sharing the caller's reference costs no memory and lets
  /// streaming appends advance incrementally across complete lines even before `closed.end` moves.
  private lastSource = "";
  /// The folders of the text before `foldersEnd`, in reading order.
  private folders: string[] = [];
  private foldersEnd = 0;
  /// The footnote ids of the sealed text before `notesEnd`; `notesTried`, the line end a piece
  /// that was not sealed was last read to (so a frame with no new backticks does not read it again).
  private notes: string[] = [];
  private notesEnd = 0;
  private notesTried = 0;
  /// Cached footnote ids when `source[notesEnd..openFenceCheckedTo)` ends inside an open triple-
  /// backtick fence: `footnoteOrder` strips everything from that fence to EOF, so deltas without
  /// another triple-backtick add zero ids in O(delta).
  private openFenceNotes: string[] | null = null;
  private openFenceCheckedTo = -1;
  /// The characters the last read scanned (tests, perf).
  lastReadLength = 0;

  // perf-hot: 1ms/frame agent-chat-stream-reveal
  /// The reply's footnote ids (space-joined) and folders (newline-joined), as Markdown keys them.
  /// `closed` is where the parser's closed text ends and the generation it belongs to.
  read(source: string, closed: { end: number; generation: number }): ReplyScanResult {
    const appended =
      closed.generation === this.generation &&
      this.lastSource !== "" &&
      source.length >= this.lastSource.length &&
      source.startsWith(this.lastSource);
    const closedEnd = Math.min(closed.end, source.length);
    // The scan reads complete lines past the parser's closed end, so a text that was not only
    // appended to keeps what it read only while that text is unchanged (the closed end alone does
    // not vouch for it: a rewrite can move the closed end past text the scan read before it).
    const readTo = Math.max(this.foldersEnd, this.notesEnd, this.notesTried);
    if (
      closed.generation !== this.generation ||
      (!appended && (readTo > this.lastSource.length || !source.startsWith(this.lastSource.slice(0, readTo))))
    ) {
      this.reset(closed.generation);
    } else if (!appended) {
      this.openFenceNotes = null;
      this.openFenceCheckedTo = -1;
      if (this.notesTried > this.notesEnd) this.notesTried = this.notesEnd;
    }
    const lineEnd = source.lastIndexOf("\n") + 1;
    const end = Math.max(closedEnd, lineEnd);
    this.lastReadLength = 0;
    if (end > this.foldersEnd) {
      if (this.folders.length < MAX_REPLY_FOLDERS) {
        this.lastReadLength += end - this.foldersEnd;
        this.folders = merge(this.folders, replyFolders(source.slice(this.foldersEnd, end)), MAX_REPLY_FOLDERS);
      }
      this.foldersEnd = end;
    }
    const folders =
      this.folders.length < MAX_REPLY_FOLDERS
        ? merge(this.folders, replyFolders(source.slice(this.foldersEnd)), MAX_REPLY_FOLDERS)
        : this.folders;
    if (this.folders.length < MAX_REPLY_FOLDERS) this.lastReadLength += source.length - this.foldersEnd;

    // Fast path while inside an open triple-backtick fence: if no new "```" arrived, footnoteOrder
    // over `source.slice(notesEnd)` strips everything from the open fence onward and cannot change.
    if (this.openFenceNotes !== null && appended && this.openFenceCheckedTo >= this.notesEnd) {
      const searchFrom = Math.max(this.notesEnd, this.openFenceCheckedTo - 2);
      if (source.indexOf("```", searchFrom) < 0) {
        this.openFenceCheckedTo = source.length;
        this.lastSource = source;
        return { noteIds: this.openFenceNotes.join(" "), folderKey: folders.join("\n") };
      }
      this.openFenceNotes = null;
      this.openFenceCheckedTo = -1;
    }

    if (end > this.notesTried) {
      // An unsealed piece (`notesTried > notesEnd`) can only become sealed once another backtick arrives.
      const needsRecheck =
        this.notesTried === this.notesEnd ||
        (source.indexOf("`", this.notesTried) >= 0 && source.indexOf("`", this.notesTried) < end);
      this.notesTried = end;
      if (needsRecheck) {
        const candidate = source.slice(this.notesEnd, end);
        this.lastReadLength += candidate.length;
        const piece = footnotePiece(candidate);
        if (piece.sealed) {
          this.notes = merge(this.notes, piece.ids);
          this.notesEnd = end;
        } else if ((candidate.match(FENCE_LINE)?.length ?? 0) % 2 === 1 && !source.slice(end).includes("```")) {
          const computed = merge(this.notes, footnoteOrder(source.slice(this.notesEnd)));
          this.lastReadLength += source.length - this.notesEnd;
          this.openFenceNotes = computed;
          this.openFenceCheckedTo = source.length;
          this.lastSource = source;
          return { noteIds: computed.join(" "), folderKey: folders.join("\n") };
        }
      }
    }
    this.lastReadLength += source.length - this.notesEnd;
    const notes = merge(this.notes, footnoteOrder(source.slice(this.notesEnd)));
    this.lastSource = source;
    return { noteIds: notes.join(" "), folderKey: folders.join("\n") };
  }

  private reset(generation: number): void {
    this.generation = generation;
    this.lastSource = "";
    this.folders = [];
    this.foldersEnd = 0;
    this.notes = [];
    this.notesEnd = 0;
    this.notesTried = 0;
    this.openFenceNotes = null;
    this.openFenceCheckedTo = -1;
  }
}

/// `head` followed by the entries of `more` it lacks, at most `cap` in all.
function merge(head: string[], more: readonly string[], cap = Infinity): string[] {
  if (!more.length) return head;
  const out = [...head];
  for (const entry of more) {
    if (out.length >= cap) break;
    if (!out.includes(entry)) out.push(entry);
  }
  return out;
}
