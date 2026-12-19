// A render card above a turn's answer (renderCall.ts): the agent's HTML, live, in the isolated
// offline artifact frame (`cmux-agent://render/artifact` or `cmux-page://cmux.agent/__artifact`).
// The frame is an origin of its own, sandboxed without same-origin, so the HTML cannot reach the
// pane, its bridge or acpmux; its policy allows no network connection. The frame asks for the HTML
// once it loads and reports its height; the card grows to it, up to a cap a reader can lift.
// Pages start live automatically whenever the native sandboxed frame endpoint is available; if a
// file-backed page fails to read from disk, the card offers Run to retry. Open hands the page to
// the side panel beside the chat (ArtifactPanel.tsx), with its source a tab away.
// A page runs only while its card is within a screen of the viewport (useInView): a long chat, or
// one reopened with many cards, starts no frame, reads no file and runs no script for a card far
// from the reader, and a card scrolled a screen away drops its frame and keeps its height, so a
// page's timers and animation never run unseen (Leo, 2026-12-17: "make sure that it doesnt slow
// down the app").
import { type ReactNode, useContext, useEffect, useRef, useState } from "react";
import { readRenderPage } from "../chips/host";
import { useT } from "../i18n";
import { artifactGallery } from "./artifactSandbox";
import { InlinePreview } from "./InlinePreview";
import { CopyButton } from "./CopyButton";
import { ArtifactContext } from "./artifactPreview";
import { ChevronDown, Expand, PlayTriangle } from "./icons";
import "./cardFit.css";
import type { AcpmuxActivity } from "../model";
import { renderRunKey, RenderActionContext, type RenderActionPayload, useRenderFrame } from "./renderFrame";
import { RENDER_FRAME_MIN_HEIGHT, RenderPages, renderCall, type RenderCall } from "./renderCall";
import { renderFrameURL } from "./renderCardModel";
/// The tallest a card draws until the reader expands it.
const COLLAPSED_MAX_HEIGHT = 560;

/// Whether an element is within a screen of the viewport now (not latched, unlike useNearViewport):
/// false until the observer's first answer, true at once where there is no IntersectionObserver.
function useInView(element: Element | null): boolean {
  const [inView, setInView] = useState(() => typeof IntersectionObserver === "undefined");
  useEffect(() => {
    if (!element || typeof IntersectionObserver === "undefined") return;
    const observer = new IntersectionObserver(
      (entries) => {
        const entry = entries.at(-1);
        if (entry) setInView(entry.isIntersecting);
      },
      { rootMargin: "100% 0px" },
    );
    observer.observe(element);
    return () => observer.disconnect();
  }, [element]);
  return inView;
}

/// `card` is a render tool call's card key (renderCall.ts `renderPages`): Open hands it with the page.
export function RenderCard({ call, card, actions }: { call: RenderCall; card?: string; actions?: ReactNode }) {
  const t = useT();
  const endpoint = renderFrameURL();
  const open = useContext(ArtifactContext);
  const { sessionId, onAction } = useContext(RenderActionContext);
  const contentKey = call.path ? `path:${call.path}` : call.html;
  const runKey = renderRunKey(sessionId, contentKey);
  const [loadedHtml, setLoadedHtml] = useState<string | undefined>(() => (call.html ? call.html : undefined));
  const [loadAttempt, setLoadAttempt] = useState(0);
  const effectiveHtml = call.html || loadedHtml || "";
  const [cardElement, setCardElement] = useState<HTMLDivElement | null>(null);
  const inView = useInView(cardElement);
  // The page's last reported height, kept while its frame is dropped off screen.
  const [reportedHeight, setReportedHeight] = useState<number>();
  const height = reportedHeight ?? RENDER_FRAME_MIN_HEIGHT;
  const [expanded, setExpanded] = useState(false);
  const [running, setRunning] = useState(() => Boolean(endpoint));
  const [left, setLeft] = useState(false);
  useEffect(() => {
    setRunning(Boolean(endpoint));
    setLoadedHtml(call.html ? call.html : undefined);
    setReportedHeight(undefined);
    setLeft(false);
  }, [runKey, call.html, endpoint]);
  useEffect(() => {
    if (!endpoint || !running || !inView || effectiveHtml || !call.path) return;
    let cancelled = false;
    void readRenderPage(call.path)
      .then((html) => {
        if (cancelled) return;
        if (html) setLoadedHtml(html);
        else setRunning(false);
      })
      .catch(() => {
        if (!cancelled) setRunning(false);
      });
    return () => {
      cancelled = true;
    };
  }, [endpoint, running, inView, effectiveHtml, call.path, loadAttempt]);
  const openArtifact = () => {
    if (!open) return;
    if (effectiveHtml) {
      open({ kind: "html", lang: "html", code: effectiveHtml, ...(card && { render: card }) });
      return;
    }
    if (!endpoint || !call.path) return;
    void readRenderPage(call.path).then((html) => {
      if (!html) return;
      setLoadedHtml(html);
      open({ kind: "html", lang: "html", code: html, ...(card && { render: card }) });
    });
  };
  const run = () => {
    if (!endpoint) return;
    setLeft(false);
    setLoadAttempt((value) => value + 1);
    setRunning(true);
  };
  const title = call.title ?? t("render.untitled");
  const tall = height > COLLAPSED_MAX_HEIGHT;
  const active = !!endpoint && running && !left;
  // Only the gallery supports passive HTML outside the native pane. Other replays
  // keep the original card and escaped source without granting Run or reading files.
  if (!endpoint && call.html && artifactGallery())
    return <InlinePreview key={call.html} kind="html" code={call.html} lang="html" label={title} actions={actions} />;
  return (
    <div ref={setCardElement} className="acpmux-render-card cv-fit" data-running={active ? "true" : "false"}>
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
              className="cv-iconbtn cv-iconbtn--compact"
              aria-label={t("artifact.open")}
              title={t("artifact.open")}
              onClick={openArtifact}
            >
              <Expand />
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
        <div className="acpmux-render-card-well">
          {inView ? (
            <LiveRenderFrame
              endpoint={endpoint}
              html={effectiveHtml}
              title={title}
              onAction={onAction}
              maxHeight={expanded ? undefined : COLLAPSED_MAX_HEIGHT}
              lastHeight={reportedHeight}
              onHeight={setReportedHeight}
              onLeave={() => setLeft(true)}
            />
          ) : (
            <div
              className="acpmux-render-card-frame"
              aria-hidden="true"
              style={{ height: expanded ? height : Math.min(height, COLLAPSED_MAX_HEIGHT) }}
            />
          )}
        </div>
      )}
    </div>
  );
}

/// One mount of a page's frame: each mount sends the page once it asks (useRenderFrame), so a card
/// that comes back into view starts its page again in a fresh frame.
function LiveRenderFrame({
  endpoint,
  html,
  title,
  onAction,
  maxHeight,
  lastHeight,
  onHeight,
  onLeave,
}: {
  endpoint: string;
  html: string;
  title: string;
  onAction?: (payload: RenderActionPayload) => Promise<void>;
  maxHeight?: number;
  /// The height the page reported in an earlier mount: the frame holds it until this mount reports,
  /// so a card scrolled back into view does not shrink and grow under the reader.
  lastHeight?: number;
  onHeight(height: number): void;
  onLeave(): void;
}) {
  const { frame, height: measured, reported } = useRenderFrame(html, onAction ? { onAction } : undefined);
  const height = reported ? measured : (lastHeight ?? measured);
  const loads = useRef(0);
  useEffect(() => {
    if (reported) onHeight(measured);
  }, [reported, measured, onHeight]);
  return (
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
        if (loads.current > 2) onLeave();
      }}
      style={{ height: maxHeight === undefined ? height : Math.min(height, maxHeight) }}
    />
  );
}

/// A render tool call's card (renderCall.ts `renderPages`). A call that starts a card draws it with the
/// card's latest page (cx-ncc.94); an update that joined an earlier card draws nothing of its own. Each
/// page is its own card instance, so a new page mounts a fresh sandboxed frame immediately.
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
