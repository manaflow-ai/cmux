// HIDDEN-REBUILD (goal chats-flat-at-any-length; Leo, 2026-11-16: "the dream is infinite chats of infinite
// length with flat or no growth in cpu/memory/even disk"). A chat page that grew live keeps what growing left
// behind: freed but held allocator pages, Blink's fragmented heap, JIT code and the per-row tables of rows it no
// longer draws. The same chat loaded fresh costs about what an empty one does (chat_100k_flat: long x1 1.10x vs
// grown x1 1.36x the empty chat's renderer memory). So a hidden chat page that took many records since its
// document started rebuilds its document: it hands its state over (the graceful swap, ../../pages/shared/
// swapHandoff.ts) and reloads. Hidden, nothing shows meanwhile, and the swapped-in document puts back its scroll,
// fields and focus owner before it is shown again.
//
// The host already lets an idle hidden chat's page go (HiddenChatPages.swift, after 10 s, warm set after 60 s).
// This sheds what the pages it keeps grew: a working chat's, a pinned tab's, the warm set's.
//
// It never rebuilds a page that holds what a reload would lose (`pageReleaseHold`: an unsent prompt, a
// selection, an open popup, an edited field), and at most once per `MIN_GAP_MS` per tab (sessionStorage), so
// a chat that keeps streaming rebuilds at most that often.
//
// Nor a page the person can see (Leo, 2026-11-29: "every now and then the entire chat re-renders. every now
// andthen the settings page refreshes. why? we can't be having these weird intermittent refreshes"). CEF flaps
// `visibilityState` hidden and visible within milliseconds on his Mac, so hidden there is only a hint: before it
// reloads, the page asks the host (`cmux.page.sight`, PageRouter+Swipe.swift), which answers from its view (the
// window shown and not covered or minimized, the pane showing the page, or the page drawn away for a pane to take
// back). In sight, or a failed ask, it keeps its document and looks again later; an older host without the op
// leaves it to its own visibility, as before.

import { pageDrawn } from "../../pages/shared/drawnAway";
import { isPageError, type PageClient } from "../../pages/shared/pageClient";
import { prepareSwap } from "../../pages/shared/swapHandoff";
import { pageReleaseHold } from "../../pages/shared/webSwap";
import { turnRenderCache } from "./conversation/turnRenderCache";
import { pageHostClient } from "./pageHostClient";

/** Wire frames since the document started past which a page counts as grown (a 100k-row chat grown live takes
 * ~200k; opening one fresh takes a few hundred). */
export const GROWN_FRAMES = 20_000;
/** How long a page stays hidden before it rebuilds (past the host's 10 s minimum hidden, so an idle chat's page is
 * let go first, and a look at another tab and back keeps the page). */
export const HIDDEN_REBUILD_MS = 15_000;
/** How soon a page that was held, or not yet grown, is looked at again while it stays hidden. */
export const RECHECK_MS = 15_000;
/** The least time between two rebuilds of one tab. */
export const MIN_GAP_MS = 5 * 60_000;
/** sessionStorage (it survives the reload): when this tab last rebuilt. */
export const LAST_REBUILD_KEY = "cmux.hiddenRebuild.at";
/** Host op: whether the person can see this page now (`{}` → `{inSight}`). */
export const PAGE_SIGHT_OP = "cmux.page.sight";

let frames = 0;

/** One wire frame reached the page (direct.ts's receive). */
export function noteWireFrame(): void {
  frames++;
}

/** Frames since the document started (tests). */
export function wireFrames(): number {
  return frames;
}

export function resetHiddenRebuild(): void {
  frames = 0;
}

export interface HiddenRebuildOptions {
  grownFrames?: number;
  hiddenMs?: number;
  recheckMs?: number;
  minGapMs?: number;
  now?: () => number;
  /** The reload itself (tests). */
  reload?: () => void;
  /** The page's timers (tests drive them by hand). */
  timers?: HiddenRebuildTimers;
  /** Asks the host whether the person can see the page: true in sight, false out of sight, null when
   * the host does not know the op (an older app: the page goes by its own visibility, as before). A
   * rejection keeps the page. Default: `cmux.page.sight` on the page host client. */
  askHost?: () => Promise<boolean | null>;
  /** Frees the page's memory caches once it stayed hidden (tests count calls). Default: the render cache's L1
   * (the disk copy and the rows themselves stay; a shown page re-reads what it needs). */
  trim?: () => void;
}

/** Host answers that mean "no such op here": the app's router (`cmux.protocol.unknown_op`) and the browser and dev
 * host (../../dev-host/host.ts `unsupported`, `native.unsupported`), which every page in a browser tab and
 * chat-100k-flat's pages run on. Before, the dev host's answer read as a failed ask: grown x5 hid 4 pages of ~200k
 * frames, each look said block=null then "cmux.page.sight needs the cmux host", and none rebuilt. */
const NO_SIGHT_OP = new Set(["cmux.protocol.unknown_op", "native.unsupported"]);

/** `cmux.page.sight` on the page host: true in sight, false out of sight, null for a host without the op. */
export async function askHostSight(
  client: Pick<PageClient, "call"> | null = pageHostClient(),
): Promise<boolean | null> {
  if (!client) return null;
  try {
    const reply = await client.call<{ inSight?: unknown }>(PAGE_SIGHT_OP, {});
    return reply?.inSight !== false;
  } catch (error) {
    if (isPageError(error) && NO_SIGHT_OP.has(error.code)) return null;
    throw error;
  }
}

export interface HiddenRebuildTimers {
  set(run: () => void, ms: number): number;
  clear(id: number): void;
}

/** Why the page should not rebuild now, or null when it should. */
export function rebuildBlock(doc: Document, grownFrames: number, minGapMs: number, now: number): string | null {
  // A page the host keeps drawn out of sight (a parked chat tab) is shown the moment its pane takes it
  // back: a reload there would show its new document loading (../../pages/shared/drawnAway.ts).
  if (pageDrawn(doc)) return "shown";
  if (frames < grownFrames) return "small";
  try {
    const last = Number(doc.defaultView?.sessionStorage.getItem(LAST_REBUILD_KEY) ?? 0);
    if (last && now - last < minGapMs) return "recent";
  } catch {
    return "storage";
  }
  return pageReleaseHold(doc);
}

/** Watches the page's visibility and rebuilds it once it stayed hidden and grew. Returns the uninstall. */
export function installHiddenRebuild(doc: Document = document, options: HiddenRebuildOptions = {}): () => void {
  const view = doc.defaultView;
  if (!view) return () => undefined;
  const grownFrames = options.grownFrames ?? GROWN_FRAMES;
  const hiddenMs = options.hiddenMs ?? HIDDEN_REBUILD_MS;
  const recheckMs = options.recheckMs ?? RECHECK_MS;
  const minGapMs = options.minGapMs ?? MIN_GAP_MS;
  const now = options.now ?? Date.now;
  const askHost = options.askHost ?? (() => askHostSight());
  const reload = options.reload ?? (() => view.location.reload());
  const timers: HiddenRebuildTimers = options.timers ?? {
    set: (run, ms) => view.setTimeout(run, ms),
    clear: (id) => view.clearTimeout(id),
  };
  let timer: number | undefined;
  // The hold a grown page last logged: each new one is said once (`cmux.hiddenRebuildHeld`), so a hold that keeps
  // every grown chat from rebuilding shows in a session's console and in chat-100k-flat's grown launches (an
  // overflowing prompt rail's own scroll read "scroll" on every grown chat until its list was marked kept).
  let held: string | undefined;
  // Bumped by every visibility change and the uninstall: a host answer for an older look is dropped.
  let epoch = 0;
  const clear = () => {
    if (timer !== undefined) timers.clear(timer);
    timer = undefined;
  };
  const trim = options.trim ?? (() => turnRenderCache.clearL1());
  // Once per hidden spell: a page hidden for good (a parked chat) kept its markdown and row-height L1 (~4 MB at 32k
  // rows, chat-100k-flat grown x2) with nobody reading it.
  let trimmed = false;
  const look = () => {
    timer = undefined;
    const block = rebuildBlock(doc, grownFrames, minGapMs, now());
    if (block === "shown") return;
    if (!trimmed) {
      trimmed = true;
      trim();
    }
    // "small" too: chat-100k-flat grown x5 hid 4 pages of ~200k records each and read neither a rebuild nor a hold.
    if (block && block !== held) {
      held = block;
      console.info(`cmux.hiddenRebuildHeld ${block} frames=${frames}`);
    }
    if (block) return void (timer = timers.set(look, recheckMs));
    const asked = epoch;
    askHost().then(
      (inSight) => {
        if (asked !== epoch) return;
        if (inSight === true) return void (timer = timers.set(look, recheckMs));
        rebuild();
      },
      () => {
        // Said once too: a host whose every answer fails kept every grown page silently before.
        if (held !== "sight") {
          held = "sight";
          console.info(`cmux.hiddenRebuildHeld sight frames=${frames}`);
        }
        if (asked === epoch) timer = timers.set(look, recheckMs);
      },
    );
  };
  const rebuild = () => {
    // The page may have come back while the host answered.
    if (rebuildBlock(doc, grownFrames, minGapMs, now())) return void (timer = timers.set(look, recheckMs));
    try {
      view.sessionStorage.setItem(LAST_REBUILD_KEY, String(now()));
    } catch {
      console.info(`cmux.hiddenRebuildHeld storage frames=${frames}`);
      return;
    }
    if (!prepareSwap(doc)) {
      console.info(`cmux.hiddenRebuildHeld swap frames=${frames}`);
      return;
    }
    console.info(`cmux.hiddenRebuild frames=${frames}`);
    reload();
  };
  const changed = () => {
    epoch++;
    trimmed = false;
    clear();
    if (!pageDrawn(doc)) timer = timers.set(look, hiddenMs);
  };
  doc.addEventListener("visibilitychange", changed);
  changed();
  return () => {
    epoch++;
    clear();
    doc.removeEventListener("visibilitychange", changed);
  };
}
