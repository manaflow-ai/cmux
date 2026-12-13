// HOST GLASS: the App draws a floating surface's glass under the page, like its native menus (Leo, 2026-11-06: "why is this not glass? Like the way the native menus are. We can just do
// that, right? Like we're literally in Swift"). In a see-through Chromium page a CSS backdrop-filter
// never reaches the window glass, so a floating `.ui-glass` reads as a flat box (glass.css, "CHROMIUM OVER THE WINDOW GLASS"). A surface marked
// `data-host-glass="<level>"` reports its box (`pane.glass {surfaces}`); the App puts its own glass there, under the page
// (CmuxNextAgentPane AgentPaneView+HostGlass.swift: same material, tint and Reduce Transparency fallback as its popovers), and the page draws content on no fill. Only the presentation crosses; content, layout, focus, keys and dismissal stay in the page.
//
// Content and glass move together (Leo, 2026-11-09: "it loads the placeholder, THEN the content...
// every single time"). A marked surface draws its content in the first frame that paints it
// (`data-host-glass-drawn="1"`, set in the task it mounts in); the App puts its glass there as the
// report arrives and never waits on the page. Waiting for the App's answer showed empty App glass while the page stayed busy after a popup mounted (260 to 530 ms in Leo's
// recording). A surface that goes is withdrawn in the task it goes in. The answer only confirms: a surface unanswered by HOST_GLASS_DEADLINE_MS shows the page's own glass (`data-host-glass-drawn="0"`), so a slow or older App never leaves a menu on no glass.
// That fallback lasts until the App answers (issue 74715, Austin: New Tab's suggestions and its
// composer looked different with Liquid Glass on). It used to last as long as the surface was
// mounted. Then which glass a surface wore came down to whether the App answered within the deadline, and two
// surfaces side by side could each land on a different one: the composer on the App's glass and
// its suggestions on the page's, a near-opaque tint with its own rim, or the reverse. A surface that
// fell back stays in the report, on the page's glass, and takes the App's glass when the App answers a
// report that has it, like one keeping the page's glass (HOST_GLASS_OWN_ATTRIBUTE). The App draws
// before it answers, so for the answer's trip back both glasses lie under the content.
//
// Content first, then glass (Leo, 2026-11-09, on the empty glass box before the This Mac, Cloud and
// permission menus). Chromium's frame reaches the screen one or two frames after the frame that drew it, while the App's glass shows at its next commit, so an immediate report put an empty glass box on screen for a frame or two on every open. A new
// surface is reported once its content has shown for HOST_GLASS_HOLD_FRAMES frames (on the
// page's in-place blur, `cover`); its deadline starts with that first report. A surface that moves or fades after being reported is not held.
//
// A surface that starts to close (Base UI's `data-ending-style`, the 80 ms fade of popupSurface.css)
// leaves the App's glass and its in-place blur in the task its close starts in, and fades on the
// page's own glass (Leo, 2026-11-09, of the This Mac/Cloud/Remote and Bypass permissions menus: "What
// the heck is this?"). The App's glass is drawn in another process and trailed the fade by the App's latency, and the blur under a cover surface is all or nothing (seeThroughBlur.ts), so it stayed whole while the rows
// faded. The page's glass shares a layer with the content, so both fade together and the App has the whole fade to withdraw.
//
// Cost: one MutationObserver (added nodes and the marker attribute only), plus, while a marked surface
// moves (open, fade, resize, scroll), one rect and opacity read per surface per frame. The loop
// stops after STABLE_FRAMES unchanged frames; a resize, style write, transition, scroll or trackpad pinch (the visual viewport's resize and scroll) restarts it, since each box is sent
// where it shows on the zoomed screen (ui/visualViewportBox.ts). Nothing runs while no marked surface is mounted.
//
// One glass, never two (Leo, 2026-11-21: "did we/did lucad figure out how to get rid of the double
// glassed thing on certain menus and whatnot"). A drawn surface can still keep the page's own glass
// (glass.css HOST GLASS): one over the composer, whose tint must hide the
// composer's text (data-glass-keeps-underlay), and a cover surface with nothing to blur in place
// (no data-glass-over). The App's glass under that page glass doubled tints, rims and shadows. Such a surface is not reported
// while it keeps the page's glass (`keepsPageGlass`) and is withdrawn in the task it starts to. It
// keeps the page's glass (HOST_GLASS_OWN_ATTRIBUTE) until the App answers a report that has it, so the swap never shows content on no glass.
//
// One glass per place (Leo, 2026-11-22: "our poor multi layer glass + web view. we need to properly do
// that once and for all"). Overlapping surfaces (a hover card, menu or tooltip over Session Info, a
// tooltip over a menu) each had the App's glass, stacking native glasses under the page. No report has two overlapping boxes (`stackedHostGlass`): the
// lowest surface keeps the App's glass, and each surface over it keeps the page's own from its first
// frame. It is decided in the reporter for every marked surface, so a new surface needs no rule.
//
// One coordinate conversion, and it is the page's (Leo, 2026-11-20: "we have glass project / i add
// background / it refract / boom done"; cmux#42413 switched host glass off for this drift). A box is
// CSS px; the App needs view points, i.e. CSS px times page zoom. The App used to
// multiply by its own zoom, but Chromium applies a new zoom over another channel than the page's reports (PageChromiumDocumentScripts.pageZoomScript), and
// a popover whose CSS box a zoom leaves unchanged (anchored top-left) sent a report both sides dropped as unchanged: the App's glass kept the old zoom's frame while the content drew
// at the new one. So every report carries the zoom its boxes were
// measured at (`hostGlassPageZoom`, published on `<html>` before the
// frame paints), a zoom change alone sends a new report, and the App places boxes with that zoom
// only (AgentPaneView+HostGlass.swift hostGlassFrame).
import { pageDrawsHover } from "../hoverLook";
import { GLASS_ATTRIBUTE, GLASS_OFF, LENS_ATTRIBUTE, LIVE_BACKGROUND_ATTRIBUTE } from "./glassState";
import { onVisualViewport, visualViewportScale } from "../visualViewportBox";
import { INTERFACE_SCALE_EVENT } from "../interfaceScale";
import {
  attachSeeThroughBlur,
  type CoveredCandidates,
  type SeeThroughOptions,
  KEEPS_UNDERLAY_ATTRIBUTE,
  OVER_ATTRIBUTE,
} from "./seeThroughBlur";

const SEE_THROUGH_ATTRIBUTE = "data-cmux-see-through";

export const HOST_GLASS_ATTRIBUTE = "data-host-glass";
/** On a surface: "1" once the App draws its glass, "0" when the page draws its own (past the deadline
 * or an App that cannot). */
export const HOST_GLASS_DRAWN_ATTRIBUTE = "data-host-glass-drawn";
/** On a surface: the page under it blurs in place once the App draws its glass (the reporter's `cover`).
 * Absent on a surface that blurs what it covers itself (Session Info, a hover card given `under`). */
export const HOST_GLASS_COVER_ATTRIBUTE = "data-host-glass-cover";
/** On a drawn surface that keeps the page's glass (`keepsPageGlass`) until the App answers a report
 * that has it: glass.css keeps the page's glass meanwhile. */
export const HOST_GLASS_OWN_ATTRIBUTE = "data-host-glass-own";
export const HOST_GLASS_ROOT_ATTRIBUTE = "data-host-glass-on";
/** On `<html>`: `all` when the page asks for the App's glass in WebKit too, not only Chromium. WebKit's
 * backdrop reaches the window glass but is a CSS blur, not Liquid Glass; only the App's material
 * matches native surfaces (the Liquid Glass Parity playground, `debug.glass_parity`). */
export const HOST_GLASS_ENGINES_ATTRIBUTE = "data-host-glass-engines";
export const HOST_GLASS_ENDING_ATTRIBUTE = "data-ending-style";

/** The glass levels a surface may ask for. `chrome` (docked glass) is asked only by the Liquid Glass
 * Parity playground; the agent pane refuses it. */
export type HostGlassLevel = "popover" | "menu" | "chip" | "chrome";
const LEVELS: ReadonlySet<string> = new Set<HostGlassLevel>(["popover", "menu", "chip", "chrome"]);

/** On a surface: the native role whose glass the App draws instead of its level's (`sheet`: a dialog's
 * neutral glass, as CmuxDialogCardSurface; `toast`; `card`: the native hover card's surface, the
 * theme's solid popup surface by default, Glass.makeHoverCardSurface). */
export const HOST_GLASS_ROLE_ATTRIBUTE = "data-host-glass-role";
export type HostGlassRole = "sheet" | "toast" | "card";
const ROLES: ReadonlySet<string> = new Set<HostGlassRole>(["sheet", "toast", "card"]);

/** One surface's box in the page's viewport (CSS px, as shown under a pinch zoom), corner
 * radius and own opacity (a fade). */
export type HostGlassSurface = {
  id: string;
  level: HostGlassLevel;
  role?: HostGlassRole;
  left: number;
  top: number;
  right: number;
  bottom: number;
  radius: number;
  opacity: number;
  /** `false` when the surface's one edge (`--glass-edge`, glass.css THE ONE EDGE) is clear: the App's
   * glass then draws no edge of its own either (`hostGlassEdge`). Absent: the App's theme edge. */
  edge?: false;
};

export const HOST_GLASS_MAX = 16;
export const HOST_GLASS_DEADLINE_MS = 50;
/** Frames a new surface's content shows before its box goes to the App: Chromium's frames reach the
 * screen this many frames after the App's commits. */
export const HOST_GLASS_HOLD_FRAMES = 2;
/** Frames a report at a new page zoom waits before going to the App, for the same reason: the glass
 * led the menu and showed a stray rim at the new box (33 to 50 ms in 3 of 6 zoom
 * changes with the model picker open, on a NIGHTLY). The page keeps measuring and sends the latest when the hold ends. */
export const HOST_GLASS_ZOOM_HOLD_FRAMES = HOST_GLASS_HOLD_FRAMES;
/** Unchanged frames before the follow loop stops. */
const STABLE_FRAMES = 3;

const SELECTOR = `[${HOST_GLASS_ATTRIBUTE}]`;

/** The page zoom now: view points per CSS px, 1 with none to read. The App writes it to
 * `--cmux-ui-scale` on `<html>` (Chromium: `devicePixelRatio` over the backing scale, before paint;
 * WebKit: the page zoom it set). Only the inline value is read: no rule declares it, and a computed
 * read restyled whatever was dirty (at a chat page's start, every element of chatSnapshot/paint.ts's copy). */
export function hostGlassPageZoom(doc: Document): number {
  const zoom = Number.parseFloat(doc.documentElement.style.getPropertyValue("--cmux-ui-scale"));
  return Number.isFinite(zoom) && zoom > 0 ? Math.round(zoom * 10_000) / 10_000 : 1;
}
const round = (value: number) => Math.round(value * 100) / 100;

/** Whether the App's glass can show under this page now: a see-through Chromium page (WebKit too when
 * HOST_GLASS_ENGINES_ATTRIBUTE is `all`), outside the lens and live background (whose
 * canvases cover the page), with Reduce Transparency and Liquid Glass off (opaque glass). */
export function hostGlassApplies(doc: Document): boolean {
  const root = doc.documentElement;
  if (!root.hasAttribute(SEE_THROUGH_ATTRIBUTE) || root.hasAttribute(LENS_ATTRIBUTE)) return false;
  if (root.hasAttribute(LIVE_BACKGROUND_ATTRIBUTE)) return false;
  if (root.hasAttribute("data-reduce-transparency") || root.getAttribute(GLASS_ATTRIBUTE) === GLASS_OFF) return false;
  if (root.getAttribute(HOST_GLASS_ENGINES_ATTRIBUTE) === "all") return true;
  const css = doc.defaultView?.CSS;
  return !(css?.supports?.("-webkit-backdrop-filter", "none") ?? true);
}

/** A marked surface's report, or none: unmounted, hidden, drawn by the App past the window's edge
 * (`data-escaped`), empty or of unknown level. Its own `opacity` is read, so a fade follows. */
export function hostGlassSurface(element: Element, id: string): HostGlassSurface | undefined {
  const level = element.getAttribute(HOST_GLASS_ATTRIBUTE) ?? "";
  if (!LEVELS.has(level) || !element.isConnected || element.closest("[hidden],[data-escaped]")) return undefined;
  const style = element.ownerDocument.defaultView?.getComputedStyle(element);
  if (style && (style.display === "none" || style.visibility === "hidden")) return undefined;
  const layout = element.getBoundingClientRect();
  if (!(layout.width > 0 && layout.height > 0)) return undefined;
  // Where it shows under a trackpad pinch, so the App's glass follows the content.
  const view = element.ownerDocument.defaultView;
  const box = onVisualViewport(layout, view);
  const scale = visualViewportScale(view);
  const radius = (Number.parseFloat(style?.borderTopLeftRadius ?? "") || 0) * scale;
  const opacity = Number.parseFloat(style?.opacity ?? "1");
  const role = element.getAttribute(HOST_GLASS_ROLE_ATTRIBUTE) ?? "";
  return {
    id,
    level: level as HostGlassLevel,
    ...(ROLES.has(role) && { role: role as HostGlassRole }),
    left: round(box.left),
    top: round(box.top),
    right: round(box.right),
    bottom: round(box.bottom),
    radius: round(Math.min(radius, (box.right - box.left) / 2, (box.bottom - box.top) / 2)),
    opacity: Number.isFinite(opacity) ? round(Math.min(1, Math.max(0, opacity))) : 1,
    ...(style && !hostGlassEdge(style) && { edge: false as const }),
  };
}

/** Whether a surface's one edge shows: its `--glass-edge` (glass.css THE ONE EDGE) as the page draws it
 * on that surface, resolved there (`--glass-edge-resolved`, a registered colour, so `light-dark()`,
 * `color-mix()` and `var()` come back as one colour). Issue 74715 (Austin, Liquid Glass on): New Tab's
 * composer is borderless and its suggestions are too, but the App drew its theme edge under every
 * surface it drew, so the suggestions, on the App's glass, had a border and the composer, on the page's,
 * had none. Which of the two draws a surface is timing (the deadline) and cover (what it can blur), so
 * the edge rides with the report and both glasses draw the page's one edge. */
export function hostGlassEdge(style: CSSStyleDeclaration): boolean {
  const resolved = style.getPropertyValue("--glass-edge-resolved").trim();
  // An engine without @property (or a test page) has the raw token: only a literal clear is clear.
  const value = resolved && !resolved.includes("var(") ? resolved : style.getPropertyValue("--glass-edge").trim();
  return !clearColor(value);
}

/** A computed colour with no alpha: `transparent`, `rgba(r, g, b, 0)` or a `/ 0` alpha. */
function clearColor(value: string): boolean {
  if (value === "transparent") return true;
  const alpha = /\/\s*([\d.]+)(%?)\s*\)$/.exec(value) ?? /^rgba\((?:[^,]+,){3}\s*([\d.]+)(%?)\)$/.exec(value);
  if (!alpha) return false;
  const number = Number(alpha[1]) / (alpha[2] ? 100 : 1);
  return Number.isFinite(number) && number < 0.01;
}

/** Whether a drawn surface keeps the page's own glass (glass.css HOST GLASS, same test): one over
 * the composer (data-glass-keeps-underlay), or a cover surface with nothing blurred in place
 * (no data-glass-over). The App draws no glass there: it would double. */
export function keepsPageGlass(element: Element): boolean {
  if (element.hasAttribute(KEEPS_UNDERLAY_ATTRIBUTE)) return true;
  return element.hasAttribute(HOST_GLASS_COVER_ATTRIBUTE) && !element.hasAttribute(OVER_ATTRIBUTE);
}

/** How far (CSS px, both axes) two boxes may overlap before one counts as over the other: a
 * submenu beside its menu or a card flush against Session Info meets it along an edge, a rounding apart. */
export const HOST_GLASS_SEAM = 1;

type Box = Pick<HostGlassSurface, "left" | "top" | "right" | "bottom">;
const stacks = (a: Box, b: Box) =>
  Math.min(a.right, b.right) - Math.max(a.left, b.left) > HOST_GLASS_SEAM &&
  Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top) > HOST_GLASS_SEAM;

/** Which of two overlapping surfaces paints over the other. A container is under what it holds.
 * Else the hit test at the middle of their overlap names the upper one if it reaches both.
 * With either out of reach (a tooltip takes no pointer) or no hit test (a test page), the later one in the document
 * is upper: popups are portaled after what they cover. */
function upper(a: Element, b: Element): Element {
  if (a.contains(b)) return b;
  if (b.contains(a)) return a;
  const [boxA, boxB] = [a.getBoundingClientRect(), b.getBoundingClientRect()];
  const x = (Math.max(boxA.left, boxB.left) + Math.min(boxA.right, boxB.right)) / 2;
  const y = (Math.max(boxA.top, boxB.top) + Math.min(boxA.bottom, boxB.bottom)) / 2;
  const hits = a.ownerDocument.elementsFromPoint?.(x, y) ?? [];
  const atA = hits.findIndex((hit) => a.contains(hit));
  const atB = hits.findIndex((hit) => b.contains(hit));
  if (atA >= 0 && atB >= 0) return atA < atB ? a : b;
  return a.compareDocumentPosition(b) & 4 /* DOCUMENT_POSITION_FOLLOWING */ ? b : a;
}

/** The surfaces that lie over another surface the App draws glass under (Leo, 2026-11-22: "our poor
 * multi layer glass + web view. we need to properly do that once and for all"). The App's glasses sit
 * under the page, one per box, so overlapping boxes stacked two native glasses. The lowest surface keeps the App's
 * glass and each one over it keeps the page's own, as one over the composer does (`keepsPageGlass`).
 * A surface over one that itself keeps the page's glass has no App glass under it there, so it takes
 * the App's. */
export function stackedHostGlass(candidates: readonly { element: Element; box: Box }[]): Set<Element> {
  // For each surface, the ones it paints over.
  const under = new Map<Element, Element[]>(candidates.map(({ element }) => [element, []]));
  for (let i = 0; i < candidates.length; i += 1)
    for (let j = i + 1; j < candidates.length; j += 1) {
      const [a, b] = [candidates[i]!, candidates[j]!];
      if (!stacks(a.box, b.box)) continue;
      const top = upper(a.element, b.element);
      under.get(top)!.push(top === a.element ? b.element : a.element);
    }
  // Settled bottom-up: a surface is decided once all surfaces under it are.
  const stacked = new Set<Element>();
  const decided = new Set<Element>();
  for (let left = candidates.length; left > 0; left -= 1)
    for (const { element } of candidates) {
      if (decided.has(element) || !under.get(element)!.every((below) => decided.has(below))) continue;
      if (under.get(element)!.some((below) => !stacked.has(below))) stacked.add(element);
      decided.add(element);
    }
  return stacked;
}

/**
 * Tells the App where the page's marked surfaces are (`post` settles once the App drew that report;
 * `zoom` is the page zoom the boxes were measured at, `hostGlassPageZoom`) and marks each surface
 * drawn. A refused report means no host glass: surfaces keep the page's glass and reports end.
 * Returns the stop, which sends an empty list if the last report was not.
 */
/** What a `data-host-glass-cover` surface blurs in place under it once drawn. */
export type HostGlassCover = { candidates: CoveredCandidates; options?: SeeThroughOptions };

export function reportHostGlass(
  doc: Document,
  post: (surfaces: HostGlassSurface[], zoom: number) => Promise<unknown>,
  cover?: HostGlassCover,
): () => void {
  const view = doc.defaultView;
  if (!view) return () => undefined;
  const root = doc.documentElement;
  const ids = new Map<Element, string>();
  const deadlines = new Map<Element, ReturnType<typeof setTimeout>>();
  // In-place blur of each drawn cover surface: the page's pixels would read crisp through its clear
  // fill (Chromium's backdrop draws a blurred copy over them, not in place).
  const blurs = new Map<Element, () => void>();
  const unblur = (element: Element) => {
    blurs.get(element)?.();
    blurs.delete(element);
  };
  const resize = view.ResizeObserver ? new view.ResizeObserver(() => kick()) : undefined;
  // A surface placed by its own or its positioner's inline style (Base UI rewrites it on scroll) moves
  // without resize, so that style re-measures. Only marked surfaces and parents are watched.
  const restyled = new view.MutationObserver(() => kick());
  const watchStyles = () => {
    restyled.disconnect();
    for (const element of ids.keys()) {
      restyled.observe(element, { attributes: true, attributeFilter: ["style"] });
      if (element.parentElement)
        restyled.observe(element.parentElement, { attributes: true, attributeFilter: ["style"] });
    }
  };
  let nextId = 0;
  let frame = 0;
  // Frames measured so far, and the one each shown surface was first measured in (the hold).
  let paints = 0;
  const firstShown = new Map<Element, number>();
  // Surfaces reported at least once: their deadline is armed.
  const reported = new WeakSet<Element>();
  let stable = 0;
  let sent = "[]";
  // Zoom of the last report: a zoom change alone reports again.
  let sentZoom = 1;
  // A report at a zoom the App has not placed yet, held since frame `zoomHeldAt` (NaN: none).
  let heldZoom = Number.NaN;
  let zoomHeldAt = 0;
  let live = true;

  // The deadline stays armed while a surface is marked "1" before the App answered (adopt): only an
  // answer or fallback settles it.
  const mark = (element: Element, drawn: "0" | "1") => {
    if (element.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE) !== drawn)
      element.setAttribute(HOST_GLASS_DRAWN_ATTRIBUTE, drawn);
    if (drawn === "0") {
      unblur(element);
      element.removeAttribute(HOST_GLASS_OWN_ATTRIBUTE);
    } else if (
      cover &&
      !blurs.has(element) &&
      element.hasAttribute(HOST_GLASS_COVER_ATTRIBUTE) &&
      element instanceof view!.HTMLElement
    )
      blurs.set(element, attachSeeThroughBlur(element, cover.candidates, cover.options));
  };
  // Surfaces the App did not draw by the deadline: the page's glass until the App answers a report
  // that has them. One that fell back only because host glass did not apply (lens, Reduce
  // Transparency, opaque page) returns to the App's glass when it applies again.
  const timedOut = new WeakSet<Element>();
  // Fallen-back cover surfaces that blurred the page under them when they fell back: falling back
  // dropped that blur (and data-glass-over with it), so this says they may take the App's glass again.
  const overAtFallback = new WeakSet<Element>();
  // Surfaces the App answered a report for: drawn, so the deadline skips them.
  const answered = new WeakSet<Element>();
  // Surfaces closing (data-ending-style): never reported, on the page's glass until gone.
  const leaving = new WeakSet<Element>();
  // Surfaces over another surface's App glass at the last measure (stackedHostGlass): never reported.
  let stacked: ReadonlySet<Element> = new Set();
  /** `keepsPageGlass`, read for a fallen-back cover surface from before it fell back (its blur is gone). */
  const keepsPage = (element: Element) =>
    fellBack(element) && element.hasAttribute(HOST_GLASS_COVER_ATTRIBUTE)
      ? !overAtFallback.has(element)
      : keepsPageGlass(element);
  /** Whether the surface shows the page's own glass, no App glass: `keepsPageGlass` or stacked. */
  const ownsGlass = (element: Element) => keepsPage(element) || stacked.has(element);
  const forget = (element: Element) => {
    timedOut.delete(element);
    overAtFallback.delete(element);
    answered.delete(element);
    reported.delete(element);
    firstShown.delete(element);
    leaving.delete(element);
    const timer = deadlines.get(element);
    if (timer !== undefined) clearTimeout(timer);
    deadlines.delete(element);
    unblur(element);
    ids.delete(element);
    resize?.unobserve(element);
    element.removeAttribute(HOST_GLASS_DRAWN_ATTRIBUTE);
    element.removeAttribute(HOST_GLASS_OWN_ATTRIBUTE);
    watchStyles();
  };
  const end = () => {
    // The App cannot draw it: the page's glass, now and for later surfaces.
    live = false;
    root.removeAttribute(HOST_GLASS_ROOT_ATTRIBUTE);
    for (const element of ids.keys()) mark(element, "0");
  };
  const send = (surfaces: HostGlassSurface[], elements: Element[], zoom: number) => {
    const text = JSON.stringify(surfaces);
    if (text === sent && (zoom === sentZoom || surfaces.length === 0)) {
      heldZoom = Number.NaN;
      return;
    }
    // A new zoom moves the App's glass only once the page's frame at that zoom is on screen
    // (HOST_GLASS_ZOOM_HOLD_FRAMES). An empty last report has nothing to lead; a withdrawal never waits.
    if (zoom !== sentZoom && sent !== "[]" && surfaces.length > 0) {
      if (zoom !== heldZoom) {
        heldZoom = zoom;
        zoomHeldAt = paints;
      }
      if (paints - zoomHeldAt < HOST_GLASS_ZOOM_HOLD_FRAMES) return;
    }
    heldZoom = Number.NaN;
    sent = text;
    sentZoom = zoom;
    post(surfaces, zoom).then(() => {
      // An answer after host glass stopped applying (Reduce Transparency, live background) draws nothing.
      // An answer to an earlier report still draws: a surface whose box changes every frame (scroll,
      // fade) is never answered for its latest report in time.
      if (!live || !hostGlassApplies(doc)) return;
      // A late answer moves a surface that fell back to the App's glass, which is under it now.
      for (const element of elements)
        if (ids.has(element) && element.isConnected && !leaving.has(element)) {
          timedOut.delete(element);
          overAtFallback.delete(element);
          answered.add(element);
          mark(element, "1");
          // The App's glass is under it again: the page's own goes (unless it keeps it again now).
          if (!ownsGlass(element)) element.removeAttribute(HOST_GLASS_OWN_ATTRIBUTE);
        }
    }, end);
  };
  const fellBack = (element: Element) => timedOut.has(element);
  /** Whether the surface is closing; one that reopens before it went is reported again. */
  const closing = (element: Element) => {
    const ending = element.hasAttribute(HOST_GLASS_ENDING_ATTRIBUTE);
    if (ending) {
      // Glass withdrawn: an earlier answer no longer counts if it reopens.
      leaving.add(element);
      answered.delete(element);
    } else if (
      leaving.delete(element) &&
      live &&
      reported.has(element) &&
      !answered.has(element) &&
      !timedOut.has(element)
    ) {
      // Reopened before the App answered: a deadline that passed while closed skipped it, so it gets a
      // new one (a slow App never leaves it glassless). One never reported gets its deadline with its
      // first report, after the hold.
      const timer = deadlines.get(element);
      if (timer !== undefined) clearTimeout(timer);
      arm(element, view.performance.now(), false);
    }
    return ending;
  };
  const measure = (): string => {
    const applies = live && hostGlassApplies(doc);
    // Read with the boxes, same frame: their zoom.
    const zoom = hostGlassPageZoom(doc);
    root.toggleAttribute(HOST_GLASS_ROOT_ATTRIBUTE, applies);
    const surfaces: HostGlassSurface[] = [];
    const elements: Element[] = [];
    // Every surface that would have App glass under it, and those over another: found before any is
    // reported or held, so one mounting over Session Info is on the page's glass in its first frame
    // and the two glasses never paint together.
    const boxes = new Map<Element, HostGlassSurface>();
    if (applies)
      for (const [element, id] of ids) {
        if (!element.isConnected || !element.hasAttribute(HOST_GLASS_ATTRIBUTE)) continue;
        if (element.hasAttribute(HOST_GLASS_ENDING_ATTRIBUTE) || pageDrawsHover(element)) continue;
        if (keepsPage(element)) continue;
        const box = hostGlassSurface(element, id);
        if (box) boxes.set(element, box);
      }
    stacked = stackedHostGlass([...boxes].map(([element, box]) => ({ element, box })));
    for (const [element, id] of ids) {
      if (!element.isConnected || !element.hasAttribute(HOST_GLASS_ATTRIBUTE)) {
        forget(element);
        continue;
      }
      // A closing surface fades on the page's glass, unreported: its App glass is gone.
      if (closing(element)) {
        // Not held either: one that reopens holds again, content first.
        firstShown.delete(element);
        if (live) mark(element, "0");
        continue;
      }
      // A restyled tooltip or hover card (experiments.hoverLook) paints its own glass every frame: no
      // App glass under it, or the two draw a double glass.
      if (pageDrawsHover(element)) {
        firstShown.delete(element);
        if (live) mark(element, "0");
        continue;
      }
      // A fallen-back surface is still reported: the App's answer moves it to the App's glass.
      const surface = applies ? hostGlassSurface(element, id) : undefined;
      if (surface && surfaces.length >= HOST_GLASS_MAX) {
        // Past what one report carries: the page's glass at once, never content on no glass.
        firstShown.delete(element);
        mark(element, "0");
      } else if (surface) {
        // Content shows from its first frame (marked at adopt); the App hears of it after the content has
        // been on screen for the hold, when its deadline starts.
        // One that fell back shows the page's glass until the App answers.
        if (!fellBack(element)) mark(element, "1");
        // Over another surface's App glass: the page's glass from this frame, before the hold
        // (glass.css keeps it on data-host-glass-own).
        if (stacked.has(element)) element.setAttribute(HOST_GLASS_OWN_ATTRIBUTE, "");
        if (!firstShown.has(element)) firstShown.set(element, paints);
        if (!reported.has(element) && paints - firstShown.get(element)! < HOST_GLASS_HOLD_FRAMES) continue;
        // It keeps the page's glass (over the composer, nothing to blur, or over another surface's App
        // glass): no App glass, or the two double up. It holds the page's glass until the App answers a
        // report that has it, so the swap never shows content on no glass.
        if (ownsGlass(element)) {
          element.setAttribute(HOST_GLASS_OWN_ATTRIBUTE, "");
          continue;
        }
        surfaces.push(surface);
        elements.push(element);
        if (!reported.has(element)) {
          reported.add(element);
          arm(element, view.performance.now(), false);
        }
      } else {
        // Hidden again: it holds again when it next shows.
        firstShown.delete(element);
        if (!applies && live) mark(element, "0");
      }
    }
    if (live) send(surfaces, elements, zoom);
    return `${sentZoom} ${sent}`;
  };
  let last = "";
  // One keeping the page's glass waits for no report: not held (no frame loop while it stays).
  const holding = () =>
    [...ids.keys()].some((element) => firstShown.has(element) && !reported.has(element) && !ownsGlass(element));
  const tick = () => {
    frame = 0;
    paints += 1;
    const key = measure();
    stable = key === last ? stable + 1 : 0;
    last = key;
    if (ids.size > 0 && (stable < STABLE_FRAMES || holding() || !Number.isNaN(heldZoom)))
      frame = view.requestAnimationFrame(tick);
  };
  function kick() {
    stable = 0;
    if (!frame) frame = view!.requestAnimationFrame(tick);
  }
  const adopt = (element: Element) => {
    if (ids.has(element)) return;
    ids.set(element, `g${++nextId}`);
    resize?.observe(element);
    watchStyles();
    if (!live) {
      mark(element, "0");
      return;
    }
    // Restyled tooltips and hover cards (experiments.hoverLook) paint their own glass.
    if (pageDrawsHover(element)) {
      mark(element, "0");
      return;
    }
    // A surface already closing when first seen fades on the page's glass.
    if (closing(element)) {
      mark(element, "0");
      return;
    }
    // Content shows in its first painted frame, on the page's in-place blur; the report goes out after
    // the hold (measure). While host glass does not apply, measure gives it the page's.
    if (hostGlassApplies(doc)) mark(element, "1");
  };
  const arm = (element: Element, start: number, late: boolean) => {
    deadlines.set(
      element,
      setTimeout(() => {
        deadlines.delete(element);
        if (!live || answered.has(element) || !ids.has(element) || leaving.has(element)) return;
        // While host glass does not apply it shows the page's glass (measure) and returns to the App's
        // when it applies again: only a slow App keeps it off.
        if (!hostGlassApplies(doc)) return;
        // A late deadline waited behind the page's work, where the App's answer may wait too: one more
        // deadline to land.
        if (!late && view.performance.now() - start > HOST_GLASS_DEADLINE_MS * 2) {
          arm(element, start, true);
          return;
        }
        if (element.hasAttribute(OVER_ATTRIBUTE)) overAtFallback.add(element);
        timedOut.add(element);
        mark(element, "0");
        // Measuring may have settled already (a 120 Hz display): withdraw its box from the App.
        kick();
      }, HOST_GLASS_DEADLINE_MS),
    );
  };
  const collect = (node: Node) => {
    if (node.nodeType !== 1) return;
    const element = node as Element;
    if (element.matches(SELECTOR)) adopt(element);
    // A portal mounts its positioner with the surface inside.
    if (element.firstElementChild) for (const inner of element.querySelectorAll(SELECTOR)) adopt(inner);
  };
  const observer = new view.MutationObserver((records) => {
    let changed = false;
    let gone = false;
    let ending = false;
    let withdraw = false;
    for (const record of records) {
      if (record.type === "attributes") {
        // A drawn surface started keeping the page's glass (reached the composer): its App glass is
        // withdrawn in this task, before a frame paints both.
        if (record.attributeName === KEEPS_UNDERLAY_ATTRIBUTE || record.attributeName === OVER_ATTRIBUTE) {
          const element = record.target as Element;
          if (!ids.has(element)) continue;
          if (keepsPage(element)) withdraw = true;
          changed = true;
          continue;
        }
        // The page's look changed (see-through, lens, live background, Reduce Transparency), or a surface
        // was marked, unmarked, or started or stopped closing.
        const element = record.target as Element;
        // Another popup's close (dialog, tooltip) is not this reporter's.
        if (record.attributeName === HOST_GLASS_ENDING_ATTRIBUTE && !element.hasAttribute(HOST_GLASS_ATTRIBUTE))
          continue;
        if (element !== root && element.hasAttribute(HOST_GLASS_ATTRIBUTE)) {
          adopt(element);
          if (record.attributeName === HOST_GLASS_ENDING_ATTRIBUTE && element.hasAttribute(HOST_GLASS_ENDING_ATTRIBUTE))
            ending = true;
        }
        changed = true;
        continue;
      }
      for (const node of record.addedNodes) collect(node);
      if (record.addedNodes.length > 0 || (record.removedNodes.length > 0 && ids.size > 0)) changed = true;
      if (record.removedNodes.length > 0 && ids.size > 0) gone = true;
    }
    // A surface that went is withdrawn now, so the App drops its glass as the page paints the frame
    // without its content.
    if (gone && [...ids.keys()].some((element) => !element.isConnected)) measure();
    // A surface that starts to close leaves the App's glass and its blur now, as its fade starts.
    else if (ending || withdraw) measure();
    if (changed) kick();
  });
  observer.observe(root, {
    childList: true,
    subtree: true,
    attributes: true,
    attributeFilter: [
      HOST_GLASS_ATTRIBUTE,
      SEE_THROUGH_ATTRIBUTE,
      LENS_ATTRIBUTE,
      LIVE_BACKGROUND_ATTRIBUTE,
      "data-reduce-transparency",
      GLASS_ATTRIBUTE,
      // appearance.borders: the edge a report carries (hostGlassEdge).
      "data-borders",
      HOST_GLASS_ENDING_ATTRIBUTE,
      KEEPS_UNDERLAY_ATTRIBUTE,
      OVER_ATTRIBUTE,
    ],
  });
  // A popup is placed by its positioner's inline style, rewritten on scroll; a fade is a transition.
  const follow = () => {
    if (ids.size > 0) kick();
  };
  view.addEventListener("scroll", follow, { capture: true, passive: true });
  view.addEventListener("resize", follow);
  // Page zoom or Interface Scale change (the App's scale script ends with this event).
  view.addEventListener(INTERFACE_SCALE_EVENT, follow);
  // A trackpad pinch zooms and pans the visual viewport without layout change: boxes move on screen.
  view.visualViewport?.addEventListener("resize", follow);
  view.visualViewport?.addEventListener("scroll", follow);
  doc.addEventListener("transitionrun", follow, true);
  doc.addEventListener("transitionend", follow, true);
  doc.addEventListener("animationstart", follow, true);
  for (const element of doc.querySelectorAll(SELECTOR)) adopt(element);
  measure();
  if (ids.size > 0) kick();
  return () => {
    observer.disconnect();
    resize?.disconnect();
    restyled.disconnect();
    view.removeEventListener("scroll", follow, { capture: true });
    view.removeEventListener("resize", follow);
    view.removeEventListener(INTERFACE_SCALE_EVENT, follow);
    view.visualViewport?.removeEventListener("resize", follow);
    view.visualViewport?.removeEventListener("scroll", follow);
    doc.removeEventListener("transitionrun", follow, true);
    doc.removeEventListener("transitionend", follow, true);
    doc.removeEventListener("animationstart", follow, true);
    if (frame) view.cancelAnimationFrame(frame);
    frame = 0;
    for (const element of ids.keys()) forget(element);
    restyled.disconnect();
    root.removeAttribute(HOST_GLASS_ROOT_ATTRIBUTE);
    if (live && sent !== "[]") void post([], sentZoom).catch(() => undefined);
    live = false;
  };
}
