// The Set Up cmux page's one view: the React card in its shipped look, sized to by the host.
import { observeElementResize } from "../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { useCallback, useEffect, useLayoutEffect, useRef, useSyncExternalStore } from "react";
import { cardStrings, type Strings } from "./strings";
import { SetupCard } from "./SetupCard";
import { SETUP_OPS } from "./ops";
import type { SetupCardStore } from "./store";

export function SetupCardPage({ store, strings: stringsProp }: { store: SetupCardStore; strings?: Strings }) {
  const state = useSyncExternalStore(store.subscribe, store.getSnapshot, store.getSnapshot);
  const strings = stringsProp ?? cardStrings();
  const frame = useRef<HTMLDivElement>(null);
  // The host sizes its view to the card: measured after each render (a state change) and after each
  // layout change. A hidden page gets no ResizeObserver callbacks, so the render's own report is
  // what makes a card the host has not sized yet appear.
  const last = useRef(-1);
  const readHeight = useCallback((): number | undefined => {
    const node = frame.current;
    if (!node) return undefined;
    const height = Math.ceil(node.getBoundingClientRect().height);
    // Ignore hidden 0-height collapse once a non-zero height has been reported.
    if (height <= 0 && last.current > 0) return undefined;
    if (height === last.current) return undefined;
    return height;
  }, []);
  const sendHeight = useCallback(
    (height: number | undefined) => {
      if (height === undefined || height === last.current) return;
      last.current = height;
      store.send(SETUP_OPS.size, { height });
    },
    [store],
  );
  useLayoutEffect(() => {
    sendHeight(readHeight());
  });
  useLayoutEffect(() => {
    const node = frame.current;
    if (!node) return;
    const doc = node.ownerDocument;
    let pending = false;
    const stopResize = observeElementResize(node, () => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      pending = false;
      const height = readHeight();
      if (height === undefined) return;
      return () => sendHeight(height);
    });
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!hidden && pending) {
        pending = false;
        sendHeight(readHeight());
      }
    }, doc);
    return () => {
      stopResize();
      stopVisibility();
    };
  }, [readHeight, sendHeight]);
  useEffect(() => {
    const onFocus = () => store.send(SETUP_OPS.focused, {});
    window.addEventListener("focus", onFocus);
    return () => window.removeEventListener("focus", onFocus);
  }, [store]);
  return (
    <div ref={frame} className="setup-card-frame">
      {state && (
        <SetupCard
          strings={strings}
          state={state}
          look="rows"
          onAction={(action) => store.send(SETUP_OPS.run, { action })}
          onHide={() => store.send(SETUP_OPS.hide, {})}
        />
      )}
    </div>
  );
}
