import { lazy, Suspense, useSyncExternalStore } from "react";
import { metalRowsAsked, subscribeMetalRows } from "./asked";
import type { SourceProps } from "./Source";

const Source = lazy(() => import("./Source"));

/// Sends the transcript's drawn rows to the app while it asks for them; draws nothing itself. A page
/// nobody asks (every release and nightly) reads one attribute and never loads the rest.
export function MetalRowSource(props: SourceProps) {
  const asked = useSyncExternalStore(subscribeMetalRows, metalRowsAsked, () => false);
  if (!asked || !props.sessionId) return null;
  return (
    <Suspense fallback={null}>
      <Source key={props.sessionId} {...props} />
    </Suspense>
  );
}
