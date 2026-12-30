// Zoom/pan vector lightbox for Mermaid and Vega diagrams inside the Markdown page.
import {
  useCallback,
  useEffect,
  useId,
  useLayoutEffect,
  useRef,
  useState,
  useSyncExternalStore,
  type KeyboardEvent,
  type PointerEvent as ReactPointerEvent,
} from "react";
import { Icon } from "../../icons";
import { Button } from "../../ui/Button";
import { Dialog } from "../../ui/Dialog";
import { Tooltip } from "../../ui/Tooltip";
import { keyedIconProps } from "../../ui/DialogButton";
import { watchPress } from "../../ui/pressRelease";
import { useScrimClose } from "../../ui/scrimClose";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import type { Strings } from "../shared/i18n";
import type { DiagramLightboxStore, OpenDiagram } from "./diagramLightboxStore";
import {
  DIAGRAM_DOUBLE_CLICK_SCALE,
  DIAGRAM_FIT,
  DIAGRAM_MAX_SCALE,
  DIAGRAM_MIN_SCALE,
  DIAGRAM_STEP,
  prepareDiagramSvg,
  zoomDiagramAbout,
  type DiagramView,
} from "./diagramZoomModel";
import { L } from "./strings";

const GESTURE_EVENTS = ["gesturestart", "gesturechange", "gestureend"] as const;
const NON_ID_RE = /[^a-zA-Z0-9_-]/g;

export function DiagramLightboxHost({ store, strings }: { store: DiagramLightboxStore; strings: Strings }) {
  const open = useSyncExternalStore(store.subscribe, store.getSnapshot);
  if (!open) return null;
  return <DiagramLightbox diagram={open} strings={strings} onClose={() => store.close()} />;
}

function DiagramLightbox({ diagram, strings, onClose }: { diagram: OpenDiagram; strings: Strings; onClose(): void }) {
  const { t } = strings;
  const uid = useId().replace(NON_ID_RE, "");
  const [view, setView] = useState<DiagramView>(DIAGRAM_FIT);
  const [trackedDiagram, setTrackedDiagram] = useState(diagram);
  if (trackedDiagram !== diagram) {
    setTrackedDiagram(diagram);
    if (view !== DIAGRAM_FIT) setView(DIAGRAM_FIT);
  }
  const viewRef = useRef(view);
  useLayoutEffect(() => {
    viewRef.current = view;
  }, [view]);
  const stage = useRef<HTMLDivElement | null>(null);
  const [stageElement, setStageElement] = useState<HTMLDivElement | null>(null);
  const stageRef = useCallback((element: HTMLDivElement | null) => {
    stage.current = element;
    setStageElement(element);
  }, []);
  const canvas = useRef<HTMLDivElement | null>(null);
  const [canvasElement, setCanvasElement] = useState<HTMLDivElement | null>(null);
  const canvasRef = useCallback((element: HTMLDivElement | null) => {
    canvas.current = element;
    setCanvasElement(element);
  }, []);
  const close = useRef<HTMLButtonElement>(null);
  const drag = useRef<{ id: number; x: number; y: number } | undefined>(undefined);
  const stopPress = useRef<() => void>(undefined);
  useEffect(() => {
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        stopPress.current?.();
        stopPress.current = undefined;
        drag.current = undefined;
      }
    });
    return () => {
      stopVisibility();
      stopPress.current?.();
      stopPress.current = undefined;
      drag.current = undefined;
    };
  }, []);
  const scrim = useScrimClose(onClose, view.scale === DIAGRAM_MIN_SCALE);

  useLayoutEffect(() => {
    const host = canvasElement;
    if (!host) return;
    const clone = prepareDiagramSvg(diagram.svg, `cmux-md-dv-${uid}-`);
    host.replaceChildren(host.ownerDocument.importNode(clone, true));
    return () => {
      host.replaceChildren();
    };
  }, [canvasElement, diagram.svg, uid]);

  const center = () => {
    const box = stage.current?.getBoundingClientRect();
    return box ? { x: box.left + box.width / 2, y: box.top + box.height / 2 } : { x: 0, y: 0 };
  };
  const fromCenter = (clientX: number, clientY: number) => {
    const c = center();
    return { x: clientX - c.x, y: clientY - c.y };
  };

  useEffect(() => {
    const element = stageElement;
    if (!element) return;
    const doc = element.ownerDocument;
    let pinchFrom: DiagramView | undefined;
    const onGesture = (event: Event) => {
      event.preventDefault();
      const gesture = event as Event & { scale?: number; clientX?: number; clientY?: number };
      if (event.type === "gesturestart") pinchFrom = viewRef.current;
      else if (event.type === "gesturechange" && pinchFrom && typeof gesture.scale === "number") {
        const from = pinchFrom;
        const point = fromCenter(gesture.clientX ?? center().x, gesture.clientY ?? center().y);
        setView(zoomDiagramAbout(from, from.scale * gesture.scale, point));
      } else if (event.type === "gestureend") pinchFrom = undefined;
    };
    const onWheel = (event: WheelEvent) => {
      event.preventDefault();
      if (event.ctrlKey || event.metaKey) {
        const point = fromCenter(event.clientX, event.clientY);
        setView((current) => zoomDiagramAbout(current, current.scale * Math.exp(-event.deltaY * 0.01), point));
      } else
        setView((current) =>
          current.scale === DIAGRAM_MIN_SCALE
            ? current
            : { ...current, x: current.x - event.deltaX, y: current.y - event.deltaY },
        );
    };
    let attached = false;
    const attach = () => {
      if (attached) return;
      attached = true;
      for (let i = 0; i < GESTURE_EVENTS.length; i += 1) element.addEventListener(GESTURE_EVENTS[i]!, onGesture);
      element.addEventListener("wheel", onWheel, { passive: false });
    };
    const detach = () => {
      if (!attached) return;
      attached = false;
      pinchFrom = undefined;
      element.removeEventListener("wheel", onWheel);
      for (let i = 0; i < GESTURE_EVENTS.length; i += 1) element.removeEventListener(GESTURE_EVENTS[i]!, onGesture);
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) detach();
      else attach();
    }, doc);
    if (!isPageHidden(doc)) attach();
    return () => {
      stopVisibility();
      detach();
    };
  }, [stageElement]);

  const zoomBy = (factor: number) =>
    setView((current) => zoomDiagramAbout(current, current.scale * factor, { x: 0, y: 0 }));
  const resetZoom = () => setView(DIAGRAM_FIT);

  const onKeyDown = (event: KeyboardEvent) => {
    if (event.metaKey || event.ctrlKey || event.altKey) return;
    const key = event.key;
    if (key === " " && !(event.target as Element).closest?.("button")) onClose();
    else if (key === "+" || key === "=") zoomBy(DIAGRAM_STEP);
    else if (key === "-") zoomBy(1 / DIAGRAM_STEP);
    else if (key === "0") resetZoom();
    else return;
    event.preventDefault();
    event.stopPropagation();
  };

  const endDrag = () => {
    stopPress.current = undefined;
    drag.current = undefined;
  };
  const onPointerDown = (event: ReactPointerEvent) => {
    if (view.scale === DIAGRAM_MIN_SCALE || event.button !== 0) return;
    event.currentTarget.setPointerCapture(event.pointerId);
    drag.current = { id: event.pointerId, x: event.clientX, y: event.clientY };
    stopPress.current?.();
    stopPress.current = watchPress(event.currentTarget.ownerDocument, { pointerId: event.pointerId, end: endDrag });
  };
  const onPointerMove = (event: ReactPointerEvent) => {
    const from = drag.current;
    if (!from || from.id !== event.pointerId) return;
    drag.current = { ...from, x: event.clientX, y: event.clientY };
    setView((current) => ({
      ...current,
      x: current.x + event.clientX - from.x,
      y: current.y + event.clientY - from.y,
    }));
  };

  const percent = `${Math.round(view.scale * 100)}%`;
  const atMin = view.scale <= DIAGRAM_MIN_SCALE + 0.001;
  const atMax = view.scale >= DIAGRAM_MAX_SCALE - 0.001;

  return (
    <Dialog
      open
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      label={diagram.title}
      className="md-diagram-lightbox"
      backdropClassName="md-diagram-lightbox-backdrop"
      initialFocus={close}
      // ui-allow: the viewer's own zoom keys (+, -, 0, Space), as ImageViewer has.
      onKeyDown={onKeyDown}
    >
      <div className="md-diagram-lightbox-body">
        <div className="md-diagram-lightbox-bar ui-glass" data-glass-level="popover">
          <span className="md-diagram-lightbox-title">{diagram.title}</span>
          <Tooltip label={t(L.diagramZoomOut)} shortcut="-">
            <Button
              bare
              className="md-diagram-lightbox-action"
              aria-label={t(L.diagramZoomOut)}
              aria-keyshortcuts="-"
              disabled={atMin}
              onClick={() => zoomBy(1 / DIAGRAM_STEP)}
            >
              <Icon name="minus" />
            </Button>
          </Tooltip>
          <Tooltip label={t(L.diagramResetZoom)} shortcut="0">
            <Button
              bare
              className="md-diagram-lightbox-action md-diagram-lightbox-zoom"
              aria-label={t(L.diagramResetZoom)}
              aria-keyshortcuts="0"
              disabled={atMin}
              onClick={resetZoom}
            >
              {percent}
            </Button>
          </Tooltip>
          <Tooltip label={t(L.diagramZoomIn)} shortcut="+">
            <Button
              bare
              className="md-diagram-lightbox-action"
              aria-label={t(L.diagramZoomIn)}
              aria-keyshortcuts="+"
              disabled={atMax}
              onClick={() => zoomBy(DIAGRAM_STEP)}
            >
              <Icon name="plus" />
            </Button>
          </Tooltip>
          <Button
            bare
            className="md-diagram-lightbox-action"
            ref={close}
            {...keyedIconProps(t(L.findClose), "escape")}
            onClick={onClose}
          >
            <Icon name="close" />
          </Button>
        </div>
        {/* Pointer zoom and pan; the keyboard does the same from the dialog (+, -, 0). */}
        {/* oxlint-disable-next-line jsx-a11y/click-events-have-key-events, jsx-a11y/no-static-element-interactions */}
        <div
          ref={stageRef}
          className={`md-diagram-lightbox-stage${view.scale > DIAGRAM_MIN_SCALE ? " is-zoomed" : ""}`}
          onPointerDown={onPointerDown}
          onMouseDown={scrim.props.onMouseDown}
          onPointerMove={onPointerMove}
          onDoubleClick={(event) => {
            if (!scrim.pressed.current) return;
            const point = fromCenter(event.clientX, event.clientY);
            setView((current) =>
              current.scale > DIAGRAM_MIN_SCALE
                ? DIAGRAM_FIT
                : zoomDiagramAbout(current, DIAGRAM_DOUBLE_CLICK_SCALE, point),
            );
          }}
          onClick={scrim.props.onClick}
        >
          <div
            ref={canvasRef}
            className="md-diagram-lightbox-card"
            style={{ transform: `translate(${view.x}px, ${view.y}px) scale(${view.scale})` }}
          />
        </div>
      </div>
    </Dialog>
  );
}
