// A render card above a turn's answer (renderCall.ts): the agent's HTML, live, in the isolated
// offline artifact frame (`cmux-agent://render/artifact` or `cmux-page://cmux.agent/__artifact`).
// The frame is an origin of its own, sandboxed without same-origin, so the HTML cannot reach the
// pane, its bridge or acpmux; its policy allows no network connection. The frame asks for the HTML
// once it loads and reports its height; the card grows to it, up to a cap a reader can lift.
// Nothing runs until the reader presses Run: the frame shares the pane's web process, so a busy
// loop in agent HTML would freeze the pane. Open hands the page to the side panel beside the chat
// (ArtifactPanel.tsx), with its source a tab away.
import { type ReactNode, useContext, useEffect, useRef, useState } from "react";
import { readRenderPage } from "../chips/host";
import { useT } from "../i18n";
import { artifactGallery } from "./artifactSandbox";
import { InlinePreview } from "./InlinePreview";
import { CopyButton } from "./CopyButton";
import { ArtifactContext } from "./artifactPreview";
import { ChevronDown, Expand, OpenTab, PlayTriangle } from "./icons";
import "./cardFit.css";
import type { AcpmuxActivity } from "../model";
import { ranRenders, rememberRanRender, renderRunKey, RenderActionContext, useRenderFrame } from "./renderFrame";
import { RenderPages, renderCall, type RenderCall } from "./renderCall";
import { renderFrameURL } from "./renderCardModel";
/// The tallest a card draws until the reader expands it.
const COLLAPSED_MAX_HEIGHT = 560;
/// Slop (px) before treating reported content width as wider than the inline card well.
const OVERFLOW_X_SLOP = 4;
/// Upper bound on an inline frame canvas width inside its horizontally scrollable well.
const MAX_INLINE_FRAME_WIDTH = 1600;

/// `card` is a render tool call's card key (renderCall.ts `renderPages`): Open hands it with the page.
export function RenderCard({ call, card, actions }: { call: RenderCall; card?: string; actions?: ReactNode }) {
  const t = useT();
  const endpoint = renderFrameURL();
  const open = useContext(ArtifactContext);
  const { sessionId, onAction } = useContext(RenderActionContext);
  const contentKey = call.path ? `path:${call.path}` : call.html;
  const runKey = renderRunKey(sessionId, contentKey);
  const [loadedHtml, setLoadedHtml] = useState<string | undefined>(() => (call.html ? call.html : undefined));
  const effectiveHtml = call.html || loadedHtml || "";
  const {
    frame,
    height,
    width: reportedWidth,
    viewportWidth,
  } = useRenderFrame(effectiveHtml, onAction ? { onAction } : undefined);
  const wellRef = useRef<HTMLDivElement>(null);
  const [wellWidth, setWellWidth] = useState(0);
  const [naturalWidth, setNaturalWidth] = useState<number>();
  const [scrolledEnd, setScrolledEnd] = useState(false);
  const [expanded, setExpanded] = useState(false);
  const [running, setRunning] = useState(() => ranRenders.has(runKey));
  const [left, setLeft] = useState(false);
  const loads = useRef(0);
  const mountedRef = useRef(true);
  const openingRef = useRef(false);
  const openSeqRef = useRef(0);
  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
      openSeqRef.current += 1;
      openingRef.current = false;
    };
  }, []);
  useEffect(() => {
    openSeqRef.current += 1;
    openingRef.current = false;
    setRunning(ranRenders.has(runKey));
    setLoadedHtml(call.html ? call.html : undefined);
    setLeft(false);
    loads.current = 0;
  }, [runKey, call.html]);
  useEffect(() => {
    if (!endpoint || !running || effectiveHtml || !call.path) return;
    let cancelled = false;
    void readRenderPage(call.path).then(
      (html) => {
        if (!cancelled && html) setLoadedHtml(html);
      },
      () => {},
    );
    return () => {
      cancelled = true;
    };
  }, [endpoint, running, effectiveHtml, call.path]);
  const openArtifact = () => {
    if (!open) return;
    if (effectiveHtml) {
      open({ kind: "html", lang: "html", code: effectiveHtml, ...(card && { render: card }) });
      return;
    }
    if (!endpoint || !call.path || openingRef.current) return;
    openingRef.current = true;
    const seq = ++openSeqRef.current;
    void readRenderPage(call.path)
      .then(
        (html) => {
          if (!mountedRef.current || openSeqRef.current !== seq || !html) return;
          setLoadedHtml(html);
          open({ kind: "html", lang: "html", code: html, ...(card && { render: card }) });
        },
        () => {},
      )
      .finally(() => {
        if (openSeqRef.current === seq) openingRef.current = false;
      });
  };
  const run = () => {
    if (!endpoint) return;
    rememberRanRender(runKey);
    loads.current = 0;
    setLeft(false);
    setRunning(true);
  };
  const title = call.title ?? t("render.untitled");
  const tall = height > COLLAPSED_MAX_HEIGHT;
  const active = !!endpoint && running && !left;
  useEffect(() => {
    setNaturalWidth(undefined);
    setScrolledEnd(false);
  }, [runKey]);
  useEffect(() => {
    if (!active) return;
    const well = wellRef.current;
    if (!well) return;
    const measure = () => {
      const next = Math.floor(well.clientWidth);
      if (next > 0) setWellWidth((prev) => (prev === next ? prev : next));
    };
    measure();
    if (typeof ResizeObserver === "undefined") return;
    // row-motion-ok: observes inline well width for horizontal overflow framing, never animates row height
    const observer = new ResizeObserver((entries) => {
      const width = entries[0]?.contentRect.width ?? well.clientWidth;
      const next = Math.floor(width);
      if (next > 0) setWellWidth((prev) => (prev === next ? prev : next));
    });
    observer.observe(well);
    return () => observer.disconnect();
  }, [active, effectiveHtml]);
  useEffect(() => {
    setNaturalWidth((prev) => {
      if (prev !== undefined && wellWidth > 0 && wellWidth >= prev) {
        return undefined;
      }
      if (reportedWidth === undefined || reportedWidth <= 0) return prev;
      const referenceWidth = Math.max(viewportWidth ?? 0, wellWidth);
      if (referenceWidth > 0 && reportedWidth > referenceWidth + OVERFLOW_X_SLOP) {
        const nextNatural = Math.min(MAX_INLINE_FRAME_WIDTH, reportedWidth);
        return prev !== undefined && prev >= nextNatural ? prev : nextNatural;
      }
      return prev;
    });
  }, [reportedWidth, viewportWidth, wellWidth]);
  const wide = active && naturalWidth !== undefined && (wellWidth === 0 || naturalWidth > wellWidth + OVERFLOW_X_SLOP);
  const atScrollEnd = wide && scrolledEnd;
  const clipped = active && tall && !expanded;
  // Only the gallery supports passive HTML outside the native pane. Other replays
  // keep the original card and escaped source without granting Run or reading files.
  if (!endpoint && call.html && artifactGallery())
    return <InlinePreview key={call.html} kind="html" code={call.html} lang="html" label={title} actions={actions} />;
  return (
    <div
      className="acpmux-render-card cv-fit"
      data-running={active ? "true" : "false"}
      data-wide={wide ? "true" : undefined}
      data-clipped={clipped ? "true" : undefined}
    >
      <div className="acpmux-render-card-head cv-fit-row">
        <span
          className="acpmux-render-card-title cv-fit-text"
          // tooltip-allow: a long title is cut to the line beside its buttons; its whole text is the tooltip
          title={title}
        >
          {title}
        </span>
        {/* The buttons wrap under the title in a narrow card and shrink to icons (cardFit.css). */}
        <span className="cv-fit-actions">
          {(!endpoint || !running) && (
            <button
              type="button"
              className="acpmux-review-changes acpmux-render-card-run"
              title={t("render.run")}
              aria-label={t("render.run")}
              disabled={!endpoint}
              onClick={run}
            >
              <PlayTriangle size={10} />
              <span className="cv-fit-label">{t("render.run")}</span>
            </button>
          )}
          {active && tall && (
            <button
              type="button"
              className="acpmux-review-changes"
              aria-expanded={expanded}
              title={expanded ? t("render.collapse") : t("render.expand")}
              aria-label={expanded ? t("render.collapse") : t("render.expand")}
              onClick={() => setExpanded((value) => !value)}
            >
              {expanded ? <ChevronDown size={12} /> : <Expand size={12} />}
              <span className="cv-fit-label">{expanded ? t("render.collapse") : t("render.expand")}</span>
            </button>
          )}
          {!endpoint && <CopyButton text={call.html || call.path || ""} label={t("code.copy")} />}
          {open && (endpoint || call.html) && (
            <button
              type="button"
              className="acpmux-review-changes acpmux-render-card-open"
              data-prominent={wide ? "true" : undefined}
              aria-label={t("artifact.open")}
              title={t("artifact.open")}
              onClick={openArtifact}
            >
              <OpenTab size={12} />
              <span className="cv-fit-label">{t("artifact.open")}</span>
            </button>
          )}
          {actions}
        </span>
      </div>
      {!endpoint && (
        <div className="cv-codeblock__body">
          <pre className="cv-code-plain selectable">{call.html || call.path}</pre>
        </div>
      )}
      {active && endpoint && effectiveHtml && (
        <div
          className="acpmux-render-card-stage"
          data-overflow-x={wide ? "true" : undefined}
          data-scrolled-end={atScrollEnd ? "true" : undefined}
          data-clipped-y={clipped ? "true" : undefined}
        >
          <div
            ref={wellRef}
            className="acpmux-render-card-well"
            onScroll={
              wide
                ? (event) => {
                    const el = event.currentTarget;
                    const atEnd = el.scrollLeft + el.clientWidth >= el.scrollWidth - OVERFLOW_X_SLOP;
                    setScrolledEnd((prev) => (prev === atEnd ? prev : atEnd));
                  }
                : undefined
            }
          >
            <iframe
              ref={frame}
              className="acpmux-render-card-frame"
              src={endpoint}
              title={title}
              sandbox="allow-scripts"
              allow=""
              referrerPolicy="no-referrer"
              onLoad={() => {
                // Load #1 is the bootstrap document; Load #2 is `document.open/write/close`. Any load
                // after that indicates an unexpected navigation attempt, so unmount the frame.
                loads.current += 1;
                if (loads.current > 2) setLeft(true);
              }}
              style={{
                height: expanded ? height : Math.min(height, COLLAPSED_MAX_HEIGHT),
                ...(wide && naturalWidth ? { width: naturalWidth, minWidth: naturalWidth } : {}),
              }}
            />
          </div>
          {wide && <div className="acpmux-render-card-fade-x" aria-hidden="true" />}
          {clipped && (
            <div className="acpmux-render-card-fade-y">
              <div className="acpmux-render-card-fade-actions">
                <button
                  type="button"
                  className="acpmux-review-changes acpmux-render-card-more"
                  onClick={() => setExpanded(true)}
                >
                  <ChevronDown size={12} />
                  <span>{t("render.expand")}</span>
                </button>
                {open && (
                  <button
                    type="button"
                    className="acpmux-review-changes acpmux-render-card-more"
                    onClick={openArtifact}
                  >
                    <OpenTab size={12} />
                    <span>{t("artifact.open")}</span>
                  </button>
                )}
              </div>
            </div>
          )}
        </div>
      )}
    </div>
  );
}

/// A render tool call's card (renderCall.ts `renderPages`). A call that starts a card draws it with the
/// card's latest page (cx-ncc.94); an update that joined an earlier card draws nothing of its own. Each
/// page is its own card instance, so a new page waits for Run like any other.
export function RenderToolCard({ tool }: { tool: NonNullable<AcpmuxActivity["tool"]> }) {
  const pages = useContext(RenderPages);
  const { sessionId } = useContext(RenderActionContext);
  const page = pages?.get(tool.id);
  if (page && page.first !== tool.id) return null;
  const shown = page?.calls.at(-1) ?? renderCall(tool);
  return shown ? (
    <RenderCard key={`${sessionId ?? ""}:${shown.path ?? shown.html}`} call={shown} card={page?.first} />
  ) : null;
}
