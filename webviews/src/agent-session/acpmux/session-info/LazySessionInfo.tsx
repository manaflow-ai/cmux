// The web Session Info panel and sections load on demand when the drawer opens, keeping ~100+ kB
// of section components out of pane.js's initial boot graph (test/agent-pane-startup-graph.test.ts).
//
// The opening waits for that code (`useSessionInfoLoaded`): its slide in from the right
// (ui/presence.ts) plays on the panel itself, so it starts once the panel can be drawn. Before,
// the first open ran its `from` and `shown` phases with nothing on screen while the chunk loaded,
// then the panel popped in already shown, with no slide.
import { useEffect, useSyncExternalStore, type ComponentProps } from "react";

type SessionInfoModule = typeof import("./SessionInfo");

let loaded: SessionInfoModule | undefined;
let loading: Promise<SessionInfoModule> | undefined;
const listeners = new Set<() => void>();

/** Loads the panel's code once; resolves when it can be drawn. */
export function loadSessionInfo(): Promise<SessionInfoModule> {
  loading ??= import("./SessionInfo").then((module) => {
    loaded = module;
    for (const listener of listeners) listener();
    return module;
  });
  return loading;
}

const subscribe = (listener: () => void) => {
  listeners.add(listener);
  return () => {
    listeners.delete(listener);
  };
};
const isLoaded = () => loaded !== undefined;

/** Whether the panel's code is here, loading it once `wanted` (the person asked for the panel). */
export function useSessionInfoLoaded(wanted: boolean): boolean {
  const ready = useSyncExternalStore(subscribe, isLoaded, isLoaded);
  useEffect(() => {
    if (wanted && !ready) void loadSessionInfo();
  }, [wanted, ready]);
  return ready;
}

// Drawn only once `useSessionInfoLoaded` is true (SessionInfoPresence), so the code is here.
export function LazySessionInfoPanel(props: ComponentProps<SessionInfoModule["MemoSessionInfoPanel"]>) {
  const { MemoSessionInfoPanel } = loaded!;
  return <MemoSessionInfoPanel {...props} />;
}

export function LazySessionInfoSections(props: ComponentProps<SessionInfoModule["MemoSessionInfoSections"]>) {
  const { MemoSessionInfoSections } = loaded!;
  return <MemoSessionInfoSections {...props} />;
}
