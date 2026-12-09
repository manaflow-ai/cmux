// A chat read again from another source keeps the row keys it drew (Leo, 2026-12-01: "Why are you re-rendering
// so much stuff? Like, why are you tearing it down unnecessarily?"). A chat's rows come from the row store
// (`row-<id>` ids, rows/adapter.ts) or from v1's attach (ids from seqs and segments); a fall from one to the
// other (rows/chatSource.ts `fell`, direct.ts picks the chat again), a kept window replaced by the store's
// first one, or a kept tail replaced by an attach under other ids drew every row under a new React key, so
// each row node was torn down and built again, entrance and all, though it showed the same words.
//
// When a frame of the same chat reuses no row the frame before drew, each new row showing what a row before
// it showed (same kind, same words, same first call), in order, takes that row's key (`frame`, model.ts
// `rowFrameKey`): the pane keeps its node and draws it in place. The keys stay the chat's until another chat
// is drawn. A key is taken once, never one a row of the frame owns itself. O(rows) per such frame, and
// O(1) a row after it: one map read, the made row kept per source row.
import { type AcpmuxRow, rowFrameKey } from "../model";

/// What a row shows, as far as a source switch keeps it: kind, words and first call. Undefined for a
/// row with none of them to match on (a date line, a divider): it keeps its own key.
function shows(row: AcpmuxRow): string | undefined {
  const text = typeof row.text === "string" ? row.text : "";
  const item = row.items?.[0];
  const first = item ? `${item.kind}\u0000${item.tool?.id ?? ""}\u0000${item.text}` : "";
  if (!text && !first) return undefined;
  return `${row.kind}\u0000${first}\u0000${text}`;
}

export class KeptRowKeys {
  private chat: string | undefined;
  /// A new row's id to the key of the row it showed again.
  private keys = new Map<string, string>();
  /// The row as drawn with its kept key, per source row, so a frame that did not change it hands the
  /// pane the same object.
  private made = new WeakMap<AcpmuxRow, AcpmuxRow>();

  /// `rows` as the pane draws them for `chat`. `before`: the rows the frame before drew, when this frame
  /// follows a reset of the same chat (direct.ts `cleared`); their keys are matched once here.
  draw(chat: string | undefined, rows: AcpmuxRow[], before?: readonly AcpmuxRow[]): AcpmuxRow[] {
    if (chat !== this.chat) {
      this.chat = chat;
      this.keys = new Map();
      this.made = new WeakMap();
    }
    if (before && before.length > 0 && rows.length > 0) this.match(rows, before);
    if (this.keys.size === 0) return rows;
    const own = new Set<string>();
    for (const row of rows) if (!this.keys.has(row.id)) own.add(rowFrameKey(row));
    let changed = false;
    const out = rows.map((row) => {
      const key = this.keys.get(row.id);
      if (key === undefined || own.has(key) || row.frame !== undefined) return row;
      let made = this.made.get(row);
      if (!made || made.frame !== key) {
        made = { ...row, frame: key };
        this.made.set(row, made);
      }
      changed = true;
      return made;
    });
    return changed ? out : rows;
  }

  /// Gives each new row whose key the frame before did not draw the key of the row before that showed
  /// the same, in order.
  private match(rows: readonly AcpmuxRow[], before: readonly AcpmuxRow[]): void {
    const drawnBefore = new Set(before.map((row) => this.keyOf(row)));
    const keysNow = new Set(rows.map((row) => rowFrameKey(row)));
    // The rows before whose key no row now has, queued by what they show.
    const free = new Map<string, string[]>();
    for (const row of before) {
      const key = this.keyOf(row);
      const what = shows(row);
      if (what === undefined || keysNow.has(key)) continue;
      const queue = free.get(what);
      if (queue) queue.push(key);
      else free.set(what, [key]);
    }
    if (free.size === 0) return;
    for (const row of rows) {
      if (drawnBefore.has(rowFrameKey(row)) || row.frame !== undefined) continue;
      const what = shows(row);
      const key = what === undefined ? undefined : free.get(what)?.shift();
      if (key !== undefined) this.keys.set(row.id, key);
    }
  }

  /// The key a row before was drawn under: its kept one, if it had one.
  private keyOf(row: AcpmuxRow): string {
    return row.frame ?? this.keys.get(row.id) ?? row.id;
  }
}
