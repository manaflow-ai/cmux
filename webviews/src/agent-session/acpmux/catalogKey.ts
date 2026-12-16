// Keep this module free of React so the synchronous New Tab script can read the same catalog as the picker.
// v2 entries carry refusalConfirmed. A v1 catalog cannot distinguish a sign-in refusal from a
// transient probe failure, so the first pane after the upgrade fetches a new catalog.
export const HARNESS_CATALOG_STORAGE_KEY = "cmux.acpmux.harnessCatalog.v2";
