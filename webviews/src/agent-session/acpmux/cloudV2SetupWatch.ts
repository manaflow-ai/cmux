/// Cloud v2: the Set up Cloud card of a refused start (`cloud_setup_required`) watches for the connection it asks
/// for. The host's own wait (`cloud.setUp`) answers only the Connect click that began it, and in a real build did
/// not answer at all for a connection added in Settings or with the CLI: the card said "sends when Claude is
/// connected" and stayed. While the card shows, the host is asked whether a connection serves the family
/// (`cloud.setup.state`, the read the model picker's Connect row uses; the daemon's own list is not the page's to
/// read) on a short poll, when the window gets focus back (Settings or the Connect dialog closed) and when the
/// page shows again; a family that was not served at the first read and is now ends the wait.

import { subscribePageVisibilityWake } from "../../ui/pageVisibilityWake";
import { isPageHidden, startVisibleInterval } from "../../ui/visibleInterval";

/// The poll's period while the card shows.
export const CLOUD_V2_SETUP_POLL_MS = 3000;

/// Whether `cloud.setup.state`'s answer says a connection serves `family` now; undefined when it does not say.
export function cloudV2SetupServed(answer: unknown, family: string): boolean | undefined {
  const families = (answer as { families?: unknown } | null | undefined)?.families;
  if (!families || typeof families !== "object") return undefined;
  const value = Object.getOwnPropertyDescriptor(families, family)?.value;
  return typeof value === "boolean" ? value : undefined;
}

export type CloudV2SetupWatchPort = {
  /// `cloud.setup.state`'s answer; a rejection is a read that said nothing.
  read(): Promise<unknown>;
  /// A connection serving the family came since the card showed. Called once.
  connected(): void;
  /// The window's focus and the page's visibility, and a timer: the page's own unless a test gives them.
  listen?(check: () => void): () => void;
  every?(check: () => void, ms: number): () => void;
};

function listenPage(check: () => void): () => void {
  if (typeof window === "undefined" || typeof document === "undefined") return () => {};
  const shown = () => {
    if (!isPageHidden(document)) check();
  };
  window.addEventListener("focus", shown);
  const stopVisibility = subscribePageVisibilityWake(shown);
  return () => {
    window.removeEventListener("focus", shown);
    stopVisibility();
  };
}

function everyPage(check: () => void, ms: number): () => void {
  return startVisibleInterval(check, ms, { runOnResume: false });
}

/// Watches for a connection serving `family`; the returned function ends the watch (the card went).
export function watchCloudV2Setup(family: string, port: CloudV2SetupWatchPort): () => void {
  let over = false;
  let reading = false;
  // Whether the family was served at the first read: a start refused although a connection serves the family
  // (an expired login) is not answered by that same connection still being there.
  let before: boolean | undefined;
  const stops: (() => void)[] = [];
  const stop = () => {
    over = true;
    for (const end of stops.splice(0)) end();
  };
  const check = () => {
    if (over || reading) return;
    reading = true;
    port.read().then(
      (answer) => {
        reading = false;
        if (over) return;
        const served = cloudV2SetupServed(answer, family);
        if (served === undefined) return;
        if (before === undefined) {
          before = served;
          return;
        }
        if (!served) {
          before = false;
          return;
        }
        if (before) return;
        stop();
        port.connected();
      },
      () => {
        reading = false;
      },
    );
  };
  stops.push((port.listen ?? listenPage)(check), (port.every ?? everyPage)(check, CLOUD_V2_SETUP_POLL_MS));
  check();
  return stop;
}
