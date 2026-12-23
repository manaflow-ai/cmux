// Tells the app which of the page's cards (AppCards.tsx) stand painted where it left room for them, so that it leaves those rooms to
// the page: two frames after one was drawn there, and again two frames after it looks another way, for the app keeps a picture of each
// for while its transcript moves.
import { postNative } from "../native";
import { METAL_ROWS_OP } from "./schema";

/** How long a frame that loaded has to say how tall its document is. */
const SILENT_MS = 1_000;
/** What changes a card and none of its elements. */
const SHOWS = ["load", "error", "loadeddata", "pause", "seeked"];

const frameIn = (node: Element) => node.querySelector("iframe");

export class CardsPainted {
  /** The app's last word, and the cards it was of. */
  private n = 0;
  private there: ReadonlySet<string> = new Set();
  private readonly nodes = new Map<string, HTMLElement>();
  /** Cards that look another way, and the frames to come before that is painted. */
  private readonly due = new Map<string, number>();
  private waits = false;
  /** Frames that show their document. A card whose frame does not is not as tall as it will be. */
  private readonly shows = new WeakSet<HTMLIFrameElement>();

  constructor(private readonly measured: (id: string, h: number) => void) {}

  /** The cards `ids` stand where the app's word `n` has them. */
  stand(n: number, ids: readonly string[]): void {
    this.n = n;
    this.there = new Set(ids);
    this.changed();
  }

  /** `id`, or every card, looks another way. */
  changed(...ids: string[]): void {
    for (const id of ids.length ? ids : this.nodes.keys()) this.due.set(id, 2);
    if (this.waits || !this.due.size) return;
    this.waits = true;
    requestAnimationFrame(this.frame);
  }

  /** Card `id` is drawn in `node`, until the stop it returns. */
  watch(id: string, node: HTMLElement): () => void {
    this.nodes.set(id, node);
    const changed = () => this.changed(id);
    const show = (frame: HTMLIFrameElement) => {
      this.shows.add(frame);
      changed();
    };
    const sizes = typeof ResizeObserver === "function" ? new ResizeObserver(changed) : undefined;
    sizes?.observe(node);
    const changes = new MutationObserver(changed);
    changes.observe(node, { subtree: true, childList: true, characterData: true, attributes: true });
    let silent: ReturnType<typeof setTimeout> | undefined;
    const shown = ({ type, target }: Event) => {
      const frame = type === "load" ? frameIn(node) : null;
      if (!frame || target !== frame) return changed();
      clearTimeout(silent);
      // wakeup-allow: one timer for each frame that loads in a card near the reader, none otherwise.
      silent = setTimeout(show, SILENT_MS, frame);
    };
    for (const type of SHOWS) node.addEventListener(type, shown, true);
    const said = ({ source, data }: MessageEvent) => {
      const frame = frameIn(node);
      if (frame && source === frame.contentWindow && typeof data?.height === "number") show(frame);
    };
    window.addEventListener("message", said);
    changed();
    return () => {
      sizes?.disconnect();
      changes.disconnect();
      clearTimeout(silent);
      for (const type of SHOWS) node.removeEventListener(type, shown, true);
      window.removeEventListener("message", said);
      if (this.nodes.get(id) === node) this.nodes.delete(id);
      this.due.delete(id);
    };
  }

  private readonly frame = (): void => {
    this.waits = false;
    const drawn: { id: string; h: number }[] = [];
    for (const [id, left] of this.due) {
      if (left > 0) {
        this.due.set(id, left - 1);
        continue;
      }
      this.due.delete(id);
      const node = this.nodes.get(id)!;
      const frame = frameIn(node);
      const h = Math.round(node.getBoundingClientRect().height * 100) / 100;
      if (h <= 0 || (frame && !this.shows.has(frame))) continue;
      this.measured(id, h);
      if (this.there.has(id)) drawn.push({ id, h });
    }
    if (drawn.length) void postNative(METAL_ROWS_OP, { live: { n: this.n, drawn } });
    if (this.due.size) {
      this.waits = true;
      requestAnimationFrame(this.frame);
    }
  };
}
