/// Cloud v2: the Set up Cloud card of a refused start (`cloud_setup_required`) watches for the connection it asks
/// for. The host's own wait (`cloud.setUp`) answers only the Connect click that began it, and in a real build did
/// not answer at all for a connection added in Settings or with the CLI: the card said "sends when Claude is
/// connected" and stayed. While the card shows, the daemon's connection list (`_acpmux/connections`, the list the
/// bridge picks a start's model login from) is read on a short poll, when the window gets focus back (Settings or
/// the Connect dialog closed) and when the page shows again; a connection that serves Cloud for the family and
/// was not there at the first read ends the wait.

/// The poll's period while the card shows.
export const CLOUD_V2_SETUP_POLL_MS = 3000;

type Connection = {
  id?: unknown;
  families?: unknown;
  enabled?: unknown;
  signed_in?: unknown;
  serves_cloud?: unknown;
};

/// The ids of the connections a Cloud chat of `family` can start on: on, signed in, serving Cloud (the bridge's
/// rule, cloud-ts/apps/cmux-bridge/src/model-login.ts `pickConnection`). `answer`: `_acpmux/connections`' result.
export function cloudV2SetupServing(answer: unknown, family: string): string[] {
  const list = (answer as { connections?: unknown } | null | undefined)?.connections;
  const rows = (Array.isArray(list) ? list : []) as Connection[];
  return rows
    .filter(
      (row) =>
        typeof row?.id === "string" &&
        row.id !== "" &&
        row.enabled !== false &&
        row.signed_in !== false &&
        row.serves_cloud === true &&
        Array.isArray(row.families) &&
        row.families.includes(family),
    )
    .map((row) => row.id as string);
}

export type CloudV2SetupWatchPort = {
  /// `_acpmux/connections`' answer; a rejection is a read that said nothing.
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
    if (document.visibilityState === "visible") check();
  };
  window.addEventListener("focus", check);
  document.addEventListener("visibilitychange", shown);
  return () => {
    window.removeEventListener("focus", check);
    document.removeEventListener("visibilitychange", shown);
  };
}

function everyPage(check: () => void, ms: number): () => void {
  const timer = setInterval(check, ms);
  return () => clearInterval(timer);
}

/// Watches for a connection serving `family`; the returned function ends the watch (the card went).
export function watchCloudV2Setup(family: string, port: CloudV2SetupWatchPort): () => void {
  let over = false;
  let reading = false;
  // The connections serving at the first read: the refusal came with these, so they are not the answer.
  let before: Set<string> | undefined;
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
        const serving = cloudV2SetupServing(answer, family);
        if (!before) {
          before = new Set(serving);
          return;
        }
        if (!serving.some((id) => !before!.has(id))) return;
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
