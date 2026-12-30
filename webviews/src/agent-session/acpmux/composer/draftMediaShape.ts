// A local draft's picture can arrive after its path. Reserve one box from its first paint while
// resolving the path and sending independently. Only the renderer subscribes to this measurement.
import { useSyncExternalStore } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

import { imageSize, thumbRatio } from "./imageWork";
import { videoShapeOf } from "./videoShape";

const NOOP = () => {};
export const localDraftShape = Symbol("local draft tile shape");
const VIDEO_EXT_RE = /\.(mov|mp4|m4v)$/i;
const VIDEO_MIME_RE = /video\/(quicktime|mp4)/;
const IMAGE_EXT_RE = /\.(png|jpe?g|gif|webp)$/i;
const IMAGE_MIME_RE = /image\/(png|jpeg|gif|webp)/;
export type LocalDraftShape = {
  read(): number;
  /** The box the draft drew, or a known header ratio when the file was sent before mounting. */
  forSend(): number | undefined;
  subscribe(paint: () => void): () => void;
};

export function draftShapeOf(file: File, video: boolean): LocalDraftShape {
  const hasSizeHeader = video
    ? VIDEO_EXT_RE.test(file.name) || VIDEO_MIME_RE.test(file.type)
    : IMAGE_EXT_RE.test(file.name) || IMAGE_MIME_RE.test(file.type);
  let ratio = hasSizeHeader ? 0 : 1;
  let measured: number | undefined;
  let displayed: number | undefined;
  const paints = new Set<() => void>();
  const cleanups = new Set<() => void>();
  const settle = (value: number | undefined) => {
    if (ratio) return;
    ratio = value || 1;
    if (paints.size) displayed = ratio;
    for (const stop of cleanups) stop();
    cleanups.clear();
    for (const paint of paints) paint();
    paints.clear();
  };
  if (hasSizeHeader) {
    const header = video
      ? videoShapeOf(file)
      : imageSize(file, () => ratio !== 0).then((size) =>
          size?.width && size.height ? thumbRatio(size.width, size.height) : undefined,
        );
    void header.then(
      (value) => {
        measured = value;
        settle(value);
      },
      () => settle(undefined),
    );
  }
  return {
    read: () => ratio,
    forSend: () => displayed ?? measured,
    subscribe(paint) {
      if (ratio) {
        displayed = ratio;
        return NOOP;
      }
      if (typeof requestAnimationFrame !== "function") {
        settle(undefined);
        return NOOP;
      }
      paints.add(paint);
      // A video's header read is bounded by its own deadline (videoShape.ts VIDEO_HEADER_WAIT_MS),
      // and its tile stays unseen until then: cut short at a frame, a recording whose `moov` follows
      // its media drew a square chip while its sent tile is its 16:9 (Leo, 2026-11-10: "the preview
      // placeholder boxes are incongruent ... and the chat attachment itself").
      if (video) return () => paints.delete(paint);
      // The sent image shows the full picture, so allow its short header read three frames to
      // preserve that aspect, pausing frame waits while the tab is hidden.
      const doc = typeof document === "undefined" ? undefined : document;
      let frames = 3;
      let frame: number | undefined;
      let active = true;
      const cancelFrame = () => {
        if (frame !== undefined) {
          cancelAnimationFrame(frame);
          frame = undefined;
        }
      };
      const stopWatch = () => {
        if (!active) return;
        active = false;
        cleanups.delete(stopWatch);
        cancelFrame();
        stopVisibility();
      };
      const tick = () => {
        frame = undefined;
        if (!active || ratio) {
          stopWatch();
          return;
        }
        if (isPageHidden(doc)) return;
        if (--frames) frame = requestAnimationFrame(tick);
        else {
          stopWatch();
          settle(undefined);
        }
      };
      const arm = () => {
        if (!active || ratio || frame !== undefined || isPageHidden(doc)) return;
        frame = requestAnimationFrame(tick);
      };
      const stopVisibility = onPageVisibilityChange((hidden) => {
        if (!active || ratio) {
          stopWatch();
          return;
        }
        if (hidden) cancelFrame();
        else arm();
      }, doc);
      cleanups.add(stopWatch);
      arm();
      return () => {
        paints.delete(paint);
        stopWatch();
      };
    },
  };
}

const absent = () => undefined;
const idle = () => NOOP;
export function useDraftRatio(shape: LocalDraftShape | undefined): number | undefined {
  return useSyncExternalStore(shape?.subscribe ?? idle, shape?.read ?? absent, absent);
}
