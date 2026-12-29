// glass-host: dependency-free declarative native glass bridge over `transport`, coalescing reports per rAF.

/** How dense a surface's glass is: a popover (cards, pickers, panels), a menu, or a chip (tooltips). */
export type GlassLevel = "popover" | "menu" | "chip";
export const GLASS_LEVELS: readonly GlassLevel[] = ["popover", "menu", "chip"];

/** A box in the page's viewport, CSS pixels from its top-left. */
export type GlassRect = { left: number; top: number; right: number; bottom: number };

/** One open surface as the app receives it. */
export type GlassSurfaceState = GlassRect & { id: string; level: GlassLevel; radius: number; opacity: number };

/** Sends the full surface list to the app; rejection stops reporting and falls back. */
export type GlassTransport = (surfaces: GlassSurfaceState[]) => Promise<unknown>;

/** Surface lifecycle phase: pending first draw, drawn on native glass, or fallen back. */
export type GlassSurfacePhase = "pending" | "drawn" | "fallback";

export type GlassSurfaceOptions = {
  level?: GlassLevel;
  rect: GlassRect;
  /** Corner radius, CSS pixels. */
  radius?: number;
  /** 0...1, for a fade the page runs. */
  opacity?: number;
};

export interface GlassSurface {
  readonly id: string;
  /** The phase now; `ready` settles when it leaves "pending". */
  readonly phase: GlassSurfacePhase;
  /** Resolves true once the app drew this surface, false when it fell back. */
  readonly ready: Promise<boolean>;
  /** Moves the surface to `rect` (its size included). */
  position(rect: GlassRect): void;
  /** Keeps the top-left corner and changes the size. */
  resize(width: number, height: number): void;
  setOpacity(opacity: number): void;
  setRadius(radius: number): void;
  /** Closes the surface; the app removes its glass with the next report. */
  close(): void;
}

/** The page's window, with the observer constructors the host makes its observers from (a frame's own). */
export type GlassHostWindow = Window & {
  ResizeObserver?: typeof ResizeObserver;
  MutationObserver: typeof MutationObserver;
};

export type GlassHostOptions = {
  transport: GlassTransport;
  /** The page's window (rAF, timers). Defaults to `globalThis.window`. */
  view?: GlassHostWindow;
  /** How long a new surface waits for the app before it falls back, ms. */
  deadlineMs?: number;
  /** Whether native glass applies now; false falls every surface back. Defaults to true. */
  applies?: () => boolean;
};

export interface GlassHost {
  /** Opens a surface at a box you keep current. */
  open(options: GlassSurfaceOptions): GlassSurface;
  /** Opens a surface tracking `element`'s box/radius/opacity and marks `data-glass-host` phase. */
  attach(element: Element, options?: { level?: GlassLevel }): GlassSurface;
  /** Attaches every element under `root` with a `data-glass-level` attribute, now and as they mount. */
  observe(root?: ParentNode): () => void;
  /** The surfaces open now. */
  readonly surfaces: readonly GlassSurface[];
  /** Whether the app is still taking reports (false after a refusal or `destroy`). */
  readonly live: boolean;
  /** Closes every surface, sends the empty report, and stops. */
  destroy(): void;
}

/** On an attached element: its phase. */
export const PHASE_ATTRIBUTE = "data-glass-host";
/** Marks an element for `observe`, with its level as the value. */
export const LEVEL_ATTRIBUTE = "data-glass-level";
export const DEFAULT_DEADLINE_MS = 50;
export const MAX_SURFACES = 16;
/** Unchanged frames before an attached element's follow loop stops. */
const STABLE_FRAMES = 3;

/** Stylesheet hiding pending surfaces and dropping own fill/blur once drawn (`--glass-host-fill`; honors `prefers-reduced-transparency: reduce`). */
export const glassHostCss = `
[${PHASE_ATTRIBUTE}="pending"] { filter: opacity(0); }
[${PHASE_ATTRIBUTE}="drawn"] {
  background: var(--glass-host-fill, transparent) !important;
  -webkit-backdrop-filter: none !important;
  backdrop-filter: none !important;
}
`;

const round = (value: number) => Math.round(value * 100) / 100;
const finite = (value: number, fallback: number) => (Number.isFinite(value) ? value : fallback);

function cleanRect(rect: GlassRect): GlassRect {
  const left = finite(rect.left, 0);
  const top = finite(rect.top, 0);
  return {
    left: round(left),
    top: round(top),
    right: round(Math.max(left, finite(rect.right, left))),
    bottom: round(Math.max(top, finite(rect.bottom, top))),
  };
}

function sameGlassSurfaceStates(a: readonly GlassSurfaceState[], b: readonly GlassSurfaceState[]): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    const x = a[i]!;
    const y = b[i]!;
    if (
      x.id !== y.id ||
      x.level !== y.level ||
      x.left !== y.left ||
      x.top !== y.top ||
      x.right !== y.right ||
      x.bottom !== y.bottom ||
      x.radius !== y.radius ||
      x.opacity !== y.opacity
    ) {
      return false;
    }
  }
  return true;
}

type Entry = {
  surface: SurfaceImpl;
  state: Omit<GlassSurfaceState, "id">;
  /** An attached element's reader: its box, radius and opacity now, or none while it is not shown. */
  read?: () => Omit<GlassSurfaceState, "id" | "level"> | undefined;
  element?: Element;
  timer?: ReturnType<typeof setTimeout>;
};

class SurfaceImpl implements GlassSurface {
  phase: GlassSurfacePhase = "pending";
  readonly ready: Promise<boolean>;
  settle!: (drawn: boolean) => void;
  constructor(
    readonly id: string,
    private readonly host: Host,
  ) {
    this.ready = new Promise<boolean>((resolve) => (this.settle = resolve));
  }
  position(rect: GlassRect) {
    this.host.change(this.id, { ...cleanRect(rect) });
  }
  resize(width: number, height: number) {
    const state = this.host.stateOf(this.id);
    if (!state) return;
    this.host.change(this.id, cleanRect({ ...state, right: state.left + width, bottom: state.top + height }));
  }
  setOpacity(opacity: number) {
    this.host.change(this.id, { opacity: round(Math.min(1, Math.max(0, finite(opacity, 1)))) });
  }
  setRadius(radius: number) {
    this.host.change(this.id, { radius: round(Math.max(0, finite(radius, 0))) });
  }
  close() {
    this.host.close(this.id);
  }
}

/** What moves an attached element without resizing it (``Host.follow``). */
const FOLLOW_EVENTS = ["transitionrun", "transitionend", "animationstart"] as const;

class Host implements GlassHost {
  private readonly entries = new Map<string, Entry>();
  private readonly view: GlassHostWindow;
  private stopFollowing?: () => void;
  private readonly transport: GlassTransport;
  private readonly deadline: number;
  private readonly applies: () => boolean;
  private nextId = 0;
  private frame = 0;
  private soon = false;
  private stable = 0;
  private sent: GlassSurfaceState[] = [];
  private resizeObserver: ResizeObserver | undefined;
  private observedElements = new Map<Element, number>();
  live = true;

  constructor(options: GlassHostOptions) {
    const view = options.view ?? (globalThis.window as GlassHostWindow | undefined);
    if (!view) throw new Error("glass-host: no window");
    this.view = view;
    this.transport = options.transport;
    this.deadline = options.deadlineMs ?? DEFAULT_DEADLINE_MS;
    this.applies = options.applies ?? (() => true);
  }

  get surfaces(): readonly GlassSurface[] {
    return [...this.entries.values()].map((entry) => entry.surface);
  }

  stateOf(id: string) {
    return this.entries.get(id)?.state;
  }

  open(options: GlassSurfaceOptions): GlassSurface {
    return this.add({
      level: options.level ?? "popover",
      ...cleanRect(options.rect),
      radius: round(Math.max(0, options.radius ?? 0)),
      opacity: round(Math.min(1, Math.max(0, options.opacity ?? 1))),
    });
  }

  attach(element: Element, options: { level?: GlassLevel } = {}): GlassSurface {
    const view = this.view;
    const read = () => {
      if (!element.isConnected || element.closest("[hidden]")) return undefined;
      const style = view.getComputedStyle(element);
      if (style.display === "none" || style.visibility === "hidden") return undefined;
      const box = element.getBoundingClientRect();
      if (!(box.width > 0 && box.height > 0)) return undefined;
      const radius = Number.parseFloat(style.borderTopLeftRadius) || 0;
      return {
        ...cleanRect(box),
        radius: round(Math.min(radius, box.width / 2, box.height / 2)),
        opacity: round(Math.min(1, Math.max(0, finite(Number.parseFloat(style.opacity), 1)))),
      };
    };
    const first = this.pageHidden() ? undefined : read();
    const level = options.level ?? (element.getAttribute(LEVEL_ATTRIBUTE) as GlassLevel | null) ?? "popover";
    const surface = this.add(
      { level, ...(first ?? { left: 0, top: 0, right: 0, bottom: 0, radius: 0, opacity: 0 }) },
      { read, element },
    );
    element.setAttribute(PHASE_ATTRIBUTE, surface.phase);
    if (typeof view.ResizeObserver === "function") {
      const count = this.observedElements.get(element) ?? 0;
      this.observedElements.set(element, count + 1);
      if (count === 0) {
        this.resizeObserver ??= new view.ResizeObserver(() => this.kick());
        this.resizeObserver.observe(element);
      }
    }
    this.follow();
    return surface;
  }

  observe(root: ParentNode = this.view.document): () => void {
    const selector = `[${LEVEL_ATTRIBUTE}]`;
    const attached = new Map<Element, GlassSurface>();
    const adopt = (element: Element) => {
      if (attached.has(element) || !GLASS_LEVELS.includes(element.getAttribute(LEVEL_ATTRIBUTE) as GlassLevel)) return;
      attached.set(element, this.attach(element));
    };
    const scan = (node: Node) => {
      if (node.nodeType !== 1) return;
      const element = node as Element;
      if (element.matches(selector)) adopt(element);
      for (const inner of element.querySelectorAll(selector)) adopt(inner);
    };
    for (const element of root.querySelectorAll(selector)) adopt(element);
    const observer = new this.view.MutationObserver((records) => {
      for (const record of records) {
        for (const node of record.addedNodes) scan(node);
        if (record.type === "attributes") scan(record.target);
      }
      for (const [element, surface] of attached)
        if (!element.isConnected || !element.hasAttribute(LEVEL_ATTRIBUTE)) {
          surface.close();
          attached.delete(element);
        }
      this.kick();
    });
    observer.observe(root as Node, {
      childList: true,
      subtree: true,
      attributes: true,
      attributeFilter: [LEVEL_ATTRIBUTE],
    });
    return () => {
      observer.disconnect();
      for (const surface of attached.values()) surface.close();
      attached.clear();
    };
  }

  change(id: string, patch: Partial<Omit<GlassSurfaceState, "id">>) {
    const entry = this.entries.get(id);
    if (!entry) return;
    entry.state = { ...entry.state, ...patch };
    if (this.pageHidden() && !this.hasAttached()) this.flushSoon();
    else this.kick();
  }

  private hasAttached(): boolean {
    for (const entry of this.entries.values()) {
      if (entry.read) return true;
    }
    return false;
  }

  close(id: string) {
    const entry = this.entries.get(id);
    if (!entry) return;
    if (entry.timer !== undefined) clearTimeout(entry.timer);
    if (entry.element) {
      const count = this.observedElements.get(entry.element);
      if (count !== undefined) {
        if (count <= 1) {
          this.observedElements.delete(entry.element);
          if (this.observedElements.size === 0) {
            this.resizeObserver?.disconnect();
            this.resizeObserver = undefined;
          } else {
            this.resizeObserver?.unobserve?.(entry.element);
          }
        } else {
          this.observedElements.set(entry.element, count - 1);
        }
      }
      entry.element.removeAttribute(PHASE_ATTRIBUTE);
    }
    if (entry.surface.phase === "pending") this.setPhase(entry, "fallback");
    this.entries.delete(id);
    if (!this.hasAttached()) {
      this.stopFollowing?.();
      this.stopFollowing = undefined;
    }
    if (this.pageHidden() && this.sent.length > 0) this.flushSoon();
    else this.kick();
  }

  /** Tracks scrolls, resizes, style/class changes, and page visibility while any element is attached. */
  private follow() {
    if (this.stopFollowing) return;
    const view = this.view;
    const doc = view.document;
    const root = doc.documentElement;
    const affectsTracked = (target: EventTarget | null) => {
      if (target === view || target === doc || target === root || target === doc.body) return true;
      if (!target || typeof (target as Node).contains !== "function") return true;
      const node = target as Node;
      for (const entry of this.entries.values()) {
        if (!entry.element) continue;
        if (!entry.element.isConnected || node === entry.element || node.contains(entry.element)) return true;
      }
      return false;
    };
    const kick = () => this.kick();
    const onVis = () => {
      if (this.pageHidden()) {
        if (this.frame) {
          view.cancelAnimationFrame(this.frame);
          this.frame = 0;
        }
      } else this.kick();
    };
    const onScroll = (event: Event) => affectsTracked(event.target) && this.kick();
    const removal = new view.MutationObserver((records) => {
      let tracked = false;
      for (const record of records) {
        if (record.target === root && record.attributeName === "data-cmux-page-hidden") {
          onVis();
          return;
        }
        if (!tracked && affectsTracked(record.target)) tracked = true;
      }
      if (tracked) this.kick();
    });
    removal.observe(doc, {
      childList: true,
      subtree: true,
      attributes: true,
      attributeFilter: ["style", "class", "data-cmux-page-hidden"],
    });
    doc.addEventListener("visibilitychange", onVis);
    view.addEventListener("scroll", onScroll, { capture: true, passive: true });
    view.addEventListener("resize", kick, { passive: true });
    for (const type of FOLLOW_EVENTS) doc.addEventListener(type, kick, true);
    this.stopFollowing = () => {
      removal.disconnect();
      doc.removeEventListener("visibilitychange", onVis);
      view.removeEventListener("scroll", onScroll, { capture: true });
      view.removeEventListener("resize", kick);
      for (const type of FOLLOW_EVENTS) doc.removeEventListener(type, kick, true);
    };
  }

  destroy() {
    for (const id of this.entries.keys()) this.close(id);
    this.resizeObserver?.disconnect();
    this.resizeObserver = undefined;
    this.observedElements.clear();
    if (this.frame) this.view.cancelAnimationFrame(this.frame);
    this.frame = 0;
    if (this.live && this.sent.length > 0) void this.transport([]).catch(() => undefined);
    this.live = false;
  }

  private startDeadline(entry: Entry) {
    if (entry.timer !== undefined || entry.surface.phase !== "pending" || !this.live) return;
    entry.timer = setTimeout(() => {
      entry.timer = undefined;
      if (entry.surface.phase !== "pending") return;
      this.setPhase(entry, "fallback");
      // Its glass may be on its way: the next report goes without it, so a late app takes it away.
      this.flushSoon();
    }, this.deadline);
  }

  private add(state: Omit<GlassSurfaceState, "id">, extra: Pick<Entry, "read" | "element"> = {}): GlassSurface {
    const surface = new SurfaceImpl(`g${++this.nextId}`, this);
    const entry: Entry = { surface, state, ...extra };
    this.entries.set(surface.id, entry);
    if (!this.live) this.setPhase(entry, "fallback");
    else if (!(entry.read && this.pageHidden())) this.startDeadline(entry);
    this.flushSoon();
    return surface;
  }

  private setPhase(entry: Entry, phase: GlassSurfacePhase) {
    if (entry.surface.phase === phase) return;
    const was = entry.surface.phase;
    entry.surface.phase = phase;
    entry.element?.setAttribute(PHASE_ATTRIBUTE, phase);
    if (was === "pending") {
      if (entry.timer !== undefined) clearTimeout(entry.timer);
      entry.timer = undefined;
      entry.surface.settle(phase === "drawn");
    }
  }

  /** A new surface reports at the end of this task, not a frame later: the open costs one round trip to
   * the app, no frame of waiting. Changes in the same task (open, then position) still go as one. */
  private flushSoon() {
    if (this.soon || !this.live) return;
    this.soon = true;
    queueMicrotask(() => {
      this.soon = false;
      if (this.frame) this.view.cancelAnimationFrame(this.frame);
      this.tick();
    });
  }

  private pageHidden() {
    const d = this.view.document;
    return d?.visibilityState === "hidden" || d?.documentElement?.hasAttribute?.("data-cmux-page-hidden") === true;
  }
  private kick() {
    this.stable = 0;
    if (!this.frame && this.live && !this.pageHidden()) this.frame = this.view.requestAnimationFrame(() => this.tick());
  }
  private tick() {
    this.frame = 0;
    const changed = this.report();
    this.stable = changed ? 0 : this.stable + 1;
    if (this.hasAttached() && this.stable < STABLE_FRAMES && this.live && !this.pageHidden())
      this.frame = this.view.requestAnimationFrame(() => this.tick());
  }

  /** Sends the list if it changed; true when it did. */
  private report(): boolean {
    if (!this.live) return false;
    const applies = this.applies();
    const hidden = this.pageHidden();
    const states: GlassSurfaceState[] = [];
    const entries: Entry[] = [];
    for (const [id, entry] of this.entries) {
      if (entry.read) {
        if (hidden) {
          if (entry.element && !entry.element.isConnected) {
            this.close(id);
          }
          continue;
        }
        if (entry.surface.phase === "pending") this.startDeadline(entry);
        const now = entry.read();
        if (!now) {
          if (entry.element && !entry.element.isConnected) {
            this.close(id);
            continue;
          }
        } else entry.state = { ...entry.state, ...now };
        if (!now) continue;
      }
      if (!applies) {
        this.setPhase(entry, "fallback");
        continue;
      }
      // A surface that fell back keeps the page's own look for as long as it is open: the app's
      // glass coming in late would change it after it showed.
      if (entry.surface.phase === "fallback") continue;
      if (states.length >= MAX_SURFACES) continue;
      states.push({ id, ...entry.state });
      entries.push(entry);
    }
    if (sameGlassSurfaceStates(states, this.sent)) return false;
    this.sent = states;
    this.transport(states).then(
      () => {
        if (!this.live) return;
        for (const entry of entries)
          if (this.entries.get(entry.surface.id) === entry && entry.surface.phase === "pending")
            this.setPhase(entry, "drawn");
      },
      () => {
        // The app cannot draw it: every surface, now and later, keeps the page's own look.
        this.live = false;
        for (const entry of this.entries.values()) this.setPhase(entry, "fallback");
      },
    );
    return true;
  }
}

/** Makes a glass host that reports through `transport`. */
export function createGlassHost(options: GlassHostOptions): GlassHost {
  return new Host(options);
}
