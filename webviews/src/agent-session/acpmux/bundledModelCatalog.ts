// Lazy-loaded bundled model catalog snapshot (250.4 kB JSON). Kept out of pane.js's eager boot
// graph because warm launches already hold the host's last catalog in localStorage and live
// launches fetch models.catalog from the host/daemon; this chunk loads only as a cold-start or
// offline fallback (modelCatalogHost.ts).
import bundledCatalog from "../../../../web/data/model-catalog/snapshot.json";
import { type ModelCatalog, registerBundledCatalogFallback, withProviderHarnesses } from "./modelCatalogData";

/** The catalog bundled with the page: what the picker shows before the host answers, and offline. */
export const BUNDLED_MODEL_CATALOG: ModelCatalog = {
  ...(bundledCatalog as ModelCatalog),
  delivery: "bundled",
  harnesses: withProviderHarnesses((bundledCatalog as ModelCatalog).harnesses),
};

registerBundledCatalogFallback(BUNDLED_MODEL_CATALOG);
