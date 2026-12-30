/// Cloud v2 behind the Cloud options' snapshot menu (cloudOptions/SnapshotSection.tsx), with the menu and its
/// strings unchanged.
///
/// The app answers `cloud.snapshot.list` from the current Cloud's machines; a Cloud v2 chat boots from Cloud v2's
/// snapshots, which only its bridge reads (cloud-ts/apps/cmux-bridge/src/catalog.ts). The bridge tells them
/// unasked to a chat the page starts in no folder and ends (as the repository picker's list is,
/// cloudV2GitHub.ts), so opening the menu spends no press.
///
/// Environments are not routed here: `cloud.environment.*` is the app's own in both Clouds, one store for
/// Settings > Projects & Setup, the composer's editor and `cmux env`. A Cloud v2 start names the picked one
/// (cloudV2Moves.ts `cloud_environment`) and the control plane applies it.
/// Off (no `cloud-v2` harness), and for every other method, each call goes to the host as before.
import { postNative } from "./native";
import { cloudV2Refused, cloudV2RefusedHold } from "./cloudV2Refused";

type Call = (method: string, params: Record<string, unknown>) => Promise<unknown>;

/// The bridge's answer (`_meta["cmux.cloud"].catalog`, catalog.ts `CatalogAnswer`).
export type CloudV2Catalog = {
  snapshots: { id: string; name: string; created_at: string }[];
  error?: string;
};

export type CloudV2CatalogPort = {
  /// Cloud v2 is on.
  on(): boolean;
  /// Starts a chat of the bridge nobody sees, in no folder, and hands `heard` each `_meta` the bridge says of it
  /// unasked, until `heard` answers true or the wait is over; the chat is ended then.
  told(heard: (meta: unknown) => boolean): Promise<void>;
};

/// How long one read serves the menu.
export const CLOUD_V2_CATALOG_FRESH_MS = 30_000;

/// The catalog of an answer, undefined for an answer that carries none.
export function cloudV2CatalogOf(answer: unknown): CloudV2Catalog | undefined {
  const cloud = (answer as { _meta?: Record<string, unknown> } | undefined)?._meta?.["cmux.cloud"];
  const raw = (cloud as { catalog?: unknown } | undefined)?.catalog as Partial<CloudV2Catalog> | undefined;
  if (!raw || typeof raw !== "object" || !Array.isArray(raw.snapshots)) return undefined;
  return typeof raw.error === "string" && raw.error
    ? { snapshots: raw.snapshots, error: raw.error }
    : { snapshots: raw.snapshots };
}

/// The Cloud options' host (`call`) with Cloud v2 in front. `host` is the app's own.
export function cloudV2CatalogCall(port: CloudV2CatalogPort, host: Call, now: () => number = Date.now): Call {
  let last: { at: number; catalog: CloudV2Catalog } | undefined;
  let running: Promise<CloudV2Catalog | undefined> | undefined;
  // A read the host refused holds the next ones back (cloudV2Refused.ts); any other end reads again at the next open.
  const refusedHold = cloudV2RefusedHold();
  const read = (): Promise<CloudV2Catalog | undefined> => {
    if (last && now() - last.at < CLOUD_V2_CATALOG_FRESH_MS) return Promise.resolve(last.catalog);
    if (running) return running;
    if (refusedHold.held(now())) return Promise.resolve(last?.catalog);
    const reading = new Promise<CloudV2Catalog | undefined>((resolve) => {
      const heard = (meta: unknown) => {
        const catalog = cloudV2CatalogOf({ _meta: meta });
        if (!catalog) return false;
        // A list that could not be read is drawn (empty) and not kept: the next open reads again.
        if (!catalog.error) last = { at: now(), catalog };
        resolve(catalog);
        return true;
      };
      const done = () => {
        running = undefined;
        resolve(last?.catalog);
      };
      port.told(heard).then(
        () => {
          refusedHold.let();
          done();
        },
        (error: unknown) => {
          if (cloudV2Refused(error)) refusedHold.refused(now());
          done();
        },
      );
    });
    running = reading;
    return reading;
  };
  return async (method, params) => {
    if (method !== "cloud.snapshot.list" || !port.on()) return host(method, params);
    const catalog = await read();
    // A bridge that never answered: no snapshot of the current Cloud is offered to a Cloud v2 start, which
    // could not boot from it.
    return { snapshots: catalog?.snapshots ?? [] };
  };
}

let routed: Call | undefined;

/// Routes the Cloud options' calls through `call` (undefined: the app's own host again).
export function routeCloudCatalog(call: Call | undefined): void {
  routed = call;
}

/// The host the Cloud options menu calls: Cloud v2's when routed, else the app's.
export const cloudCatalogHost: Call = (method, params) => (routed ?? postNative)(method, params);
