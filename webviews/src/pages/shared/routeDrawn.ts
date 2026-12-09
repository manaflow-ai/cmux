// The host keeps a page after its tab closed and shows it again later, sometimes on another route
// (Settings opened on a section by a link, a menu or `settings.open`). The page then still holds the
// frame of the route it showed, and its router draws the new route only when that route's reads
// answered: shown at once, the tab showed the old section for six refreshes (film 2026-12-08). So the
// host takes the page's paint back, the pane keeps what it showed, and the host asks here when the
// route it set is drawn (PageDrawnSize.swift, `route`). The answer is bounded: late reads still let
// the page show.

/** The function the host calls (PageDrawnSize.routeWait). */
export const ROUTE_DRAWN_NAME = "__cmuxRouteDrawn";

/** The page's own bound, under the host's (PageDrawnSize.giveUp). */
export const ROUTE_DRAWN_LIMIT_MS = 400;

/** What the wait reads of a router (TanStack's): whether a route change is under way, and its end. */
export type RoutedRouter = {
  state: { status: string; isLoading: boolean };
  subscribe: (event: "onResolved", listener: () => void) => () => void;
};

/**
 * Lets the host wait until the route it asked for is drawn. `settle` runs just before the answer: the
 * reader did not watch this route arrive, so the page ends what it plays for an arrival there (an
 * entrance), and the frame the host shows first is the settled one.
 */
export function exposeRouteDrawn(
  router: RoutedRouter,
  settle: () => void = () => undefined,
  limitMs = ROUTE_DRAWN_LIMIT_MS,
  target: Record<string, unknown> = globalThis as unknown as Record<string, unknown>,
): void {
  target[ROUTE_DRAWN_NAME] = () =>
    new Promise<void>((resolve) => {
      // A task first: the fragment the host set reaches the router with its own event.
      setTimeout(() => {
        let release = () => undefined as void;
        const finish = () => {
          release();
          clearTimeout(limit);
          settle();
          resolve();
        };
        const limit = setTimeout(finish, limitMs);
        if (router.state.isLoading || router.state.status === "pending")
          release = router.subscribe("onResolved", finish);
        else finish();
      }, 0);
    });
}

/** Ends the CSS animations named by `names` that run in `doc` (a page's entrances), at their last frame. */
export function finishAnimations(names: RegExp, doc: Document = document): void {
  if (typeof doc.getAnimations !== "function") return;
  for (const animation of doc.getAnimations()) {
    const name = (animation as Animation & { animationName?: string }).animationName;
    if (name === undefined || !names.test(name)) continue;
    try {
      animation.finish();
    } catch {
      // An animation with no end (it repeats forever) plays on.
    }
  }
}
