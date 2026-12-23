// The clips a prompt sent, for the app's rows: what the host read of those with no frame in the chat, and the page's large
// player, which a press in the app opens. The page's own tile plays one in its place (conversation/SentVideoTile.tsx).
import { tryChipHost } from "../chips/host";
import { loadPlayableMedia } from "../chips/replyMediaModel";
import type { SentVideo } from "../conversation/sentVideos";
import { readVideo } from "../conversation/videoReads";

/** The player: `src` is the URL the host lets the page play. */
export type Playing = { src: string; name: string; path: string };

export class Clips {
  private readonly names = new Map<string, string>();
  private readonly refused = new Set<string>();
  /** The last press: an answer to one before it opens nothing. */
  private pressed = 0;

  /** `changed`: what a clip is drawn by is another now. */
  constructor(
    private readonly changed: () => void,
    private readonly show: (clip: Playing) => void,
  ) {}

  /** Whether neither the page nor Quick Look could play `video`. */
  refuses({ path, name }: SentVideo): boolean {
    this.names.set(path, name);
    return this.refused.has(path);
  }

  read(path: string): void {
    void readVideo(path).then((info) => info && this.changed());
  }

  async play(path: string): Promise<void> {
    const press = ++this.pressed;
    const src = await loadPlayableMedia(path);
    if (press !== this.pressed) return;
    if (!src) return this.quickLook(path);
    this.answered(path, true);
    this.show({ src, path, name: this.names.get(path) ?? "" });
  }

  /** The page's player could not play it: Quick Look does, or its row says so. */
  async quickLook(path: string): Promise<void> {
    const press = ++this.pressed;
    const played = await tryChipHost("video.quickLook", { src: path });
    if (press === this.pressed) this.answered(path, played);
  }

  private answered(path: string, plays: boolean): void {
    if (this.refused.has(path) !== plays) return;
    if (plays) this.refused.delete(path);
    else this.refused.add(path);
    this.changed();
  }
}
