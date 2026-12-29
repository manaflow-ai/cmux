import { observeElementResize } from "../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { useEffect, useLayoutEffect, useMemo, useRef, useSyncExternalStore, type ReactNode } from "react";
import { pageHostClient } from "../../agent-session/acpmux/pageHostClient";
import { SessionInfoSection } from "../../agent-session/acpmux/session-info/SessionInfoSection";
import type { SessionInfoSectionId } from "../../agent-session/acpmux/session-info/sessionInfoState";
import type { PageClient } from "../../pages/shared/pageClient";
import { SceneFailure } from "./SceneFailure";
import { SceneRenderer } from "./SceneRenderer";
import { appSceneIcon } from "./SceneSymbol";
import { AppPanelsClient, appPanelsDevClient, panelId, type MountContext, type MountedPanel } from "./panelsClient";
export type { AppPanel, MountContext } from "./panelsClient";
export type AppPanelSection = { id: SessionInfoSectionId; title: string; symbol?: string; node: ReactNode };

export function useAppPanelSections(
  context: MountContext | undefined,
  injectedClient?: PageClient | null,
): AppPanelSection[] {
  const client = injectedClient === undefined ? (pageHostClient() ?? appPanelsDevClient()) : injectedClient;
  const sessionId = context?.session_id;
  const cwd = context?.cwd;
  const branch = context?.branch;
  const harness = context?.harness;
  // A fresh inline context object on a transcript update never restarts a mount.
  const owner = useMemo(
    () =>
      new AppPanelsClient(
        client,
        sessionId
          ? {
              session_id: sessionId,
              ...(cwd !== undefined && { cwd }),
              ...(branch !== undefined && { branch }),
              ...(harness !== undefined && { harness }),
            }
          : undefined,
      ),
    [client, sessionId, cwd, branch, harness],
  );
  const panels = useSyncExternalStore(owner.subscribe, owner.getSnapshot, owner.getSnapshot);
  useEffect(() => {
    owner.start();
    const stop = () => owner.stop();
    // Native pane retirement can discard the document without unmounting React first.
    globalThis.addEventListener?.("pagehide", stop);
    return () => {
      globalThis.removeEventListener?.("pagehide", stop);
      owner.stop();
    };
  }, [owner]);
  return useMemo(
    () =>
      panels.map((mounted) => {
        const id = panelId(mounted.panel);
        return {
          id,
          title: mounted.panel.title,
          symbol: mounted.panel.symbol,
          node: <SceneMount key={id} mounted={mounted} />,
        };
      }),
    [panels],
  );
}

const noSlice = () => null;
const noSliceStream = () => () => {};

/** One mounted scene as the host's model draws it: nothing while loading, the scene once ready, and
 * the failure row (Reload, Copy Error, Details) or the disconnected line in its place. Reports its
 * drawn height to the host (`layout`) whenever it changes. The host scrolls the panel outside the page,
 * so the scene draws whole; a long LazyVStack windows against the host's visible slice once it sends one. */
export function SceneMount({ mounted }: { mounted: MountedPanel }) {
  const { store, dispatch, reload, layout, resolveAsset, visibleSlice } = mounted;
  const status = useSyncExternalStore(store.subscribeStatus, store.getStatus, store.getStatus);
  const slice = useSyncExternalStore(
    visibleSlice?.subscribe ?? noSliceStream,
    visibleSlice?.get ?? noSlice,
    visibleSlice?.get ?? noSlice,
  );
  const box = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    const element = box.current;
    if (!element) return;
    const doc = element.ownerDocument;
    let pending = false;
    let lastHeight: number | undefined;
    const readHeight = (target: Element, fromObserver: boolean): number | undefined => {
      const height = target.getBoundingClientRect().height;
      // Ignore hidden-tab 0-height collapse once a positive height has been reported.
      if (fromObserver && height <= 0 && lastHeight !== undefined && lastHeight > 0) return undefined;
      if (height === lastHeight) return undefined;
      return height;
    };
    const sendHeight = (height: number | undefined) => {
      if (height === undefined || height === lastHeight) return;
      lastHeight = height;
      layout(height);
    };
    if (isPageHidden(doc)) pending = true;
    else sendHeight(readHeight(element, false));
    const stopResize = observeElementResize(element, (entry) => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      pending = false;
      if (!entry) return;
      const height = readHeight(entry.target, true);
      if (height === undefined) return;
      return () => {
        if (element.isConnected) sendHeight(height);
      };
    });
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!hidden && pending) {
        pending = false;
        sendHeight(readHeight(element, false));
      }
    }, doc);
    return () => {
      stopResize();
      stopVisibility();
    };
  }, [layout]);
  return (
    <div ref={box} className="cmux-app-scene-mount" data-status={status.state}>
      {status.state === "failed" || status.state === "disconnected" ? (
        // retry-prompt-ok: Reload runs the app's script again, only from the person's click.
        <SceneFailure status={status} onReload={reload} />
      ) : (
        <SceneRenderer
          store={store}
          dispatch={dispatch}
          resolveAsset={resolveAsset}
          hostScrolled
          visibleSlice={slice}
        />
      )}
    </div>
  );
}

export function AppPanelSection({
  section,
  open = true,
  onOpenChange,
}: {
  section: AppPanelSection;
  open?: boolean;
  onOpenChange?: (open: boolean) => void;
}) {
  return (
    <SessionInfoSection
      id={section.id}
      title={section.title}
      icon={section.symbol ? appSceneIcon(section.symbol) : undefined}
      open={open}
      onOpenChange={onOpenChange}
    >
      {section.node}
    </SessionInfoSection>
  );
}
