import { lazy, Suspense, useSyncExternalStore, memo } from "react";
import { cloudEnvironmentRequest, subscribeCloudEnvironment } from "./cloudEnvironment";

const Editor = lazy(() => import("./CloudEnvironmentEditorContent"));

/** Keep the editor and its catalog off the chat’s startup path until an entry point opens it. */
function CloudEnvironmentEditorView() {
  const request = useSyncExternalStore(subscribeCloudEnvironment, cloudEnvironmentRequest);
  return request ? (
    <Suspense fallback={null}>
      <Editor />
    </Suspense>
  ) : null;
}

// The pane draws again on every streamed token (its snapshot is new each time); these take no props that change
// with it, so they draw only when their own props or state do (bench/transcript-scroll-roundtrip.bench.ts, STREAM=1).
export const CloudEnvironmentEditor = memo(CloudEnvironmentEditorView);
