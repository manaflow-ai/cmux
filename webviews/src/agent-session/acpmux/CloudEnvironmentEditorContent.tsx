import { useEffect, useState, useSyncExternalStore } from "react";
import { EnvironmentSheet } from "../../pages/cloud/EnvironmentSheet";
import { EnvironmentStore } from "../../pages/cloud/environmentStore";
import { createStrings } from "../../pages/shared/i18n";
import table from "../../pages/cloud/environment/generated/strings.json";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { postNative } from "./native";
import { cloudEnvironmentRequest, closeCloudEnvironmentRequest, subscribeCloudEnvironment } from "./cloudEnvironment";

export default function CloudEnvironmentEditorContent() {
  const request = useSyncExternalStore(subscribeCloudEnvironment, cloudEnvironmentRequest);
  const [strings, setStrings] = useState(() => createStrings(table));
  useEffect(() => {
    const onLanguageChange = () =>
      setStrings((prev) => {
        const next = createStrings(table);
        return next.language === prev.language ? prev : next;
      });
    let attached = false;
    const attach = () => {
      if (attached) return;
      attached = true;
      window.addEventListener("languagechange", onLanguageChange);
    };
    const detach = () => {
      if (!attached) return;
      attached = false;
      window.removeEventListener("languagechange", onLanguageChange);
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) detach();
      else {
        attach();
        onLanguageChange();
      }
    });
    if (!isPageHidden()) attach();
    return () => {
      stopVisibility();
      detach();
    };
  }, []);
  const [store] = useState(
    () =>
      new EnvironmentStore({
        list: () => postNative("cloud.environment.list"),
        get: (id) => postNative("cloud.environment.get", { id }),
        update: (id, patch) => postNative("cloud.environment.update", { id, patch }),
        derive: (options) => postNative("cloud.environment.derive", options),
        create: (environment) => postNative("cloud.environment.create", { environment }),
      }),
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
