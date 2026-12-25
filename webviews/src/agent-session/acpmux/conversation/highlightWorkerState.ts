// The worker's explicit failure marker is authoritative for code cards, even when a pool object
// already exists. One observer is shared by mounted cards; the last unsubscribe disconnects it.
import { observeRootAttributes } from "../../../ui/rootAttributeObserver";
export function highlightWorkerFailed(): boolean {
  return typeof document !== "undefined" && document.documentElement.dataset.cmuxHighlightWorker === "failed";
}

export function subscribeHighlightWorker(listener: () => void): () => void {
  return observeRootAttributes(
    typeof document !== "undefined" ? document : undefined,
    ["data-cmux-highlight-worker"],
    listener,
  );
}
