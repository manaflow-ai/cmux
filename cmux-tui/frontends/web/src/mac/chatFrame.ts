// The Mac app's own agent pane, as acpmux serves it to a browser (`/app/`, passed through by
// scripts/mac-bridge.mjs). One frame lives as long as this page, laid over whichever chat is on
// screen: the pane keeps its sign-in in memory only, so a second frame, or a reloaded one, would ask
// the person for a new email code.
import type { ITheme } from "ghostty-web";
import { paneTheme } from "./paneTheme";

export type FramePhase = "loading" | "signin" | "ready";

interface PaneWindow extends Window {
  cmuxAcpmuxBridge?: { applyTheme(theme: Record<string, unknown>): void };
  cmuxAcpmuxActions?: Record<string, ((params: Record<string, unknown>) => unknown) | undefined>;
}

const POLL_MS = 300;
// This page has the sidebar already.
const STYLE = ".acpmux-browser-sidebar{display:none!important}";

/** What the pane shows now, read from its own markup. A reconnect leaves "ready" as it is, so a
 * half-written new chat stays; only the pane's sign-in card takes it back. */
export function phaseOf(page: Pick<Document, "querySelector"> | null | undefined, last: FramePhase): FramePhase {
  if (page?.querySelector(".acpmux-browser-sign-in")) return "signin";
  if (page?.querySelector(".acpmux-browser-sidebar")) return "ready";
  return last === "ready" ? "ready" : "loading";
}

/** The pane's address for one chat, or for none. */
export function paneAddress(chat: string | null): string {
  return chat ? `/app/?${new URLSearchParams({ session: chat })}` : "/app/";
}

export class ChatFrame {
  phase: FramePhase = "loading";
  private frame: HTMLIFrameElement | null = null;
  private slot: HTMLElement | null = null;
  private chat: string | null = null;
  private delivered: string | null = null;
  private theme: ITheme | null = null;
  private themed: unknown = null;
  private timer: ReturnType<typeof setInterval> | undefined;
  private subscribers = new Set<() => void>();
  private sizes: ResizeObserver | null = null;

  subscribe = (notify: () => void) => {
    this.subscribers.add(notify);
    return () => {
      this.subscribers.delete(notify);
    };
  };
  current = () => this.phase;

  private page(): PaneWindow | null {
    return (this.frame?.contentWindow as PaneWindow | null) ?? null;
  }

  /** Lays the pane over `slot` with `chat` in it; the first call loads the pane. */
  show(slot: HTMLElement, chat: string | null, token: string, title: string) {
    this.slot = slot;
    this.chat = chat;
    if (!this.frame) {
      const frame = document.createElement("iframe");
      frame.className = "chat-frame";
      frame.allow = "clipboard-read; clipboard-write; microphone";
      frame.addEventListener("load", () => this.loaded());
      frame.src = `${paneAddress(chat)}#token=${token}`;
      this.delivered = chat;
      this.frame = frame;
      slot.closest(".app")?.append(frame);
      this.timer = setInterval(() => this.poll(), POLL_MS);
    } else if (this.phase === "ready") this.deliver();
    this.frame.title = title;
    this.sizes?.disconnect();
    this.sizes = new ResizeObserver(() => this.place());
    this.sizes.observe(slot);
    this.place();
  }

  /** The slot left the screen; the pane stays loaded behind it. */
  hide(slot: HTMLElement) {
    if (this.slot !== slot) return;
    this.slot = null;
    this.sizes?.disconnect();
    this.place();
  }

  /** The pane exactly over its slot. */
  place = () => {
    if (!this.frame) return;
    const app = this.frame.parentElement?.getBoundingClientRect();
    const box = this.slot?.getBoundingClientRect();
    const style = this.frame.style;
    // `visibility`, not `display`: a hidden frame keeps its layout, scroll place and socket.
    style.visibility = box?.width && box.height ? "visible" : "hidden";
    if (!box?.width || !app) return;
    style.left = `${box.left - app.left}px`;
    style.top = `${box.top - app.top}px`;
    style.width = `${box.width}px`;
    style.height = `${box.height}px`;
  };

  setTheme(theme: ITheme | null) {
    this.theme = theme;
    this.poll();
  }

  /** Drops the pane; the next `show` loads a new one. */
  reset() {
    clearInterval(this.timer);
    this.frame?.remove();
    this.frame = null;
    this.themed = null;
    this.setPhase("loading");
  }

  /** Starts a chat in the pane and answers its session. */
  async start(): Promise<string> {
    const session = await this.page()?.cmuxAcpmuxActions?.["chat.new"]?.({});
    if (typeof session !== "string" || !session) throw new Error("the chat did not start");
    this.chat = this.delivered = session;
    return session;
  }

  async send(text: string, session: string): Promise<void> {
    const send = this.page()?.cmuxAcpmuxActions?.["chat.send"];
    if (!send) throw new Error("the chat is not ready");
    await send({ text, expectedSessionId: session });
  }

  private loaded() {
    const page = this.page();
    if (!page) return;
    const style = page.document.createElement("style");
    style.textContent = STYLE;
    page.document.head.append(style);
    // A link out of the pane opens beside this page: inside the frame it would replace the pane.
    page.addEventListener(
      "click",
      (event) => {
        const anchor = event.composedPath().find((node) => (node as Element).tagName === "A") as
          | HTMLAnchorElement
          | undefined;
        if (!anchor || !/^https?:$/.test(anchor.protocol) || anchor.origin === location.origin) return;
        event.preventDefault();
        event.stopPropagation();
        window.open(anchor.href, "_blank", "noopener,noreferrer");
      },
      true,
    );
    // The pane follows the phone's light or dark; the Mac's theme goes back on top of it.
    page.matchMedia("(prefers-color-scheme: dark)").addEventListener("change", () => {
      this.themed = null;
      setTimeout(() => this.poll());
    });
    this.poll();
  }

  private poll() {
    const page = this.page();
    if (page?.cmuxAcpmuxBridge && this.themed !== (this.theme ?? "default")) {
      page.cmuxAcpmuxBridge.applyTheme(paneTheme(this.theme));
      this.themed = this.theme ?? "default";
    }
    const phase = phaseOf(page?.document, this.phase);
    if (phase === this.phase) return;
    this.setPhase(phase);
    // The chat picked while the person was signing in.
    if (phase === "ready") this.deliver();
  }

  private setPhase(phase: FramePhase) {
    this.phase = phase;
    for (const notify of this.subscribers) notify();
  }

  /** Switches the loaded pane by its own Back and Forward path (browser/routes.ts), no reload. */
  private deliver() {
    const page = this.page();
    if (!page || !this.chat || this.chat === this.shownChat(page)) return;
    this.delivered = this.chat;
    page.history.replaceState(null, "", paneAddress(this.chat));
    page.dispatchEvent(new PopStateEvent("popstate"));
  }

  /** The chat in the pane: its address changes when it moves by itself (a fork, a hand-off). */
  private shownChat(page: PaneWindow): string | null {
    const address = new URLSearchParams(page.location.search).get("session");
    return address === this.delivered ? address : null;
  }
}
