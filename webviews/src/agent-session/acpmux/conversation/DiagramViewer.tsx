// The diagram viewer: one chat diagram or chart (Mermaid, Vega, Vega-Lite, ```chart) over the pane
// in the same Quick Look lightbox as ImageViewer, kept as crisp vector SVG so zooming up to 800%
// stays sharp.
import {
  useCallback,
  useEffect,
  useId,
  useLayoutEffect,
  useRef,
  useState,
  type KeyboardEvent,
  type PointerEvent as ReactPointerEvent,
} from "react";
import {
  DIAGRAM_DOUBLE_CLICK_SCALE,
  DIAGRAM_FIT,
  DIAGRAM_MAX_SCALE,
  DIAGRAM_MIN_SCALE,
  DIAGRAM_STEP,
  prepareDiagramSvg,
  zoomDiagramAbout,
  type DiagramView,
} from "../../../pages/markdown/diagramZoomModel";
import { Button } from "../../../ui/Button";
import { Dialog } from "../../../ui/Dialog";
import { Tooltip } from "../../../ui/Tooltip";
import { focusRoute } from "../../../ui/focusRoute";
import { keyedIconProps } from "../../../ui/DialogButton";
import { watchPress } from "../../../ui/pressRelease";
import { useScrimClose } from "../../../ui/scrimClose";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { belowTabRowStyle, useTabRow } from "../header/tabRow";
import { useT } from "../i18n";
import { Check, Close, Minus, Plus, SaveTray } from "./icons";
import { activeElementToRestore } from "./imageViewerModel";

const UID_STRIP_RE = /[^a-zA-Z0-9_-]/g;
const GESTURE_EVENTS = ["gesturestart", "gesturechange", "gestureend"] as const;

export function DiagramViewer({
  svg,
  title,
  saved = false,
  onSave,
  onClose,
}: {
  svg: SVGSVGElement;
  title: string;
  saved?: boolean;
  onSave?: () => void;
  onClose(): void;
}) {
  const t = useT();
  const below = belowTabRowStyle(useTabRow());
  const uid = useId().replace(UID_STRIP_RE, "");
  const [view, setView] = useState<DiagramView>(DIAGRAM_FIT);
  const [trackedSvg, setTrackedSvg] = useState(svg);
  if (trackedSvg !== svg) {
    setTrackedSvg(svg);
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
  useEffect(() => () => stopPress.current?.(), []);
  const scrim = useScrimClose(onClose, view.scale === DIAGRAM_MIN_SCALE);
  const restoreFocus = useRef<HTMLElement | null>(activeElementToRestore());

  useEffect(() => {
    const target = restoreFocus.current;
    return () => {
      if (!target?.isConnected) return;
      queueMicrotask(() => {
        if (target.isConnected) focusRoute(target, "person", "the diagram viewer closed: restore focus to opener");
      });
    };
  }, []);

  // Switching diagrams ends any active pan drag pre-paint so the new diagram opens fitted.
  useLayoutEffect(() => {
    stopPress.current?.();
    stopPress.current = undefined;
    drag.current = undefined;
  }, [svg]);

  useLayoutEffect(() => {
    const host = canvasElement;
    if (!host) return;
    const clone = prepareDiagramSvg(svg, `cmux-dv-${uid}-`);
    host.replaceChildren(host.ownerDocument.importNode(clone, true));
    return () => {
      host.replaceChildren();
    };
  }, [canvasElement, svg, uid]);

  const center = () => {
    const box = stage.current?.getBoundingClientRect();
    return box ? { x: box.left + box.width / 2, y: box.top + box.height / 2 } : { x: 0, y: 0 };
  };
  const fromCenter = (clientX: number, clientY: number) => {
    const c = center();
    return { x: clientX - c.x, y: clientY - c.y };
  };

  // Pinch and Cmd/Ctrl-wheel zoom about the pointer; plain wheel pans while zoomed.
  useEffect(() => {
    const element = stageElement;
    if (!element) return;
    const doc = element.ownerDocument;
    let pinchFrom: DiagramView | undefined;
    let attached = false;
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
    const attach = () => {
      if (attached) return;
      attached = true;
      for (const type of GESTURE_EVENTS) element.addEventListener(type, onGesture);
      element.addEventListener("wheel", onWheel, { passive: false });
    };
    const detach = () => {
      pinchFrom = undefined;
      if (!attached) return;
      attached = false;
      element.removeEventListener("wheel", onWheel);
      for (const type of GESTURE_EVENTS) element.removeEventListener(type, onGesture);
    };
    if (!isPageHidden(doc)) attach();
    const unsubscribe = onPageVisibilityChange((hidden) => {
      if (hidden) detach();
      else attach();
    }, doc);
    return () => {
      unsubscribe();
      detach();
    };
  }, [stageElement]);

  const zoomBy = (factor: number) =>
    setView((current) => zoomDiagramAbout(current, current.scale * factor, { x: 0, y: 0 }));
  const resetZoom = () => setView(DIAGRAM_FIT);

  const onKeyDown = (event: KeyboardEvent) => {
    if (event.defaultPrevented || event.nativeEvent.isComposing || event.keyCode === 229) return;
    if (event.metaKey || event.ctrlKey || event.altKey) return;
    const key = event.key;
    if (key === " " && !event.shiftKey && !(event.target as Element).closest?.("button")) onClose();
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
      label={title}
      className="acpmux-image-viewer acpmux-image-lightbox acpmux-diagram-viewer"
      backdropClassName="acpmux-image-viewer-backdrop acpmux-image-lightbox-backdrop"
      style={below}
      initialFocus={close}
      // ui-allow: the viewer's own zoom keys (+, -, 0, Space), as ImageViewer has.
      onKeyDown={onKeyDown}
    >
      <div className="acpmux-image-viewer-body">
        <div className="acpmux-image-viewer-bar ui-glass" data-glass-level="popover">
          <span className="acpmux-image-viewer-title">{title}</span>
          <Tooltip label={t("diagram.zoomOut")} shortcut="-">
            <Button
              bare
              className="acpmux-image-viewer-action"
              aria-label={t("diagram.zoomOut")}
              aria-keyshortcuts="-"
              disabled={atMin}
              onClick={() => zoomBy(1 / DIAGRAM_STEP)}
            >
              <Minus size={14} />
            </Button>
          </Tooltip>
          <Tooltip label={t("diagram.resetZoom")} shortcut="0">
            <Button
              bare
              className="acpmux-image-viewer-action acpmux-diagram-viewer-zoom"
              aria-label={t("diagram.resetZoom")}
              aria-keyshortcuts="0"
              disabled={atMin}
              onClick={resetZoom}
            >
              {percent}
            </Button>
          </Tooltip>
          <Tooltip label={t("diagram.zoomIn")} shortcut="+">
            <Button
              bare
              className="acpmux-image-viewer-action"
              aria-label={t("diagram.zoomIn")}
              aria-keyshortcuts="+"
              disabled={atMax}
              onClick={() => zoomBy(DIAGRAM_STEP)}
            >
              <Plus size={14} />
            </Button>
          </Tooltip>
          {onSave && (
            <Tooltip label={saved ? t("artifact.saved") : t("artifact.save")}>
              <Button
                bare
                className="acpmux-image-viewer-action"
                aria-label={saved ? t("artifact.saved") : t("artifact.save")}
                onClick={onSave}
              >
                {saved ? <Check size={14} /> : <SaveTray size={14} />}
              </Button>
            </Tooltip>
          )}
          <Button
            bare
            className="acpmux-image-viewer-action"
            ref={close}
            {...keyedIconProps(t("image.close"), "escape")}
            onClick={onClose}
          >
            <Close />
          </Button>
        </div>
        {/* Pointer zoom and pan; the keyboard does the same from the dialog (+, -, 0). */}
        {/* oxlint-disable-next-line jsx-a11y/click-events-have-key-events, jsx-a11y/no-static-element-interactions */}
        <div
          ref={stageRef}
          className={`acpmux-image-viewer-stage${view.scale > DIAGRAM_MIN_SCALE ? " is-zoomed" : ""}`}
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
            className="acpmux-diagram-viewer-card"
            style={{ transform: `translate(${view.x}px, ${view.y}px) scale(${view.scale})` }}
          />
        </div>
      </div>
    </Dialog>
  );
}
