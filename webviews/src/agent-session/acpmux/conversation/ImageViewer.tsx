// The image viewer: one chat image over the pane, zoomed and panned in place, with arrows
// through every image of the chat (chatImages.ts).
import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type KeyboardEvent,
  type PointerEvent as ReactPointerEvent,
} from "react";
import { Dialog } from "../../../ui/Dialog";
import { Tooltip } from "../../../ui/Tooltip";
import { watchPress } from "../../../ui/pressRelease";
import { isPageHidden } from "../../../ui/visibleInterval";

import { belowTabRowStyle, useTabRow } from "../header/tabRow";
import { useT } from "../i18n";
import { postNative } from "../native";
import type { ChatImage } from "./chatImages";
import { copyImage } from "./clipboard";
import { COPIED_MS } from "./copyButtonModel";
import { Check, ChevronLeft, ChevronRight, Close, Copy, Folder, Globe } from "./icons";
import { MIN_SCALE, type View, FIT, activeElementToRestore, zoomAbout, dataUrl } from "./imageViewerModel";
import { keyedIconProps } from "../../../ui/DialogButton";
import { useScrimClose } from "../../../ui/scrimClose";
/// What a double click or the + key zooms to from the fitted image.
const STEP = 2;

/// Show in Finder (the image's file when a reply named one inside the folders, else a copy) or
/// Open in browser tab (a copy), by the host (AgentPaneImageCopies.swift): one request, so one
/// click covers the host's fallback to the copy.
async function imageAction(method: "image.reveal" | "image.openInPane", image: ChatImage): Promise<void> {
  const src = await dataUrl(image.src);
  await postNative(
    method,
    method === "image.reveal" && image.path ? { src, name: image.alt, path: image.path } : { src, name: image.alt },
  );
}

function runCopyImage(src: string): Promise<boolean> {
  try {
    return Promise.resolve(copyImage(src)).then(
      () => true,
      () => false,
    );
  } catch {
    return Promise.resolve(false);
  }
}

function runImageAction(method: "image.reveal" | "image.openInPane", image: ChatImage): Promise<boolean> {
  try {
    return Promise.resolve(imageAction(method, image)).then(
      () => true,
      () => false,
    );
  } catch {
    return Promise.resolve(false);
  }
}

export function ImageViewer({
  images,
  index,
  onIndex,
  onClose,
}: {
  images: readonly ChatImage[];
  index: number;
  onIndex(index: number): void;
  onClose(): void;
}) {
  const t = useT();
  const below = belowTabRowStyle(useTabRow());
  const count = images.length;
  const clampedIndex = count > 0 ? Math.min(Math.max(0, index), count - 1) : -1;
  const image = clampedIndex >= 0 ? images[clampedIndex] : undefined;
  const [view, setView] = useState<View>(FIT);
  // The view a pinch started from, read by the gesture listener (registered once).
  const viewRef = useRef(view);
  useLayoutEffect(() => {
    viewRef.current = view;
  }, [view]);
  const [copied, setCopied] = useState<"copied" | "failed" | undefined>();
  // The image action (Show in Finder, Open in browser tab) that could not open this image.
  const [failed, setFailed] = useState<"image.reveal" | "image.openInPane" | undefined>();
  const stage = useRef<HTMLDivElement | null>(null);
  // The stage as state too: the dialog's portal mounts it after the first commit, and the pinch
  // and wheel listeners attach once it is there.
  const [stageElement, setStageElement] = useState<HTMLDivElement | null>(null);
  const stageRef = useCallback((element: HTMLDivElement | null) => {
    stage.current = element;
    setStageElement(element);
  }, []);
  const close = useRef<HTMLButtonElement>(null);
  const drag = useRef<{ id: number; x: number; y: number } | undefined>(undefined);
  // Stops following the pan's press (watchPress); the viewer gone mid-pan leaves no listener behind.
  const stopPress = useRef<() => void>(undefined);
  useEffect(() => () => stopPress.current?.(), []);
  // A click beside the fitted image closes the viewer (ui/scrimClose.ts, shared by every media
  // viewer). Its `pressed` also keeps the second click of the double click that opened the viewer
  // from zooming the image that just opened (#27955).
  const scrim = useScrimClose(onClose, view.scale === MIN_SCALE);
  const restoreFocus = useRef<HTMLElement | null>(activeElementToRestore());
  const copyTimer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const onCloseRef = useRef(onClose);
  const onIndexRef = useRef(onIndex);
  useLayoutEffect(() => {
    onCloseRef.current = onClose;
    onIndexRef.current = onIndex;
  });
  useEffect(() => {
    if (count === 0) onCloseRef.current();
    else if (clampedIndex !== index) onIndexRef.current(clampedIndex);
  }, [count, clampedIndex, index]);

  useEffect(() => {
    const target = restoreFocus.current;
    return () => {
      if (!target?.isConnected) return;
      // The dialog portal and Base UI's focus guard unmount in the same commit. Queue the restore
      // after that cleanup so focus does not briefly land on the document body.
      queueMicrotask(() => {
        if (target.isConnected) target.focus();
      });
    };
  }, []);

  const [trackedImage, setTrackedImage] = useState(() => ({ clampedIndex, src: image?.src }));
  if (trackedImage.clampedIndex !== clampedIndex || trackedImage.src !== image?.src) {
    setTrackedImage({ clampedIndex, src: image?.src });
    if (view !== FIT) setView(FIT);
    if (copied !== undefined) setCopied(undefined);
    if (failed !== undefined) setFailed(undefined);
  }
  const mounted = useRef(true);
  const copyGeneration = useRef(0);
  const actionGeneration = useRef(0);
  useLayoutEffect(() => {
    copyGeneration.current += 1;
    actionGeneration.current += 1;
    clearTimeout(copyTimer.current);
    copyTimer.current = undefined;
    stopPress.current?.();
    stopPress.current = undefined;
    drag.current = undefined;
  }, [clampedIndex, image?.src]);
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      copyGeneration.current += 1;
      actionGeneration.current += 1;
      clearTimeout(copyTimer.current);
      copyTimer.current = undefined;
    };
  }, []);

  const step = useCallback(
    (by: number) => {
      if (count > 1) onIndex((clampedIndex + by + count) % count);
    },
    [count, clampedIndex, onIndex],
  );

  const center = () => {
    const box = stage.current?.getBoundingClientRect();
    return box ? { x: box.left + box.width / 2, y: box.top + box.height / 2 } : { x: 0, y: 0 };
  };
  const fromCenter = (clientX: number, clientY: number) => {
    const c = center();
    return { x: clientX - c.x, y: clientY - c.y };
  };

  // A pinch zooms about the pointer: WebKit sends it as gesture events, other engines as a wheel
  // event with Control. Command-scroll zooms too; a scroll pans a zoomed image. The listeners are
  // not passive, so the pane never scrolls or magnifies behind.
  useEffect(() => {
    const element = stageElement;
    if (!element) return;
    let pinchFrom: View | undefined;
    const onGesture = (event: Event) => {
      if (isPageHidden(element.ownerDocument)) {
        pinchFrom = undefined;
        return;
      }
      event.preventDefault();
      const gesture = event as Event & { scale?: number; clientX?: number; clientY?: number };
      if (event.type === "gesturestart") pinchFrom = viewRef.current;
      else if (event.type === "gesturechange" && pinchFrom && typeof gesture.scale === "number") {
        const from = pinchFrom;
        const point = fromCenter(gesture.clientX ?? center().x, gesture.clientY ?? center().y);
        setView(zoomAbout(from, from.scale * gesture.scale, point));
      } else if (event.type === "gestureend") pinchFrom = undefined;
    };
    for (const type of ["gesturestart", "gesturechange", "gestureend"]) element.addEventListener(type, onGesture);
    const onWheel = (event: WheelEvent) => {
      if (isPageHidden(element.ownerDocument)) return;
      event.preventDefault();
      if (event.ctrlKey || event.metaKey) {
        const point = fromCenter(event.clientX, event.clientY);
        setView((current) => zoomAbout(current, current.scale * Math.exp(-event.deltaY * 0.01), point));
      } else
        setView((current) =>
          current.scale === MIN_SCALE
            ? current
            : { ...current, x: current.x - event.deltaX, y: current.y - event.deltaY },
        );
    };
    element.addEventListener("wheel", onWheel, { passive: false });
    return () => {
      element.removeEventListener("wheel", onWheel);
      for (const type of ["gesturestart", "gesturechange", "gestureend"]) element.removeEventListener(type, onGesture);
    };
  }, [stageElement]);

  const onKeyDown = (event: KeyboardEvent) => {
    if (event.defaultPrevented || event.nativeEvent.isComposing || event.keyCode === 229) return;
    if (event.metaKey || event.ctrlKey || event.altKey) return;
    const key = event.key;
    // Space closes, as Quick Look does; on a bar button it presses that button instead.
    if (key === " " && !event.shiftKey && !(event.target as Element).closest?.("button")) onClose();
    else if (key === "ArrowLeft" && !event.shiftKey) step(-1);
    else if (key === "ArrowRight" && !event.shiftKey) step(1);
    else if (key === "+" || key === "=") setView((current) => zoomAbout(current, current.scale * STEP, { x: 0, y: 0 }));
    else if (key === "-") setView((current) => zoomAbout(current, current.scale / STEP, { x: 0, y: 0 }));
    else if (key === "0") setView(FIT);
    else return;
    event.preventDefault();
    event.stopPropagation();
  };

  const onPointerDown = (event: ReactPointerEvent) => {
    if (view.scale === MIN_SCALE || event.button !== 0 || isPageHidden(event.currentTarget.ownerDocument)) return;
    event.currentTarget.setPointerCapture(event.pointerId);
    drag.current = { id: event.pointerId, x: event.clientX, y: event.clientY };
    // The pan ends on its release, also one the page never hears (over another window, or after the
    // window lost focus mid-pan).
    stopPress.current?.();
    stopPress.current = watchPress(event.currentTarget.ownerDocument, { pointerId: event.pointerId, end: endDrag });
  };
  const onPointerMove = (event: ReactPointerEvent) => {
    const from = drag.current;
    if (!from || from.id !== event.pointerId) return;
    if (isPageHidden(event.currentTarget.ownerDocument)) {
      stopPress.current?.();
      endDrag();
      return;
    }
    drag.current = { ...from, x: event.clientX, y: event.clientY };
    setView((current) => ({
      ...current,
      x: current.x + event.clientX - from.x,
      y: current.y + event.clientY - from.y,
    }));
  };
  const endDrag = () => {
    stopPress.current = undefined;
    drag.current = undefined;
  };

  if (!image) return null;
  const copyLabel =
    copied === "copied" ? t("image.copied") : copied === "failed" ? t("image.copyFailed") : t("image.copy");
  const actionLabel = (method: "image.reveal" | "image.openInPane") =>
    failed === method ? t("image.actionFailed") : t(method === "image.reveal" ? "image.reveal" : "image.openInTab");
  const act = (method: "image.reveal" | "image.openInPane") => {
    // The result belongs to the latest request on this image; a newer action or image switch wins.
    const acted = image;
    const id = ++actionGeneration.current;
    setFailed((current) => (current === method ? undefined : current));
    void runImageAction(method, acted).then((ok) => {
      if (!mounted.current || actionGeneration.current !== id) return;
      setFailed(ok ? undefined : method);
    });
  };
  // A browser tab never opens an SVG copy (the host refuses: it could run script).
  const opensInTab = !/^data:image\/svg\+xml/i.test(image.src);
  // The shared dialog (ui/Dialog) traps focus, makes the pane behind inert, closes on Escape and
  // gives focus back to the image that opened it. A lightbox, as Quick Look is (Leo, 2026-11-27: "ok the
  // screenshots thing needs to not opaque out everything else. just have what normal standards are for
  // this. some lowered opaity?"): the popup itself draws no glass (a `.ui-glass` dialog is the App's
  // full-pane sheet veil), the backdrop dims the chat, the image sits at its own size, and only the
  // small bar of name and actions is glass.
  return (
    <Dialog
      open
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      label={image.alt || t("image.viewer")}
      className="acpmux-image-viewer acpmux-image-lightbox"
      backdropClassName="acpmux-image-viewer-backdrop acpmux-image-lightbox-backdrop"
      style={below}
      initialFocus={close}
      // ui-allow: the viewer's own image keys (the arrows step, + - 0 zoom), as an image canvas has.
      onKeyDown={onKeyDown}
    >
      <div className="acpmux-image-viewer-body">
        <div className="acpmux-image-viewer-bar ui-glass" data-glass-level="popover">
          <span className="acpmux-image-viewer-title">{image.alt}</span>
          {count > 1 && (
            <span className="acpmux-image-viewer-count">{t("image.position", { index: clampedIndex + 1, count })}</span>
          )}
          <Tooltip label={copyLabel}>
            <button
              type="button"
              className="acpmux-image-viewer-action"
              aria-label={copyLabel}
              onClick={() => {
                // The result belongs to the latest copy request on this image; a newer copy or switch wins.
                const copiedSrc = image.src;
                const id = ++copyGeneration.current;
                void runCopyImage(copiedSrc).then((ok) => {
                  if (!mounted.current || copyGeneration.current !== id) return;
                  clearTimeout(copyTimer.current);
                  copyTimer.current = undefined;
                  setCopied(ok ? "copied" : "failed");
                  if (ok) {
                    const handle = setTimeout(() => {
                      if (copyTimer.current !== handle) return;
                      copyTimer.current = undefined;
                      if (mounted.current) setCopied(undefined);
                    }, COPIED_MS);
                    copyTimer.current = handle;
                  }
                });
              }}
            >
              {copied === "copied" ? <Check /> : <Copy />}
            </button>
          </Tooltip>
          <button
            type="button"
            className="acpmux-image-viewer-action"
            aria-label={actionLabel("image.reveal")}
            title={actionLabel("image.reveal")}
            onClick={() => act("image.reveal")}
          >
            <Folder />
          </button>
          {opensInTab && (
            <button
              type="button"
              className="acpmux-image-viewer-action"
              aria-label={actionLabel("image.openInPane")}
              title={actionLabel("image.openInPane")}
              onClick={() => act("image.openInPane")}
            >
              <Globe />
            </button>
          )}
          <button
            type="button"
            className="acpmux-image-viewer-action"
            ref={close}
            {...keyedIconProps(t("image.close"), "escape")}
            onClick={onClose}
          >
            <Close />
          </button>
        </div>
        {/* Pointer zoom and pan; the keyboard does the same from the dialog (+, -, 0). */}
        {/* oxlint-disable-next-line jsx-a11y/click-events-have-key-events, jsx-a11y/no-static-element-interactions */}
        <div
          ref={stageRef}
          className={`acpmux-image-viewer-stage${view.scale > MIN_SCALE ? " is-zoomed" : ""}`}
          onPointerDown={onPointerDown}
          onMouseDown={scrim.props.onMouseDown}
          onPointerMove={onPointerMove}
          onDoubleClick={(event) => {
            if (!scrim.pressed.current) return;
            const point = fromCenter(event.clientX, event.clientY);
            setView((current) => (current.scale > MIN_SCALE ? FIT : zoomAbout(current, STEP, point)));
          }}
          onClick={scrim.props.onClick}
        >
          <img
            className="acpmux-image-viewer-image"
            src={image.src}
            alt={image.alt}
            draggable={false}
            decoding="sync"
            style={{ transform: `translate(${view.x}px, ${view.y}px) scale(${view.scale})` }}
          />
        </div>
        {count > 1 && (
          <>
            <button
              type="button"
              className="acpmux-image-viewer-step is-previous"
              {...keyedIconProps(t("image.previous"), "left")}
              onClick={() => step(-1)}
            >
              <ChevronLeft size={20} />
            </button>
            <button
              type="button"
              className="acpmux-image-viewer-step is-next"
              {...keyedIconProps(t("image.next"), "right")}
              onClick={() => step(1)}
            >
              <ChevronRight size={20} />
            </button>
          </>
        )}
      </div>
    </Dialog>
  );
}
