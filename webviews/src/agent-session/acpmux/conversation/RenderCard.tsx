// A render card for a reply's ```cmux-render fence and the gallery (renderCall.ts): the agent's HTML,
// live, in the isolated offline artifact frame (`cmux-agent://render/artifact` or
// `cmux-page://cmux.render/__artifact`), and a render tool call's card in the WebKit pane. A `cmux.agent`
// chat draws a render tool call inline instead (RenderInline.tsx).
// The frame is an origin of its own, sandboxed without same-origin, so the HTML cannot reach the
// pane, its bridge or acpmux; its policy allows no network connection. The frame asks for the HTML
// once it loads and reports its height; the card grows to it, up to a cap a reader can lift.
// Nothing runs until the reader presses Run: a fence is text the reader may only want to read. Open hands the page to the side panel beside the chat
// (ArtifactPanel.tsx), with its source a tab away.
import { type ReactNode, type Ref, useContext, useEffect, useRef, useState } from "react";
import { readRenderPage } from "../chips/host";
import { useT } from "../i18n";
import { artifactGallery } from "./artifactSandbox";
import { InlinePreview } from "./InlinePreview";
import { CopyButton } from "./CopyButton";
import { ArtifactContext } from "./artifactPreview";
import { ChevronDown, Expand, PlayTriangle } from "./icons";
import "./cardFit.css";
import { ranRenders, rememberRanRender, renderRunKey, RenderActionContext, useRenderFrame } from "./renderFrame";
import type { RenderCall } from "./renderCall";
import { renderFrameURL } from "./renderCardModel";
/// The tallest a card draws until the reader expands it.
const COLLAPSED_MAX_HEIGHT = 560;

export function RenderPageFrame({
  frame,
  endpoint,
  title,
  height,
  onLeave,
}: {
  frame: Ref<HTMLIFrameElement>;
  endpoint: string;
  title: string;
  height: number;
  onLeave(): void;
}) {
  const loads = useRef(0);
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
        loads.current += 1;
        if (loads.current > 2) onLeave();
      }}
      style={{ height }}
    />
  );
}

/// `card` is a render tool call's card key (renderCall.ts `renderPages`): Open hands it with the page.
type RenderCardProps = { call: RenderCall; card?: string; actions?: ReactNode };

/// Render calls normally use the native isolated frame. Replayed chats and gallery snapshots can
/// lack that endpoint, but the transcript must still retain the emitted card and its source.
export function RenderCard(props: RenderCardProps) {
  const t = useT();
  const endpoint = renderFrameURL();
  if (endpoint) return <NativeRenderCard {...props} endpoint={endpoint} />;

  const { call, actions } = props;
  const title = call.title ?? t("render.untitled");
  const source = call.html || call.path || "";
  if (call.html && artifactGallery())
    return <InlinePreview key={call.html} kind="html" code={call.html} lang="html" label={title} actions={actions} />;
  return (
    <div className="acpmux-render-card cv-fit" data-running="false">
      <div className="acpmux-render-card-head cv-fit-row">
        <span className="acpmux-render-card-title cv-fit-text">{title}</span>
        <span className="cv-fit-actions">
          <CopyButton text={source} label={t("code.copy")} />
          {actions}
        </span>
      </div>
      <div className="cv-codeblock__body">
        <pre className="cv-code-plain selectable">{source}</pre>
      </div>
    </div>
  );
}

function NativeRenderCard({ call, card, actions, endpoint }: RenderCardProps & { endpoint: string }) {
  const t = useT();
  const open = useContext(ArtifactContext);
  const { sessionId, onAction } = useContext(RenderActionContext);
  const runKey = call.path ? undefined : renderRunKey(sessionId, call.html);
  const [loadedHtml, setLoadedHtml] = useState<string | undefined>(() => (call.html ? call.html : undefined));
  const effectiveHtml = call.html || loadedHtml || "";
  const { frame, height } = useRenderFrame(effectiveHtml, onAction ? { onAction } : undefined);
  const [expanded, setExpanded] = useState(false);
  const [running, setRunning] = useState(() => runKey !== undefined && ranRenders.has(runKey));
  const [left, setLeft] = useState(false);
  useEffect(() => {
    setRunning(runKey !== undefined && ranRenders.has(runKey));
    setLoadedHtml(call.html ? call.html : undefined);
    setLeft(false);
  }, [runKey, call.html, call.path]);
  useEffect(() => {
    if (!running || effectiveHtml || !call.path) return;
    let cancelled = false;
    void readRenderPage(call.path).then((html) => {
      if (!cancelled && html) setLoadedHtml(html);
    });
    return () => {
      cancelled = true;
    };
  }, [running, effectiveHtml, call.path]);
  const openArtifact = () => {
    if (!open) return;
    if (effectiveHtml) {
      open({ kind: "html", lang: "html", code: effectiveHtml, ...(card && { render: card }) });
      return;
    }
    if (!call.path) return;
    void readRenderPage(call.path).then((html) => {
      if (!html) return;
      setLoadedHtml(html);
      open({ kind: "html", lang: "html", code: html, ...(card && { render: card }) });
    });
  };
  const run = () => {
    if (runKey !== undefined) rememberRanRender(runKey);
    setLeft(false);
    setRunning(true);
  };
  const title = call.title ?? t("render.untitled");
  const tall = height > COLLAPSED_MAX_HEIGHT;
  const active = running && !left;
  return (
    <div className="acpmux-render-card cv-fit" data-running={active ? "true" : "false"}>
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
          {!running && (
            <button
              type="button"
              className="acpmux-review-changes acpmux-render-card-run"
              title={t("render.run")}
              aria-label={t("render.run")}
              onClick={run}
            >
              <PlayTriangle size={12} />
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
          {open && (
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
      {active && effectiveHtml && (
        <div className="acpmux-render-card-well">
          <RenderPageFrame
            frame={frame}
            endpoint={endpoint}
            title={title}
            height={expanded ? height : Math.min(height, COLLAPSED_MAX_HEIGHT)}
            onLeave={() => setLeft(true)}
          />
        </div>
      )}
    </div>
  );
}
