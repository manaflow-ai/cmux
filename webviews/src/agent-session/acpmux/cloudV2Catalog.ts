/// Cloud v2 behind the composer's Cloud options (cloudOptions/) and the Cloud Environment editor
/// (CloudEnvironmentEditorContent.tsx): the snapshot list, the environment list and the editor's read, save and
/// create, with the menus, the editor and their strings unchanged.
///
/// The bridge reads the account's environments and snapshots from Cloud v2's control plane
/// (cloud-ts/apps/cmux-bridge/src/catalog.ts) and answers them in the shapes these calls already answer:
///   cloud.snapshot.list        the snapshots, newest first as the menu sorts them
///   cloud.environment.list     the environments
///   cloud.environment.get      one of them (from the list read last, else asked)
///   cloud.environment.update   the editor's Save (asked: Save is the person's click)
///   cloud.environment.create   a new one, built from the repository the chat has picked
///   cloud.environment.derive   no suggested script: Cloud v2 derives none
/// A list is told unasked to a chat the page starts in no folder and ends (as the repository picker's is,
/// cloudV2GitHub.ts), so opening a menu spends no press; a write is asked with the press that made it.
/// Off (no `cloud-v2` harness), and for every other method, each call goes to the host as before.
import type { CloudEnvironment } from "../../pages/cloud/environmentModel";
import { postNative } from "./native";

type Call = (method: string, params: Record<string, unknown>) => Promise<unknown>;

/// The bridge's answer (`_meta["cmux.cloud"].catalog`, catalog.ts `CatalogAnswer`).
export type CloudV2Catalog = {
  environments?: CloudEnvironment[];
  snapshots?: { id: string; name: string; created_at: string }[];
  environment?: CloudEnvironment;
  deleted?: string;
  error?: string;
};

export type CloudV2CatalogPort = {
  /// Cloud v2 is on.
  on(): boolean;
  /// Starts a chat of the bridge nobody sees, in no folder, and hands `heard` each `_meta` the bridge says of it
  /// unasked, until `heard` answers true or the wait is over; the chat is ended then.
  told(heard: (meta: unknown) => boolean): Promise<void>;
  /// Asks the bridge `cloud_catalog <value>` in such a chat; its whole answer. Takes the person's press.
  ask(value: string): Promise<unknown>;
  /// The GitHub repository (`owner/name`) the new chat has picked, for a new environment; none: no repository.
  repo?(): string | undefined;
};

/// How long one read serves the menus: the snapshot row, then the variables row, are one read.
export const CLOUD_V2_CATALOG_FRESH_MS = 30_000;

/// The catalog of an answer, undefined for an answer that carries none.
export function cloudV2CatalogOf(answer: unknown): CloudV2Catalog | undefined {
  const cloud = (answer as { _meta?: Record<string, unknown> } | undefined)?._meta?.["cmux.cloud"];
  const raw = (cloud as { catalog?: unknown } | undefined)?.catalog;
  return raw && typeof raw === "object" ? (raw as CloudV2Catalog) : undefined;
}

const refusal = (code: string, message: string) => Object.assign(new Error(message), { code });

/// The Cloud options' host (`call`) with Cloud v2 in front. `host` is the app's own.
export function cloudV2CatalogCall(port: CloudV2CatalogPort, host: Call, now: () => number = Date.now): Call {
  let last: { at: number; catalog: CloudV2Catalog } | undefined;
  let running: Promise<CloudV2Catalog | undefined> | undefined;
  const lists = (fresh = false): Promise<CloudV2Catalog | undefined> => {
    if (!fresh && last && now() - last.at < CLOUD_V2_CATALOG_FRESH_MS) return Promise.resolve(last.catalog);
    if (running) return running;
    const reading = new Promise<CloudV2Catalog | undefined>((resolve) => {
      const heard = (meta: unknown) => {
        const catalog = cloudV2CatalogOf({ _meta: meta });
        if (!catalog?.environments || !catalog.snapshots) return false;
        last = { at: now(), catalog };
        resolve(catalog);
        return true;
      };
      const done = () => {
        running = undefined;
        resolve(last?.catalog);
      };
      port.told(heard).then(done, done);
    });
    running = reading;
    return reading;
  };
  // A write or a single read: asked with the press, and the one environment it answers replaces its row.
  const asked = async (value: string): Promise<CloudEnvironment> => {
    const catalog = cloudV2CatalogOf(await port.ask(value));
    if (!catalog?.environment) throw refusal("cloud_environment.unavailable", "");
    const environment = catalog.environment;
    if (last?.catalog.environments) {
      const rest = last.catalog.environments.filter((item) => item.id !== environment.id);
      last = { at: last.at, catalog: { ...last.catalog, environments: [...rest, environment] } };
    }
    return environment;
  };
  return async (method, params) => {
    if (!port.on()) return host(method, params);
    switch (method) {
      case "cloud.snapshot.list": {
        const catalog = await lists();
        return catalog ? { snapshots: catalog.snapshots ?? [] } : host(method, params);
      }
      case "cloud.environment.list": {
        const catalog = await lists();
        return catalog ? (catalog.environments ?? []) : host(method, params);
      }
      case "cloud.environment.get": {
        const id = typeof params.id === "string" ? params.id : "";
        const kept = (await lists())?.environments?.find((item) => item.id === id);
        return kept ?? asked(`get:${id}`);
      }
      case "cloud.environment.update":
        return asked(`update:${JSON.stringify({ id: params.id, patch: params.patch })}`);
      case "cloud.environment.create": {
        const environment = (params.environment ?? {}) as { name?: unknown };
        const repo = port.repo?.();
        return asked(`create:${JSON.stringify({ name: environment.name, ...(repo ? { repo } : {}) })}`);
      }
      case "cloud.environment.derive":
        // Cloud v2 suggests no setup script: the editor then offers none (an empty one is no suggestion).
        return { setup: { script: "" } };
    }
    return host(method, params);
  };
}

let routed: Call | undefined;

/// Routes the Cloud options' and the editor's calls through `call` (undefined: the app's own host again).
export function routeCloudCatalog(call: Call | undefined): void {
  routed = call;
}

/// The host the Cloud options menu and the Cloud Environment editor call: Cloud v2's when routed, else the app's.
export const cloudCatalogHost: Call = (method, params) => (routed ?? postNative)(method, params);
