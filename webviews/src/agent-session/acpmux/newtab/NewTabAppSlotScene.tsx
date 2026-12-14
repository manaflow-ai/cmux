// Lazy-loaded New Tab extension scene mount (SceneRenderer + AppSceneMount + appPanelsDevClient).
// Kept out of pane.js's eager startup bundle so panes without tabs.newTabApp never parse src/apps/scene/.
import { useEffect, useEffectEvent, useMemo, useSyncExternalStore } from "react";
import { AppSceneMount } from "../../../apps/scene/appSceneMount";
import { appPanelsDevClient } from "../../../apps/scene/panelsClient";
import { SceneRenderer } from "../../../apps/scene/SceneRenderer";
import { SceneHostContext, type SceneOpenTarget } from "../../../apps/scene/sceneHost";
import type { PageClient } from "../../../pages/shared/pageClient";
import { pageHostClient } from "../pageHostClient";

export type NewTabAppSlotSceneProps = {
  app: string;
  cwd?: string;
  onUnavailable(reason: string): void;
  onOpen?: (target: SceneOpenTarget) => void;
  client?: PageClient | null;
  deadlineMs?: number;
  onGone(reason: string): void;
};

export const NEW_TAB_APP_DEADLINE_MS = 2000;

export function NewTabAppSlotScene({
  app,
  cwd,
  client: injected,
  deadlineMs = NEW_TAB_APP_DEADLINE_MS,
  onGone,
  onOpen,
}: NewTabAppSlotSceneProps) {
  const client = injected === undefined ? (pageHostClient() ?? appPanelsDevClient()) : injected;
  const mount = useMemo(() => new AppSceneMount(client, "newTab", app, cwd ? { cwd } : {}), [client, app, cwd]);
  const status = useSyncExternalStore(mount.store.subscribeStatus, mount.store.getStatus, mount.store.getStatus);
  const gone = useEffectEvent((reason: string) => onGone(reason));
  useEffect(() => {
    if (status.state === "failed" || status.state === "disconnected") gone(status.reason);
  }, [status]);
  useEffect(() => {
    mount.start();
    const stop = () => mount.stop();
    // Native pane retirement can discard the document without unmounting React first.
    globalThis.addEventListener?.("pagehide", stop);
    return () => {
      globalThis.removeEventListener?.("pagehide", stop);
      mount.stop();
    };
  }, [mount]);
  const drawn = status.state === "ready";
  useEffect(() => {
    if (drawn) return;
    const timer = setTimeout(() => {
      mount.stop();
      gone(`it did not draw within ${deadlineMs / 1000} s`);
    }, deadlineMs);
    return () => clearTimeout(timer);
  }, [mount, drawn, deadlineMs]);
  return (
    <div className="nt-app-slot-body" data-status={status.state} aria-busy={!drawn}>
      {/* The composer owns focus: a scene that arrives late never takes the rest of a prompt. */}
      <SceneHostContext.Provider value={onOpen ? { open: onOpen } : undefined}>
        <SceneRenderer
          store={mount.store}
          dispatch={mount.dispatch}
          resolveAsset={mount.resolveAsset}
          autofocus={false}
        />
      </SceneHostContext.Provider>
    </div>
  );
}
