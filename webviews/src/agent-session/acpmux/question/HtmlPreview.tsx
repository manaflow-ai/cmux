// An option preview an agent wrote as HTML (Claude Code launched with
// CLAUDE_CODE_QUESTION_PREVIEW_FORMAT=html: "HTML mockups of UI layouts or components, formatted code
// snippets, visual comparisons or diagrams", a fragment with inline styles and no script or style
// tag). It draws in a frame of its own, never in the pane's document:
// - the frame is sandboxed without scripts, so nothing in the fragment runs (no script, no event
//   handler attribute, no javascript: link), and it cannot submit, open or navigate the pane;
// - its document carries a policy that loads nothing (no network, no remote image or font), on top
//   of the pane's own, which an srcdoc frame inherits;
// - the fragment is cleaned first (`previewDocument`): elements that load or navigate (script,
//   frames, embeds, meta, base, link, SVG animation) are dropped and links lose their targets. The
//   cleaning is a second line: a remote url() in an inline style survives it, and only the
//   policy keeps that from loading.
// The frame shares the pane's origin (allow-same-origin without allow-scripts), only so the card can
// read the picture's height and grow to it, up to a cap past which it scrolls.
import { observeElementResize } from "../../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { useContext, useLayoutEffect, useMemo, useRef, useState } from "react";
import { flushSync } from "react-dom";
import { renderFrameCSS } from "../conversation/renderBase";
import {
  HtmlPreviewLookContext,
  HTML_PREVIEW_MIN_HEIGHT,
  HTML_PREVIEW_MAX_HEIGHT,
  previewDocument,
} from "./htmlPreviewModel";
/// The picture's height in the frame, clamped to the card's range.
const clampHeight = (height: number) =>
  Math.min(HTML_PREVIEW_MAX_HEIGHT, Math.max(HTML_PREVIEW_MIN_HEIGHT, Math.ceil(height)));

export function HtmlPreview({ html, title }: { html: string; title: string }) {
  const look = useContext(HtmlPreviewLookContext);
  const frame = useRef<HTMLIFrameElement>(null);
  const [height, setHeight] = useState(HTML_PREVIEW_MIN_HEIGHT);
  const heightRef = useRef(HTML_PREVIEW_MIN_HEIGHT);
  // Built once per fragment: the theme is read when that fragment first shows.
  // The canvas look is an artboard with the picture inset on it; the others have no edge to clear.
  const srcDoc = useMemo(() => previewDocument(html, renderFrameCSS(), look === "canvas" ? 12 : 0), [html, look]);
  // The height follows the picture: measured when the frame loads and whenever the frame's width
  // changes (the card or pane resized, which reflows the picture). The picture's own box, not the
  // document's scroll height, which never drops below the frame's current height, so a shorter
  // picture shrinks the frame. Stops with the preview: the observer is disconnected and the load
  // listener removed on unmount or a new fragment.
  useLayoutEffect(() => {
    const element = frame.current;
    if (!element) return;
    const readNext = (): number | null => {
      if (element.clientWidth <= 0) return null;
      const root = element.contentDocument?.documentElement;
      if (!root) return null;
      const measured = root.getBoundingClientRect().height;
      if (measured <= 0) return null;
      const next = clampHeight(measured);
      return next === heightRef.current ? null : next;
    };
    const doc = element.ownerDocument;
    let pending = false;
    const onLoad = () => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      pending = false;
      const next = readNext();
      if (next !== null) {
        heightRef.current = next;
        setHeight(next);
      }
    };
    element.addEventListener("load", onLoad);
    const stopResize = observeElementResize(element, () => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      pending = false;
      const next = readNext();
      if (next === null) return;
      return () => {
        flushSync(() => {
          heightRef.current = next;
          setHeight(next);
        });
      };
    });
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!hidden && pending) {
        pending = false;
        onLoad();
      }
    }, doc);
    return () => {
      element.removeEventListener("load", onLoad);
      stopResize();
      stopVisibility();
    };
  }, [srcDoc]);
  return (
    <iframe
      ref={frame}
      className="acpmux-question-html"
      data-look={look}
      title={title}
      srcDoc={srcDoc}
      // ui-allow: no scripts; same-origin only so the card can read the picture's height.
      sandbox="allow-same-origin"
      referrerPolicy="no-referrer"
      loading="lazy"
      style={{ height }}
    />
  );
}
