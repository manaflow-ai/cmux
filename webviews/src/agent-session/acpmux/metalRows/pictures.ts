// The pictures a prompt sent, for the app's rows: a row names each by an id and the box it is drawn in, and the app asks
// for the bytes of those near its reader. They come once, as a copy of about the size it draws, made in the page's image
// worker, from the entry the page's own bubble draws (conversation/imageEntries.ts).
import { readLinkedImage } from "../chips/host";
import { thumbnailOffThread } from "../composer/imagePool";
import { sourceIcon } from "../composer/sourceBadgeModel";
import type { ImageViewerContext } from "../conversation/imageViewerContext";
import {
  IMAGE_READ_MS,
  knownImageSize,
  knownSentImageSize,
  loadSentImage,
  readSentImage,
  rememberImageSize,
  sourceKey,
  stableImageSize,
  type ImageEntry,
  type ImageSize,
} from "../conversation/imageEntries";
import { posterRetry } from "../conversation/videoReads";
import type { Translate } from "../i18n";
import { imageLabel } from "../imageLabel";
import type { PromptImage } from "../model";
import type { ContextType } from "react";
import { Asks, STOPPED, type AskPorts } from "./asks";
import type { MetalPic } from "./schema";

/** A picture a prompt sent; `path`: it went as its file's link, which the host reads. `poster`: it is a clip's frame. `alt`: its
 * words, of one a call returned. */
export type SentPicture = { image: PromptImage; path?: string; poster?: true; alt?: string };

/** How the last read of one ended: acpmux has none; it can be tried again; its bytes are no picture. */
type End = "missing" | "failed" | "broken";
type Read = (id: string) => Promise<string | undefined>;
type Open = NonNullable<ContextType<typeof ImageViewerContext>>;

/** Before the bundle id of the app a picture came from: its icon is asked for as a picture is. */
export const ICON = "icon:";

/** Characters of a data URL that goes as it is: a copy of it would save the app no more than it costs to make. */
const SMALL = 100_000;

/** One picture's own, for as long as its bubble stands: the echo of a send names it by its bytes, and keeps this. */
export const pictureId = ({ image, path }: SentPicture): string =>
  path === undefined ? (image.attachmentId ?? image.id) : `file:${path}`;

/** The name of a picture by its bytes, a data URL. */
export const heldId = (src: string): string => `held:${sourceKey(src)}`;

export class Pictures {
  /** What each id is read from. */
  private readonly sent = new Map<string, SentPicture>();
  private readonly ends = new Map<string, End>();
  private readonly asks: Asks<string>;
  /** The frames to be read again: how often each was, and when it is next. */
  private readonly again = new Map<string, { tries: number; timer: ReturnType<typeof setTimeout> }>();
  /** Reads a picture acpmux keeps (`TurnActions.promptImage`). */
  private reader: Read | undefined;

  /** `changed`: what a picture is drawn by is another now. */
  constructor(
    ports: AskPorts,
    private readonly send: (pic: MetalPic) => void,
    private readonly changed: () => void,
  ) {
    this.asks = new Asks(
      ports,
      (id) => id,
      (id, signal) => this.answer(id, signal),
      IMAGE_READ_MS,
    );
  }

  readBy(read: Read | undefined): void {
    const could = this.reader !== undefined;
    this.reader = read;
    if (could !== (read !== undefined)) this.changed();
  }

  ask(ids: readonly string[]): void {
    this.asks.ask(ids);
  }

  stop(): void {
    this.asks.stop();
    for (const { timer } of this.again.values()) clearTimeout(timer);
    this.again.clear();
  }

  /** What `picture` is drawn by, as one value: how its read ended, and its natural size. */
  look(picture: SentPicture): string {
    const id = pictureId(picture);
    this.sent.set(id, picture);
    const { width = 0, height = 0 } = this.sizeOf(picture) ?? {};
    return `${this.endOf(picture) ?? ""} ${width} ${height}`;
  }

  /** What the app asks for a picture by whose bytes the page has, as its data URL. */
  held(src: string): string {
    const id = heldId(src);
    this.sent.set(id, { image: { id, mimeType: "", src } });
    return id;
  }

  /** The bytes of `id`, where the page has them. */
  bytes(id: string): string | undefined {
    return this.sent.get(id)?.image.src;
  }

  sizeOf({ image, path }: SentPicture): ImageSize | undefined {
    if (image.src) return stableImageSize({ src: image.src }, image);
    const id = entryId({ image, path });
    return stableImageSize({ id }, image) ?? knownSentImageSize(id);
  }

  endOf({ image, path }: SentPicture): End | undefined {
    if (!image.src && path === undefined && !this.reader) return "missing";
    return this.ends.get(pictureId({ image, path }));
  }

  /** The reader asks for one again: its bytes go to the app unasked. */
  retry(id: string): void {
    if (this.ends.delete(id)) this.changed();
    void this.answer(id);
  }

  /** Opens the page's viewer on the whole picture, as the bubble's own click does (UserBubble.tsx `SentImage`). */
  async open(id: string, t: Translate, open: Open): Promise<void> {
    const shown = await this.shown(id, t);
    if (!shown) return;
    const { src, alt, path, thumbnail } = shown;
    const whole = path !== undefined && thumbnail ? await readLinkedImage(path) : undefined;
    open(whole ?? src, alt, path);
  }

  /** The picture the bubble draws for `id`, by its bytes and its name. */
  async shown(id: string, t: Translate) {
    const picture = this.sent.get(id);
    const entry = picture && (await this.read(picture, loadSentImage).catch(() => undefined));
    if (!entry) return undefined;
    const { image, path } = picture;
    const alt = picture.alt ?? imageLabel(t, { name: image.name, ...this.sizeOf(picture) });
    return { src: entry.src, alt, path, thumbnail: entry.thumbnail };
  }

  private async answer(id: string, signal?: AbortSignal): Promise<void> {
    const picture = this.sent.get(id);
    if (id.startsWith(ICON)) return this.sendIcon(id);
    if (!picture) return this.send({ id, w: 0, h: 0 });
    // The slot says so, and a late answer is still drawn.
    signal?.addEventListener("abort", () => signal.reason !== STOPPED && this.end(id, "failed"), { once: true });
    let entry: ImageEntry | undefined;
    try {
      entry = await this.read(picture, readSentImage);
    } catch {
      return this.end(id, "failed");
    }
    if (!entry) return this.end(id, "missing");
    const { src } = entry;
    const whole = entry.thumbnail || src.length <= SMALL ? undefined : bytesOf(src);
    const copy = whole && (await thumbnailOffThread(whole, true));
    if (whole && !copy) return this.end(id, "broken");
    const size = this.sizeOf(picture) ?? entry.size ?? copy ?? knownImageSize(src);
    if (size) rememberImageSize(picture.image.src ? { src } : { id: entryId(picture) }, size);
    this.ends.delete(id);
    this.again.delete(id);
    // First the box it is drawn in, then what is drawn in it.
    this.changed();
    this.send({ id, w: size?.width ?? 0, h: size?.height ?? 0, data: copy?.url ?? src });
  }

  private async sendIcon(id: string): Promise<void> {
    const data = await sourceIcon(id.slice(ICON.length));
    this.send({ id, w: 0, h: 0, ...(data && { data }) });
  }

  private read(picture: SentPicture, load: typeof loadSentImage): Promise<ImageEntry | undefined> {
    const { image, path } = picture;
    if (image.src) return Promise.resolve({ src: image.src });
    if (path !== undefined) return load(entryId(picture), () => readLinkedImage(path));
    return load(image.id, (id) => this.reader?.(id) ?? Promise.resolve(undefined));
  }

  /** It cannot be drawn now: its rows say so, and the app waits for its bytes no longer. */
  private end(id: string, end: End): void {
    if (this.ends.get(id) !== end) {
      this.ends.set(id, end);
      this.changed();
    }
    this.send({ id, w: 0, h: 0 });
    if (end === "failed" && this.sent.get(id)?.poster) this.readLater(id);
  }

  /** A clip has no Retry: its frame is read again by itself, as its tile on the page does (SentVideoTile.tsx). */
  private readLater(id: string): void {
    const { delaysMs } = posterRetry;
    const { tries = 0, timer } = this.again.get(id) ?? {};
    clearTimeout(timer);
    const wait = delaysMs[Math.min(tries, delaysMs.length - 1)];
    this.again.set(id, { tries: tries + 1, timer: setTimeout(() => this.retry(id), wait) });
  }
}

/** The base64 of a data URL, however long, with no walk over it. */
function bytesOf(src: string): { mimeType: string; data: string } | undefined {
  const comma = src.indexOf(",");
  const mimeType = /^data:([^;,]+);base64$/.exec(src.slice(0, comma))?.[1];
  return mimeType === undefined ? undefined : { mimeType, data: src.slice(comma + 1) };
}

/** What the page keeps its bytes by (imageEntries.ts). */
const entryId = ({ image, path }: SentPicture): string => (path === undefined ? image.id : `file:${path}`);
