import { lazy, Suspense, useSyncExternalStore, memo } from "react";
import { cloudEnvironmentRequest, subscribeCloudEnvironment } from "./cloudEnvironment";
import { useReleaseFlag } from "../../experiments/releaseFlags";

const Editor = lazy(() => import("./CloudEnvironmentEditorContent"));

/** Keep the editor and its catalog off the chat’s startup path until an entry point opens it. */
function CloudEnvironmentEditorView() {
  const request = useSyncExternalStore(subscribeCloudEnvironment, cloudEnvironmentRequest);
  // Environments are cmux Cloud's: never opened while it is off by release flag.
  const cloudOn = useReleaseFlag("cloudRelease");
  return request && cloudOn ? (
    <Suspense fallback={null}>
      <Editor />
    </Suspense>
  ) : null;
}

// The pane draws again on every streamed token (its snapshot is new each time); these take no props that change
// with it, so they draw only when their own props or state do (bench/transcript-scroll-roundtrip.bench.ts, STREAM=1).
export const CloudEnvironmentEditor = memo(CloudEnvironmentEditorView);
