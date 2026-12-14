// An extension's part of the New Tab page (`cmux.newtab/1`, picked in `tabs.newTabApp`): a slot
// over cmux's own composer, never in its place (Leo, 2026-11-16, of an extension that replaced the
// page: "it's also unusable, and it also messes up the app ... the fundamental integration is just so
// stupid"). The composer, its focus and its input-ready report stay cmux's whatever the extension
// does: a refused mount, a render that throws, a host that never answers or a scene that never
// comes only empty this slot, and nothing else on the page or in the pane waits on it.
import { Component, type ErrorInfo, type ReactNode, useEffect, useEffectEvent, useRef, useState } from "react";
import { lazyChunk } from "../../../lazyChunk";
import type { PageClient } from "../../../pages/shared/pageClient";
import type { SceneOpenTarget } from "../../../apps/scene/sceneHost";
import "./appSlot.css";

/// How long the extension has to draw its first scene before the slot gives up for this visit. The
/// page never waits on it; the deadline only ends the mount, so a host that never answers leaves no
/// work behind.
export const NEW_TAB_APP_DEADLINE_MS = 2000;

type SlotSceneModule = typeof import("./NewTabAppSlotScene");
let slotSceneModule: SlotSceneModule | undefined;
let slotSceneLoad: Promise<SlotSceneModule> | undefined;

/** Fetches the New Tab extension scene renderer chunk once. */
export const loadNewTabAppSlotScene = lazyChunk((): Promise<SlotSceneModule> => {
  slotSceneLoad ??= import("./NewTabAppSlotScene").then(
    (module) => (slotSceneModule = module),
    (error: unknown) => {
      slotSceneLoad = undefined;
      throw error;
    },
  );
  return slotSceneLoad;
});

type Props = {
  /// The extension the person picked (`tabs.newTabApp`), whose `cmux.newtab/1` draws in the slot.
  app: string;
  /// The folder the new tab starts in: the mount context's `cwd`.
  cwd?: string;
  /// The app is missing, hidden or disabled, failed, threw, went away or did not draw in time: the
  /// slot is empty for the rest of this visit. Called once, with the reason.
  onUnavailable(reason: string): void;
  /// A New Tab `.opens(...)` target, handled through cmux's own card or Recently Closed path.
  onOpen?: (target: SceneOpenTarget) => void;
  /// Tests and the gallery inject their host and clock; the page uses the page host's.
  client?: PageClient | null;
  deadlineMs?: number;
};

/** The slot: its room is drawn from the first frame (screen.css `.nt-app-slot`), so the composer
 * under it never moves when the scene arrives or goes. */
export function NewTabAppSlot(props: Props) {
  const [gone, setGone] = useState(false);
  const [scene, setScene] = useState(slotSceneModule);
  // Exact once: a deadline and a failed status in the same tick both read the last render's `gone`.
  const gaveUp = useRef(false);
  // A plain callback, not an effect event: the boundary and the scene call it from outside this
  // component's effects (NewTabAppSlotScene wraps it in its own effect event).
  const giveUp = (reason: string) => {
    if (gaveUp.current) return;
    gaveUp.current = true;
    setGone(true);
    // The error journal (`cmux errors`) keeps the reason; the page shows none of it.
    console.warn(`New Tab: ${props.app} left its slot empty: ${reason}`);
    props.onUnavailable(reason);
  };
  const failLoad = useEffectEvent((error: unknown) => giveUp(`its scene failed to load: ${String(error)}`));
  useEffect(() => {
    if (gone || scene) return;
    let live = true;
    loadNewTabAppSlotScene().then(
      (loaded) => live && setScene(() => loaded),
      (error) => live && failLoad(error),
    );
    return () => {
      live = false;
    };
  }, [gone, scene]);
  const SlotScene = scene?.NewTabAppSlotScene;
  return (
    <div className="nt-app-slot" data-app={props.app} data-gone={gone || undefined}>
      {!gone && SlotScene && (
        <SlotBoundary onError={(error) => giveUp(`its scene threw: ${String(error)}`)}>
          <SlotScene {...props} onGone={giveUp} />
        </SlotBoundary>
      )}
    </div>
  );
}

/** A scene that throws while it draws empties only the slot, never the page around it. */
class SlotBoundary extends Component<{ onError(error: unknown): void; children: ReactNode }, { failed: boolean }> {
  state = { failed: false };

  static getDerivedStateFromError(): { failed: boolean } {
    return { failed: true };
  }

  componentDidCatch(error: unknown, info: ErrorInfo) {
    console.error("New Tab: an extension's scene threw", error, info.componentStack);
    this.props.onError(error);
  }

  render() {
    return this.state.failed ? null : this.props.children;
  }
}
