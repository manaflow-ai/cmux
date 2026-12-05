import { useEffect, useState, useSyncExternalStore } from "react";
import { EnvironmentSheet } from "../../pages/cloud/EnvironmentSheet";
import { EnvironmentStore } from "../../pages/cloud/environmentStore";
import { createStrings } from "../../pages/shared/i18n";
import table from "../../pages/cloud/generated/strings.json";
import { cloudEnvironmentRequest, closeCloudEnvironmentRequest, subscribeCloudEnvironment } from "./cloudEnvironment";
import { cloudCatalogHost } from "./cloudV2Catalog";

type Client = ConstructorParameters<typeof EnvironmentStore>[0];
/// The app's host, or Cloud v2's while it is on (cloudV2Catalog.ts).
const host = <T,>(method: string, params: Record<string, unknown> = {}) => cloudCatalogHost(method, params) as Promise<T>;

export default function CloudEnvironmentEditorContent() {
  const request = useSyncExternalStore(subscribeCloudEnvironment, cloudEnvironmentRequest);
  const [strings] = useState(() => createStrings(table));
  const [store] = useState(
    () =>
      new EnvironmentStore({
        list: () => host("cloud.environment.list"),
        get: (id) => host("cloud.environment.get", { id }),
        update: (id, patch) => host("cloud.environment.update", { id, patch }),
        derive: (options) => host("cloud.environment.derive", options),
        create: (environment) => host("cloud.environment.create", { environment }),
      } satisfies Client),
  );
  useEffect(() => {
    if (!request) return;
    void store.open(request);
    const stop = store.subscribe(() => {
      if (!store.getSnapshot().open) closeCloudEnvironmentRequest(request.request);
    });
    return () => {
      stop();
      store.close();
    };
  }, [request, store]);
  return <EnvironmentSheet store={store} strings={strings} />;
}
