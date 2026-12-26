// The page's link to scripts/mac-bridge.mjs: one WebSocket on this origin, the workspace state it
// keeps in step, and a stream per open terminal or chat.
import type { ITheme } from "ghostty-web";

export type Mark = "attention" | "unread" | "working" | null;
export type TabKind = "terminal" | "chat" | "conversation" | "page" | "browser";
export interface MacTab {
  surface: number;
  kind: TabKind;
  title: string;
  url?: string;
  harness?: string;
  here?: boolean;
  /** The acpmux session a chat tab shows; null for a new chat that has not started. */
  session?: string | null;
  page?: string;
  route?: string;
  dead?: boolean;
  mark?: Mark;
  /** It runs on cmux Cloud: closing it here leaves it running. */
  cloud?: boolean;
}
export interface MacPane {
  id: number;
  active: number;
  tabs: MacTab[];
}
export type MacLayout =
  | { type: "leaf"; pane: number }
  | { type: "split"; dir: "right" | "down"; ratio: number; a: MacLayout; b: MacLayout }
  | { type: "stack"; panes: number[]; expanded: number };
export interface MacScreen {
  id: number;
  name: string;
  layout: MacLayout;
  activePane: number | null;
  panes: MacPane[];
}
export interface MacWorkspace {
  id: number;
  key: string;
  name: string;
  color: string | null;
  pinned: boolean;
  mark: Mark;
  cloud?: boolean;
  screens: MacScreen[];
}
export interface CloudState {
  state: "connecting" | "up" | "down" | "signin";
  /** How many closed Cloud tabs and workspaces can come back. */
  closed: number;
}
export type MacRow =
  | { type: "home"; id: string; depth: number }
  | { type: "header"; id: string; title: string; cloud?: boolean }
  | { type: "workspace"; id: string; key: string; depth: number; pinned: boolean; archived: boolean; group?: string }
  | {
      type: "group";
      id: string;
      name: string;
      color: string | null;
      collapsed: boolean;
      pinned: boolean;
      depth: number;
      mark: Mark;
    };
export interface MacState {
  link: "connecting" | "up" | "down";
  workspaces: ReadonlyMap<string, MacWorkspace>;
  rows: MacRow[];
  elsewhere: number;
  /** Whether the bridge serves this Mac's own workspaces too; by default it serves only Cloud. */
  mac?: boolean;
  /** Absent when this Mac's bridge serves no Cloud. */
  cloud?: CloudState;
  /** The bridge asks for a cmux sign-in, so this browser can also sign out. */
  signedIn?: boolean;
  theme: ITheme | null;
}

/** Everything the bridge sends about one surface. */
export interface StreamMessage {
  t: "vt" | "fail" | "ended" | "page" | "record" | "ask" | "changed" | "studio";
  surface: number;
  [key: string]: unknown;
}
type Listener = (message: StreamMessage) => void;

/** A refused command; `cwd` is the folder a refusal is about. */
export class CommandError extends Error {
  code?: string;
  cwd?: string;
  constructor({ error, code, cwd }: { [key: string]: unknown }) {
    super(String(error));
    this.code = code as string | undefined;
    this.cwd = cwd as string | undefined;
  }
}

const HIDDEN_CLOSE_MS = 15_000;
const COMMAND_TIMEOUT_MS = 15_000;
// Starting a chat starts its agent program, and on Cloud its workspace.
const START_TIMEOUT_MS = 90_000;
const SLOW = new Set(["start-chat", "first-message", "cloud-sign-in"]);
// Cloud surfaces have numbers of their own (scripts/cloudState.mjs `CLOUD_BASE`).
const isCloud = (surface: number) => surface >= 2 ** 50;

export interface Answer {
  surface?: number;
  url?: string;
}

export class MacSession {
  state: MacState = { link: "connecting", workspaces: new Map(), rows: [], elsewhere: 0, theme: null };
  private socket: WebSocket | null = null;
  private subscribers = new Set<() => void>();
  private streams = new Map<number, { listener: Listener; open: () => object }>();
  private waiting = new Map<number, { resolve(data: Answer): void; reject(error: Error): void }>();
  private next = 1;
  private attempt = 0;
  private retry: ReturnType<typeof setTimeout> | undefined;
  private hide: ReturnType<typeof setTimeout> | undefined;

  start(): () => void {
    const visible = () => {
      clearTimeout(this.hide);
      // A hidden page lets go of its terminals, so the Mac gets its own window size back.
      if (document.visibilityState === "hidden") this.hide = setTimeout(() => this.socket?.close(), HIDDEN_CLOSE_MS);
      else this.connect();
    };
    document.addEventListener("visibilitychange", visible);
    window.addEventListener("pageshow", visible);
    window.addEventListener("online", visible);
    this.connect();
    return () => {
      document.removeEventListener("visibilitychange", visible);
      window.removeEventListener("pageshow", visible);
      window.removeEventListener("online", visible);
      clearTimeout(this.hide);
      clearTimeout(this.retry);
      const socket = this.socket;
      this.socket = null;
      socket?.close();
    };
  }

  subscribe = (notify: () => void) => {
    this.subscribers.add(notify);
    return () => {
      this.subscribers.delete(notify);
    };
  };
  snapshot = () => this.state;

  private set(patch: Partial<MacState>) {
    this.state = { ...this.state, ...patch };
    for (const notify of this.subscribers) notify();
  }

  private connect() {
    if (this.socket && this.socket.readyState <= WebSocket.OPEN) return;
    clearTimeout(this.retry);
    const socket = new WebSocket(`${location.protocol === "https:" ? "wss" : "ws"}://${location.host}/session`);
    this.socket = socket;
    let first = true;
    socket.onopen = () => {
      for (const { open } of this.streams.values()) this.post(open());
    };
    socket.onmessage = (event: MessageEvent<string>) => {
      const message = JSON.parse(event.data) as { t: string; [key: string]: unknown };
      if (message.t === "state") {
        this.attempt = 0;
        this.apply(message, first);
        first = false;
      } else if (message.t === "theme") this.set({ theme: message.theme as ITheme });
      else if (message.t === "link") {
        if (!message.up) this.set({ link: "down" });
        else if (this.state.workspaces.size) this.set({ link: "up" });
      } else if (message.t === "done") {
        const wait = this.waiting.get(message.id as number);
        this.waiting.delete(message.id as number);
        if (typeof message.error === "string") wait?.reject(new CommandError(message));
        else wait?.resolve(message.data as Answer);
      } else this.streams.get(message.surface as number)?.listener(message as unknown as StreamMessage);
    };
    socket.onclose = () => {
      if (this.socket !== socket) return;
      this.socket = null;
      for (const { reject } of this.waiting.values()) reject(new Error("connection lost"));
      this.waiting.clear();
      this.set({ link: "down" });
      if (document.visibilityState === "hidden") return;
      // A sign-in that ended does not come back by itself: show the page that asks for one.
      if (this.state.signedIn !== false)
        void fetch("/sign-in/state").then(
          ({ status }) => status === 401 && location.reload(),
          () => undefined,
        );
      this.retry = setTimeout(() => this.connect(), Math.min(8000, 400 * 2 ** this.attempt++));
    };
  }

  private apply(message: { [key: string]: unknown }, whole: boolean) {
    const workspaces = new Map(whole ? [] : this.state.workspaces);
    for (const workspace of message.changed as MacWorkspace[]) workspaces.set(workspace.key, workspace);
    for (const key of message.removed as string[]) workspaces.delete(key);
    const sidebar = message.sidebar as Pick<MacState, "rows" | "elsewhere" | "mac" | "cloud" | "signedIn"> | undefined;
    const back = sidebar?.cloud?.state === "up" && this.state.cloud?.state !== "up";
    this.set({ link: "up", workspaces, ...sidebar });
    // What was open on Cloud when its link went, or before it came, opens now.
    if (back) for (const [surface, { open }] of this.streams) if (isCloud(surface)) this.post(open());
  }

  async signOut() {
    await fetch("/sign-out", { method: "POST" }).catch(() => undefined);
    location.reload();
  }

  post(message: object) {
    if (this.socket?.readyState === WebSocket.OPEN) this.socket.send(JSON.stringify(message));
  }

  command(cmd: string, args: object = {}): Promise<Answer> {
    return new Promise((resolve, reject) => {
      if (this.socket?.readyState !== WebSocket.OPEN) return reject(new Error("not connected"));
      const id = this.next++;
      const timer = setTimeout(
        () => {
          this.waiting.delete(id);
          reject(new Error("no answer"));
        },
        SLOW.has(cmd) ? START_TIMEOUT_MS : COMMAND_TIMEOUT_MS,
      );
      const settle =
        <T>(then: (value: T) => void) =>
        (value: T) => {
          clearTimeout(timer);
          then(value);
        };
      this.waiting.set(id, { resolve: settle(resolve), reject: settle(reject) });
      this.post({ t: "cmd", id, cmd, args });
    });
  }

  /** `open` is asked again after every reconnect, so a terminal comes back at its present size. */
  stream(surface: number, open: () => object, listener: Listener): () => void {
    const entry = { listener, open };
    this.streams.set(surface, entry);
    this.post(open());
    return () => {
      if (this.streams.get(surface) !== entry) return;
      this.streams.delete(surface);
      this.post({ t: "shut", surface });
    };
  }
}
