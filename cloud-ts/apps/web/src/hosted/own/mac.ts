import { useEffect, useSyncExternalStore } from "react";
import { doubtAccount } from "../../api/http.ts";
import { retryMs } from "../../retry.ts";
import { scopeUser } from "../../scope.ts";
import type { TermLink, ViewHandlers } from "../../terminals.tsx";
import type { Circuit, End } from "./circuit.ts";
import { base64, enrolledKey, unbase64 } from "./key.ts";
import type { OwnMachine } from "./machines.ts";

// The cmux session of one own Mac: its workspaces, terminals and chats (chats.ts), in the session's own protocol
// (cmux-tui/spec/commands.md) over a circuit. Nothing of it is saved in this browser.

export type MacState =
  | { k: "connecting" }
  /** This browser was just added: the Mac hears of it within a minute. */
  | { k: "waiting" }
  | { k: "open" }
  | { k: "lost" }
  | { k: "refused"; code: string; text: string }
  /** This browser has no key, or it was removed. */
  | { k: "no-key" };
export type MacTerminal = { surface: number; title: string };
/** An agent tab of the Mac's own app. `session` is null until its first message; `host` names that app. */
export type MacAgent = { surface: number; host: string; harness: string; session: string | null };
export type MacWorkspace = { id: number; name: string; terminals: MacTerminal[]; agents: MacAgent[] };

/** A Mac asks the platform for the person's browsers every 30 s; the platform's own answer can be 15 s old. */
export const LEARN_MS = 75_000;
const LEARN_RETRY_MS = 3_000;
const REFUSED_RETRY_MS = 15_000;
const PING_MS = 30_000;
const ANSWER_MS = 20_000;
/** A Mac that no page shows is let go after this, so a click from one to the next page keeps it. */
const LINGER_MS = 10_000;
const CAPABILITIES = ["view-attachment-lease-v1", "view-attachment-detach-v1", "conversation-tabs-v1", "agent-session-tabs-v1"];
const PASTE_BYTES = 48 * 1024;

export type Rec = Record<string, unknown>;
export const rec = (v: unknown): Rec => (v && typeof v === "object" ? (v as Rec) : {});
export const list = (v: unknown): Rec[] => (Array.isArray(v) ? v.map(rec) : []);
export const words = (...vs: unknown[]) => vs.find((v): v is string => typeof v === "string" && !!v.trim()) ?? "";
/** An id is a u64 on the Mac. One that JavaScript cannot hold is left out, never rounded to another. */
export const idOf = (v: unknown): number | null => (typeof v === "number" && Number.isSafeInteger(v) ? v : null);

/** What the page shows of the session's tree: each workspace, its live terminals and its agent tabs. */
export function readTree(tree: unknown): MacWorkspace[] {
  return list(rec(tree).workspaces).flatMap((w) => {
    const id = idOf(w.id);
    if (id === null) return [];
    const tabs = list(w.screens).flatMap((s) => list(s.panes)).flatMap((p) => list(p.tabs));
    const terminals = tabs.flatMap((t) => {
      const surface = idOf(t.surface);
      return surface === null || t.kind !== "pty" || t.dead === true ? [] : [{ surface, title: words(t.name, t.title, t.cwd) || "Terminal" }];
    });
    const agents = tabs.flatMap((t) => {
      const surface = idOf(t.surface);
      const agent = rec(rec(t.conversation).agent_session);
      const host = words(agent.host);
      return surface === null || !host.startsWith("install:") || t.dead === true ? [] : [{ surface, host, harness: words(agent.harness), session: words(agent.session) || null }];
    });
    return [{ id, name: words(w.title, w.label, w.name) || "Workspace", terminals, agents }];
  });
}

/** The Mac answered, and the answer is no. Every other failure is a lost connection. */
export class Refusal extends Error {
  constructor(
    message: string,
    readonly code: string,
    readonly data: Rec = {},
  ) {
    super(message);
  }
}
/** Something of the page that follows one tab of the Mac over lost connections. */
export interface Follower {
  readonly surface: number;
  /** The Mac is open: ask for the tab. */
  attach(): void;
  event(name: string, m: Rec): void;
  disconnected(): void;
}
type Waiting = { done(data: unknown): void; failed(error: Error): void };

export class MacLink {
  state: MacState = { k: "connecting" };
  /** Null until the first list. */
  workspaces: MacWorkspace[] | null = null;
  version = 0;
  capabilities = new Set<string>();
  private circuit: Circuit | null = null;
  private readonly listeners = new Set<() => void>();
  private readonly waiting = new Map<number, Waiting>();
  private readonly views = new Map<number, Follower>();
  private seq = 0;
  private closes = 0;
  private over = false;
  private redial: ReturnType<typeof setTimeout> | undefined;
  private relist: ReturnType<typeof setTimeout> | undefined;
  private ping: ReturnType<typeof setInterval> | undefined;

  constructor(
    readonly machine: Pick<OwnMachine, "machine" | "peer_key">,
    private readonly user: string,
  ) {
    void this.dial();
  }

  subscribe = (l: () => void) => {
    this.listeners.add(l);
    return () => void this.listeners.delete(l);
  };
  private changed() {
    this.version++;
    for (const l of this.listeners) l();
  }
  private set(state: MacState) {
    this.state = state;
    this.changed();
  }

  private async dial() {
    const key = await enrolledKey(this.user);
    if (this.over) return;
    if (!key) return this.set({ k: "no-key" });
    const learning = () => Date.now() - (key.enrolledAt ?? 0) < LEARN_MS;
    if (this.state.k !== "refused" || learning()) this.set({ k: learning() ? "waiting" : this.closes ? "lost" : "connecting" });
    const { Circuit } = await import("./circuit.ts");
    if (this.over) return;
    const circuit: Circuit = new Circuit({ machine: this.machine.machine, peerKey: this.machine.peer_key, origin: location.origin, user: this.user }, key, {
      open: () => void this.begin(circuit),
      line: (text) => this.receive(text),
      end: (why) => this.lost(why, learning()),
    });
    this.circuit = circuit;
  }

  private async begin(circuit: Circuit) {
    try {
      const me = rec(await this.ask("identify"));
      this.capabilities = new Set((Array.isArray(me.capabilities) ? me.capabilities : []).map(String));
      await this.ask("set-client-info", { name: "Browser", kind: "browser", device_kind: "browser", device_name: "Browser", capabilities: CAPABILITIES });
      await this.ask("subscribe");
      this.workspaces = readTree(await this.ask("list-workspaces"));
    } catch (error) {
      if (this.circuit === circuit) this.fail(String((error as Error).message));
      return;
    }
    this.closes = 0;
    this.set({ k: "open" });
    for (const view of this.views.values()) view.attach();
    this.ping = setInterval(() => void this.ask("ping").catch(() => {}), PING_MS);
  }

  /** The session answered something this page cannot use, or nothing: start again. */
  private fail(error: string) {
    console.warn("the Mac's session:", error);
    this.circuit?.close();
    this.lost({ k: "lost" }, false);
  }

  private lost(why: End, learning: boolean) {
    clearInterval(this.ping);
    clearTimeout(this.relist);
    this.circuit = null;
    if (this.over) return;
    for (const w of [...this.waiting.values()]) w.failed(new Error("disconnected"));
    for (const view of this.views.values()) view.disconnected();
    this.closes++;
    if (why.k === "signed-out") {
      this.over = true;
      this.set({ k: "lost" });
      return doubtAccount();
    }
    // In the first minute a "no" only means that the Mac has not asked yet, except for a wrong key or its own switch.
    const early = learning && (why.k === "lost" || why.code === "unknown_browser");
    this.set(early ? { k: "waiting" } : why.k === "refused" ? why : { k: "lost" });
    // A browser does not say why a dial failed, and the end of the sign-in can be the reason.
    if (why.k === "lost") doubtAccount();
    this.redial = setTimeout(() => void this.dial(), early ? LEARN_RETRY_MS : why.k === "refused" ? REFUSED_RETRY_MS : retryMs(this.closes));
  }

  private receive(text: string) {
    let m: Rec;
    try {
      m = rec(JSON.parse(text));
    } catch {
      return this.fail("it sent a line that is not JSON");
    }
    if (typeof m.event !== "string") {
      const w = this.waiting.get(Number(m.id));
      if (m.ok === true) w?.done(m.data);
      else w?.failed(new Refusal(words(m.error) || "The Mac refused.", words(m.error_code), rec(m.data)));
      return;
    }
    const surface = idOf(m.surface);
    if (surface !== null) this.views.get(surface)?.event(m.event, m);
    if (/^(tree-changed|title-changed|surface-exited)$/.test(m.event) && this.state.k === "open") this.listSoon();
  }

  private listSoon() {
    clearTimeout(this.relist);
    this.relist = setTimeout(() => {
      this.ask("list-workspaces").then(
        (tree) => {
          this.workspaces = readTree(tree);
          this.changed();
        },
        () => {},
      );
    }, 250);
  }

  /**
   * One command of the session. A Mac that does not answer in time is dialed again, unless the
   * command says how long it can take (`patience`): then only the command fails.
   */
  ask(cmd: string, params: Rec = {}, patience?: number): Promise<unknown> {
    return new Promise((resolve, reject) => {
      const id = ++this.seq;
      const circuit = this.circuit;
      const timer = setTimeout(() => {
        this.waiting.delete(id);
        reject(new Error("The Mac did not answer."));
        if (!patience && this.circuit === circuit && circuit) this.fail(`no answer to ${cmd}`);
      }, patience ?? ANSWER_MS);
      const settle = <T>(f: (v: T) => void) => (v: T) => {
        clearTimeout(timer);
        this.waiting.delete(id);
        f(v);
      };
      const w: Waiting = { done: settle(resolve), failed: settle(reject) };
      this.waiting.set(id, w);
      if (!circuit?.send(JSON.stringify({ ...params, id, cmd }))) w.failed(new Error("disconnected"));
    });
  }

  /** Shows one terminal, and follows it over a lost connection until `detach`. */
  view(surface: number, size: { cols?: number; rows?: number }, h: ViewHandlers): SurfaceView {
    return this.follow(new SurfaceView(this, surface, size, h));
  }
  follow<F extends Follower>(view: F): F {
    this.views.set(view.surface, view);
    if (this.state.k === "open") view.attach();
    return view;
  }
  forget(view: Follower) {
    if (this.views.get(view.surface) === view) this.views.delete(view.surface);
  }
  /** An older Mac cannot end one terminal's stream: only a new connection stops it. */
  restart() {
    if (this.over || !this.circuit) return;
    this.circuit.close();
    this.closes = 0;
    this.lost({ k: "lost" }, false);
  }

  close() {
    this.over = true;
    clearTimeout(this.redial);
    clearTimeout(this.relist);
    clearInterval(this.ping);
    this.circuit?.close();
    this.circuit = null;
    for (const w of [...this.waiting.values()]) w.failed(new Error("disconnected"));
    this.views.clear();
    this.workspaces = null;
  }
}

/** One terminal of the Mac on the page's renderer. The Mac's own terminal answers a program's questions, so this one never does. */
class SurfaceView implements TermLink, Follower {
  next = 0;
  /** Everything counts as replayed: no answer to a program's question goes out from here. */
  readonly info = { head: Number.POSITIVE_INFINITY };
  private lease: string | null = null;
  private shown = false;
  private ended = false;
  private early: Uint8Array[] = [];

  constructor(
    private readonly link: MacLink,
    readonly surface: number,
    private size: { cols?: number; rows?: number },
    private readonly h: ViewHandlers,
  ) {
    h.state?.("connecting");
  }

  attach() {
    this.shown = false;
    this.lease = null;
    const size = this.link.capabilities.has("attach-initial-size") && this.size.cols && this.size.rows ? this.size : {};
    const asked = { ...this.size };
    this.link.ask("attach-surface", { surface: this.surface, ...size }).then(
      (data) => {
        this.lease = words(rec(data).lease) || null;
        if (this.ended) return this.letGo();
        if (this.size.cols !== asked.cols || this.size.rows !== asked.rows) this.sendSize();
      },
      (error: Error) => {
        if (!this.ended && error.message !== "disconnected") this.h.state?.("error", error.message);
      },
    );
  }

  event(name: string, m: Rec) {
    if (this.ended) return;
    if (name === "vt-state" || name === "resized") {
      const { cols, rows } = m;
      this.h.reset?.();
      if (typeof cols === "number" && typeof rows === "number") this.h.grid?.(cols, rows);
      if (!this.shown) {
        this.shown = true;
        this.h.state?.("attached");
      }
      this.draw(words(m.data, m.replay));
      for (const bytes of this.early.splice(0)) this.write(bytes);
    } else if (name === "output" && this.shown) this.draw(words(m.data));
    else if (name === "overflow") this.attach();
    else if (name === "detached" || name === "surface-exited") {
      this.shown = false;
      this.h.state?.("exited", name === "detached" ? "This terminal was closed on the Mac." : undefined);
    }
  }
  private draw(data: string) {
    const bytes = unbase64(data);
    this.next += bytes.length;
    this.h.data(bytes, () => {});
  }

  disconnected() {
    this.shown = false;
    this.lease = null;
    this.h.state?.("disconnected");
  }

  write(data: string | Uint8Array) {
    const bytes = typeof data === "string" ? new TextEncoder().encode(data) : data;
    if (!this.shown) return void (this.next === 0 && this.early.push(new Uint8Array(bytes)));
    for (let at = 0; at < bytes.length; at += PASTE_BYTES)
      void this.link.ask("send", { surface: this.surface, bytes: base64(bytes.subarray(at, at + PASTE_BYTES)) }).catch(() => {});
  }

  async resize(cols: number, rows: number) {
    if (this.size.cols === cols && this.size.rows === rows) return;
    this.size = { cols, rows };
    if (this.shown) this.sendSize();
  }
  private sendSize() {
    const at = { surface: this.surface, ...this.size };
    void (this.lease ? this.link.ask("resize-attached-view", { ...at, lease: this.lease }) : this.link.ask("resize-surface", at)).catch(() => {});
  }

  detach() {
    if (this.ended) return;
    this.ended = true;
    this.link.forget(this);
    if (this.shown) this.letGo();
  }
  private letGo() {
    if (this.lease && this.link.capabilities.has("view-attachment-detach-v1")) void this.link.ask("detach-attached-view", { surface: this.surface, lease: this.lease }).catch(() => {});
    else if (this.link.state.k === "open") this.link.restart();
  }
}

// ---------- the page's Macs ----------

type Held = { link: MacLink; users: number; timer?: ReturnType<typeof setTimeout> };
const held = new Map<string, Held>();

/** The page's one connection to this Mac. */
export function macLink(machine: Pick<OwnMachine, "machine" | "peer_key">): MacLink {
  let h = held.get(machine.machine);
  if (h && h.link.machine.peer_key !== machine.peer_key) {
    h.link.close();
    h = undefined;
  }
  if (!h) held.set(machine.machine, (h = { link: new MacLink(machine, scopeUser() ?? ""), users: 0 }));
  return h.link;
}
/** Ends every connection to a Mac at once: the sign-out of this tab or of another one. */
export function closeMacs(): void {
  for (const h of held.values()) {
    clearTimeout(h.timer);
    h.link.close();
  }
  held.clear();
}

export function useMac(machine: OwnMachine): MacLink {
  const link = macLink(machine);
  useEffect(() => {
    const h = held.get(machine.machine);
    if (!h || h.link !== link) return;
    h.users++;
    clearTimeout(h.timer);
    return () => {
      if (--h.users) return;
      h.timer = setTimeout(() => {
        if (held.get(machine.machine) === h) held.delete(machine.machine);
        link.close();
      }, LINGER_MS);
    };
  }, [link, machine.machine]);
  useSyncExternalStore(link.subscribe, () => link.version, () => link.version);
  return link;
}
