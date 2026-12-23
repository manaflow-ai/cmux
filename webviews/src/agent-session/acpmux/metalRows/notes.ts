// The comments on the replies' words ("Add to chat") for the app's transcript, which draws their marks and the bar over
// selected words. The draft has each one's words by the page's own count (annotations/textAnchor.ts); the app is told them by
// its count of the row's Markdown (md/offsets.ts).
import type { AnnotationSource } from "../annotations/annotationModel";
import { sameJson } from "../sameJson";
import { toApp } from "./md/offsets";
import type { MetalBlock } from "./md/schema";
import type { MetalGo, MetalNote, MetalNotes, MetalRow } from "./schema";

/** Commented words in the page's count, and as they were when they were commented on. */
export type NoteWords = { source: AnnotationSource; words: string };
/** The comments as the page has them now, in the draft's order. */
export type Noted = { add: string; list: (Omit<MetalNote, "row" | "from" | "to"> & NoteWords)[] };
/** Words to bring into view; `flash`: marked for a moment. */
export type ShownNote = NoteWords & { flash: boolean };

const NONE: MetalNotes = { add: "", list: [] };
type Place = { from: number; to: number };

export class Notes {
  private noted: Noted | undefined;
  /** What the app was told in this list. */
  private told = NONE;
  /** Where each one's words were last found, and in which blocks. */
  private readonly places = new Map<string, NoteWords & { md: readonly MetalBlock[]; at: Place | undefined }>();

  /** `reply`: the list's row with the words of message `id`. */
  constructor(private readonly reply: (id: string) => MetalRow | undefined) {}

  /** Whether that is another than it was. */
  set(noted: Noted | undefined): boolean {
    if (sameJson(noted, this.noted)) return false;
    this.noted = noted;
    const ids = new Set(noted?.list.map(({ id }) => id));
    for (const id of this.places.keys()) if (!ids.has(id)) this.places.delete(id);
    return true;
  }

  /** A new list: the app has none of them. */
  forget(): void {
    this.told = NONE;
  }

  /** What to tell the app; undefined when it knows. */
  next(): MetalNotes | undefined {
    if (!this.noted && this.told === NONE) return undefined;
    const { add, list } = this.noted ?? { add: "", list: [] };
    const now: MetalNotes = {
      add,
      list: list.flatMap(({ source, words, ...note }) => {
        const at = this.placeOf(note.id, { source, words });
        return at ? [{ ...note, row: source.messageId, ...at }] : [];
      }),
    };
    if (sameJson(now, this.told)) return undefined;
    this.told = now;
    return now;
  }

  /** Where the app has the words of `shown`; undefined while their reply is not in its list. */
  go({ source, words, flash }: ShownNote): MetalGo | undefined {
    const row = this.reply(source.messageId);
    const at = row?.md && toApp(row.md, source, words);
    return row && at && { row: row.id, ...at, ...(flash && { flash }) };
  }

  private placeOf(id: string, { source, words }: NoteWords): Place | undefined {
    const md = this.reply(source.messageId)?.md;
    if (!md) return undefined;
    const last = this.places.get(id);
    if (last?.md === md && last.source === source) return last.at;
    const at = toApp(md, source, words);
    this.places.set(id, { md, source, words, at });
    return at;
  }
}
