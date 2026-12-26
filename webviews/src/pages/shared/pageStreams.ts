// The two streams every page gets from its host (the Settings lead's page pattern, adopted for all
// pages): `cmux.page.connection {connected}`, the owner link, and `cmux.page.command {command,
// text?}`, the app key dispatcher's page commands. A page never reads Cmd/Ctrl chords itself.
import { isPageError, type PageClient } from "./pageClient";
import { dismissFocusRing } from "../../ui/focusModality";

export const PAGE_COMMAND = "cmux.page.command";
export const PAGE_CONNECTION = "cmux.page.connection";
/** The error code of a lost link to the owner or the host. */
export const LINK_CLOSED = "cmux.protocol.closed";

export type PageCommandName =
  | "find"
  | "focusSearch"
  // The page's web view got the keyboard: focus its primary input if nothing has focus (pageFocus.ts).
  | "focusContent"
  | "back"
  | "forward"
  | "reset"
  | "save"
  | "link"
  // The markdown page: `markdownGoToTop` (a user's `g g` in a read-only page).
  | "goToTop"
  // The Channels page: the app's menu on selected message text (home-channels/quoteSelection.ts).
  | "quoteSelection"
  // The code editor page (pages/editor/keys.ts).
  | "findNext"
  | "findPrevious"
  | "useSelectionForFind"
  | "hideFind"
  | "replace"
  | "gotoLine"
  | "zoomIn"
  | "zoomOut"
  | "zoomReset"
  | "editorAction"
  // A Find result opened in an editor tab that already shows its file (`text` "line:column").
  | "reveal"
  // The markdown page's table column widths (pages/markdown/tables.ts).
  | "resetTableWidths"
  | "resetContextTableWidths"
  // The markdown page's Reload (Cmd-R, the omnibar) and a path typed in its omnibar (`text`).
  | "reload"
  | "open"
  // The markdown page's viewer comments changed: `text` is the new list (pages/markdown/comments.ts).
  | "comments";

export interface PageCommand {
  command: PageCommandName;
  text?: string;
}

export interface PageStreamHandlers {
  onConnection?: (connected: boolean) => void;
  onCommand?: (command: PageCommand) => void;
}

/** Subscribes to the page streams a host serves; a host without one (an old host, a mock) is fine. */
export async function subscribePageStreams(client: PageClient, handlers: PageStreamHandlers): Promise<() => void> {
  const stops: Array<() => void> = [];
  const tolerate = async (start: () => Promise<() => void>) => {
    try {
      stops.push(await start());
    } catch (error) {
      if (!(isPageError(error) && error.code === "cmux.protocol.unknown_op")) throw error;
    }
  };
  if (handlers.onConnection) {
    const onConnection = handlers.onConnection;
    await tolerate(() =>
      client.subscribe<{ connected: boolean }>(PAGE_CONNECTION, (data) => onConnection(data.connected === true)),
    );
  }
  if (handlers.onCommand) {
    const onCommand = handlers.onCommand;
    await tolerate(() =>
      client.subscribe<PageCommand>(PAGE_COMMAND, (data) => {
        // FOCUS-RING: the app's key router took the key (Cmd-F is `find`), so the page never saw it;
        // the focus the command moves is code focus and earns no ring, even right after a Tab.
        dismissFocusRing();
        onCommand(data);
      }),
    );
  }
  return () => stops.forEach((stop) => stop());
}

/** A page's owner change subscription, renewed when the owner link returns. */
export class PageChangeStream {
  private unsubscribe?: () => void;
  private subscribing = false;
  private refollowQueued = false;
  private linkEpoch = 0;
  private unsupported = false;

  constructor(private readonly client: PageClient | null, private readonly stream: string) {}

  get subscribed(): boolean {
    return this.unsubscribe !== undefined;
  }

  get following(): boolean {
    return this.subscribed || this.unsupported || this.subscribing;
  }

  reconnect(): void {
    // The old stream ended with the link. The new owner may support it even when the old one did not.
    this.linkEpoch++;
    this.unsupported = false;
    this.unsubscribe?.();
    this.unsubscribe = undefined;
  }

  stop(): void {
    this.subscribing = false;
    this.refollowQueued = false;
    this.reconnect();
  }

  /** True when the stream is subscribed or the owner can only answer reads. */
  async follow(
    alive: () => boolean,
    onChange: () => void,
    onError: (error: unknown) => void,
    refollow: () => void,
  ): Promise<boolean> {
    if (!this.client) return false;
    if (this.subscribed || this.unsupported) return true;
    if (this.subscribing) {
      this.refollowQueued = true;
      return false;
    }

    this.subscribing = true;
    const epoch = this.linkEpoch;
    try {
      const stop = await this.client.subscribe(this.stream, () => {
        if (alive()) onChange();
      });
      if (!alive() || epoch !== this.linkEpoch) {
        stop();
        return false;
      }
      this.unsubscribe = stop;
      return true;
    } catch (error) {
      if (!alive() || epoch !== this.linkEpoch) return false;
      if (isPageError(error) && error.code === "cmux.protocol.unknown_op") {
        this.unsupported = true;
        return true;
      }
      onError(error);
      return false;
    } finally {
      if (alive()) {
        this.subscribing = false;
        // A reconnect that arrived while subscribing still needs a stream.
        if (this.refollowQueued) {
          this.refollowQueued = false;
          queueMicrotask(refollow);
        }
      }
    }
  }
}

/** The page streams for in-memory mock providers (dev loop and tests). */
export class MockPageStreams {
  private connected = true;
  private readonly connection = new Set<(data: unknown, seq: number) => void>();
  private readonly commands = new Set<(data: unknown, seq: number) => void>();
  private seq = 0;

  /** Handles a subscribe for a page stream; null for any other stream. */
  subscribe(stream: string, onEvent: (data: unknown, seq: number) => void): (() => void) | null {
    if (stream === PAGE_CONNECTION) {
      this.connection.add(onEvent);
      queueMicrotask(() => onEvent({ connected: this.connected }, ++this.seq));
      return () => void this.connection.delete(onEvent);
    }
    if (stream === PAGE_COMMAND) {
      this.commands.add(onEvent);
      return () => void this.commands.delete(onEvent);
    }
    return null;
  }

  /** The dispatcher sends a page command; false when no page code listens. */
  command(command: PageCommand): boolean {
    for (const listener of this.commands) listener(command, ++this.seq);
    return this.commands.size > 0;
  }

  setConnected(connected: boolean): void {
    if (connected === this.connected) return;
    this.connected = connected;
    for (const listener of this.connection) listener({ connected }, ++this.seq);
  }
}
