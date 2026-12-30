// A harness's own icon (user 12922): acpmux resolves one per harness (`iconSpec` on each
// `_acpmux/harnesses` entry, cmux-tui/crates/acpmux/src/config/harness_icon.rs): the icon its
// profile sets (an agent mark, an emoji, an SF Symbol or an image), else the mark of the agent
// its command runs, else a monogram in a hue stable for its id. The page keeps the last list it
// read here, so every AgentMark given a harness id draws that icon with no prop threading.

/** `session`: a chat's own icon (acpmux `SessionSummary.icon`, session_icon.rs), which has the same shape. */
export type HarnessIconSource = "profile" | "id" | "command" | "family" | "default" | "session";

/** The image types an icon arrives as: a harness's SVG or PNG, and a session's ICO or JPEG too. */
export type HarnessIconImageMime = "image/png" | "image/svg+xml" | "image/x-icon" | "image/jpeg";
const IMAGE_MIMES = new Set(["image/png", "image/svg+xml", "image/x-icon", "image/jpeg"]);

export type HarnessIconSpec =
  | { kind: "brand"; brand: string; source: HarnessIconSource }
  | { kind: "glyph"; name: string; source: HarnessIconSource }
  | { kind: "emoji"; text: string; source: HarnessIconSource }
  /** `text` and `hue`: the monogram a page that cannot draw SF Symbols shows instead. */
  | { kind: "symbol"; name: string; text: string; hue: number; source: HarnessIconSource }
  | { kind: "image"; mime: HarnessIconImageMime; data: string; source: HarnessIconSource }
  | { kind: "monogram"; text: string; hue: number; source: HarnessIconSource };

const SOURCES = new Set(["profile", "id", "command", "family", "default", "session"]);
const str = (value: unknown, max = 256): value is string =>
  typeof value === "string" && value.length > 0 && value.length <= max;
const hueOf = (value: unknown) =>
  typeof value === "number" && Number.isInteger(value) && value >= 0 && value < 360 ? value : undefined;

/** The `iconSpec` of one `_acpmux/harnesses` entry, or undefined when it is malformed. */
export function parseHarnessIconSpec(value: unknown): HarnessIconSpec | undefined {
  if (!value || typeof value !== "object") return undefined;
  const v = value as Record<string, unknown>;
  const source = (SOURCES.has(v.source as string) ? v.source : "default") as HarnessIconSource;
  switch (v.kind) {
    case "brand":
      return str(v.brand, 64) ? { kind: "brand", brand: v.brand, source } : undefined;
    case "glyph":
      return v.name === "terminal" || v.name === "generic" ? { kind: "glyph", name: v.name, source } : undefined;
    case "emoji":
      return str(v.text, 32) ? { kind: "emoji", text: v.text, source } : undefined;
    case "symbol": {
      const hue = hueOf(v.hue);
      return str(v.name, 128) && str(v.text, 4) && hue !== undefined
        ? { kind: "symbol", name: v.name, text: v.text, hue, source }
        : undefined;
    }
    case "image":
      return IMAGE_MIMES.has(v.mime as string) && str(v.data, 400_000)
        ? { kind: "image", mime: v.mime as HarnessIconImageMime, data: v.data, source }
        : undefined;
    case "monogram": {
      const hue = hueOf(v.hue);
      return str(v.text, 4) && hue !== undefined ? { kind: "monogram", text: v.text, hue, source } : undefined;
    }
    default:
      return undefined;
  }
}

/**
 * A chat's own icon (acpmux `SessionSummary.icon`: an emoji, an SF Symbol, an agent mark or an
 * image, `acpmux icon`), read with the harness icon reader: it has the same shape, so every mark
 * draws it with the same renderer. Undefined when absent or malformed (the harness mark draws).
 */
export function parseSessionIcon(value: unknown): HarnessIconSpec | undefined {
  const spec = parseHarnessIconSpec(value);
  // A chat's icon is never a bare glyph or a monogram: the daemon sends neither.
  return spec && spec.kind !== "glyph" && spec.kind !== "monogram" ? spec : undefined;
}

/**
 * The mark id of a model provider's brand ("provider:particle"), for a picker entry or chip that shows the provider
 * and not a harness. A bare brand id is also a harness id a person may have made ("particle", a profile of their
 * own with `icon = "opencode"`), and a profile's icon wins over the brand its id suggests (AgentMark): the Cloud
 * picker's Particle entry then drew that profile's icon. This id names no harness, so only the brand answers it.
 */
export const providerMarkId = (brand: string): string => `provider:${brand}`;

/** A `data:` URL of an image icon (the pages' CSP allows `data:` images only). */
export function harnessIconImageURL(spec: Extract<HarnessIconSpec, { kind: "image" }>): string {
  return `data:${spec.mime};base64,${spec.data}`;
}

/** The monogram disc's colors for `hue` on a light or dark surface. */
export function monogramColors(hue: number, dark: boolean): { background: string; color: string } {
  return dark
    ? { background: `hsl(${hue} 45% 38%)`, color: "#fff" }
    : { background: `hsl(${hue} 55% 46%)`, color: "#fff" };
}

const CLOUD_BRIDGE = "cloud-v2";

// Replaced, never mutated, on each change: the map is the useSyncExternalStore snapshot, so a
// compiled (memoized) component that reads it re-renders when an icon changes.
const EMPTY_ICONS: ReadonlyMap<string, HarnessIconSpec> = new Map();
let icons: ReadonlyMap<string, HarnessIconSpec> = EMPTY_ICONS;
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

function notifyListeners(): void {
  const size = listeners.size;
  if (size === 0) return;
  if (size === 1) {
    for (const listener of listeners) {
      listener();
      return;
    }
  }
  let snapshot = listenersSnapshot;
  if (snapshot === null) {
    snapshot = Array.from(listeners);
    listenersSnapshot = snapshot;
  }
  for (let i = 0; i < snapshot.length; i += 1) {
    const notify = snapshot[i]!;
    if (listeners.has(notify)) notify();
  }
}

function same(a: HarnessIconSpec | undefined, b: HarnessIconSpec | undefined): boolean {
  if (a === b) return true;
  if (!a || !b || a.kind !== b.kind || a.source !== b.source) return false;
  switch (a.kind) {
    case "brand":
      return a.brand === (b as Extract<HarnessIconSpec, { kind: "brand" }>).brand;
    case "glyph":
      return a.name === (b as Extract<HarnessIconSpec, { kind: "glyph" }>).name;
    case "emoji":
      return a.text === (b as Extract<HarnessIconSpec, { kind: "emoji" }>).text;
    case "symbol": {
      const other = b as Extract<HarnessIconSpec, { kind: "symbol" }>;
      return a.name === other.name && a.text === other.text && a.hue === other.hue;
    }
    case "image": {
      const other = b as Extract<HarnessIconSpec, { kind: "image" }>;
      return a.mime === other.mime && a.data === other.data;
    }
    case "monogram": {
      const other = b as Extract<HarnessIconSpec, { kind: "monogram" }>;
      return a.text === other.text && a.hue === other.hue;
    }
  }
}

/**
 * Keeps the icons of a harness list the page read: a later list replaces the icon of each harness
 * it names (a removed harness keeps its last icon, so its old chats still draw it). Listeners run
 * only when an icon changed.
 */
export function rememberHarnessIcons(entries: readonly { id: string; iconSpec?: HarnessIconSpec }[]): void {
  let next: Map<string, HarnessIconSpec> | undefined;
  for (let i = 0; i < entries.length; i += 1) {
    const { id, iconSpec } = entries[i]!;
    // cmux's Cloud bridge (`cloud-v2`) is no agent the person picked: the monogram acpmux makes of its profile
    // name ("CV") is drawn nowhere. A chat on it draws its agent's mark where one is known, else no mark.
    if (id === CLOUD_BRIDGE) continue;
    if (!iconSpec || same(icons.get(id), iconSpec)) continue;
    if (!next) next = new Map(icons);
    next.set(id, iconSpec);
  }
  if (!next) return;
  icons = next;
  notifyListeners();
}

/** The icon acpmux resolved for harness `id`, if the page has read one (outside render). */
export function harnessIcon(id: string | undefined): HarnessIconSpec | undefined {
  return id ? icons.get(id) : undefined;
}

export function subscribeHarnessIcons(listener: () => void): () => void {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}

/** Every remembered icon, by harness id: the useSyncExternalStore snapshot render reads. */
export const harnessIconsSnapshot = (): ReadonlyMap<string, HarnessIconSpec> => icons;

// SF Symbol images (user 12922): the pages cannot draw an SF Symbol, so the host draws it once as a
// black template PNG and answers a `data:` URL (the agent pane's `harness.symbol` op, Settings'
// `agents.run {action: "symbol"}`). A page registers its host with `setHarnessSymbolHost`; a mark
// draws the symbol as a CSS mask in its text color, and its monogram until the answer arrives or
// when the host has none (an older app, a name this Mac cannot draw).

type SymbolHost = (name: string) => Promise<string | null>;
let symbolHost: SymbolHost | undefined;
// A request belongs to exactly one host generation; a retired host's response is ignored.
let symbolHostRevision = 0;
const EMPTY_SYMBOLS: ReadonlyMap<string, string | null> = new Map();
let symbols: ReadonlyMap<string, string | null> = EMPTY_SYMBOLS;
const asked = new Set<string>();

/** The page's host for symbol images. Returns a release for its own registration only. */
export function setHarnessSymbolHost(host: SymbolHost | undefined): () => void {
  symbolHostRevision++;
  symbolHost = host;
  symbols = EMPTY_SYMBOLS;
  asked.clear();
  notifyListeners();
  return () => {
    // An older page may unmount after another page has registered a new host.
    if (symbolHost === host) setHarnessSymbolHost(undefined);
  };
}

/** A mounted mark re-asks its host when it changes, without re-asking on every icon response. */
export const harnessSymbolHostSnapshot = (): number => symbolHostRevision;

/** Every symbol image answered so far (a useSyncExternalStore snapshot). */
export const harnessSymbolsSnapshot = (): ReadonlyMap<string, string | null> => symbols;

/** Asks the host for `name`'s image once; a failed ask is not kept, so a later mark asks again. */
export function loadHarnessSymbol(name: string): void {
  if (!symbolHost || asked.has(name) || symbols.has(name)) return;
  asked.add(name);
  const generation = symbolHostRevision;
  const host = symbolHost;
  host(name).then(
    (src) => {
      if (generation !== symbolHostRevision) return;
      asked.delete(name);
      const next = new Map(symbols);
      next.set(name, typeof src === "string" && src.startsWith("data:image/png;base64,") ? src : null);
      symbols = next;
      notifyListeners();
    },
    () => {
      // A rejected request from the old host must not unlock the new host's in-flight request.
      if (generation === symbolHostRevision) asked.delete(name);
    },
  );
}
