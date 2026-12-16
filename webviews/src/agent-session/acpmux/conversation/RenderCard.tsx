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
import { ChevronDown, Expand, PlayTriangle } from "./icons";
import "./cardFit.css";
import type { AcpmuxActivity } from "../model";
import {
  ranRenders,
  rememberRanRender,
  renderRunKey,
  RenderActionContext,
  useRenderFrame,
  type RenderActionPayload,
} from "./renderFrame";
import { RenderPages, renderCall, type RenderCall, type RenderPane } from "./renderCall";
import { renderFrameURL } from "./renderCardModel";
/// The tallest a card draws until the reader expands it.
const COLLAPSED_MAX_HEIGHT = 560;

function paneContentKey(call: RenderCall): string {
  if (call.pair) {
    return `pair:${call.pair[0].path ?? call.pair[0].html}\0${call.pair[1].path ?? call.pair[1].html}`;
  }
  return call.path ? `path:${call.path}` : call.html;
}

function RenderPaneWell({
  pane,
  title,
  endpoint,
  running,
  expanded,
  onAction,
  onHeight,
}: {
  pane: RenderPane;
  title: string;
  endpoint: string;
  running: boolean;
  expanded: boolean;
  onAction?: (payload: RenderActionPayload) => Promise<void>;
  onHeight(height: number): void;
}) {
  const [loadedHtml, setLoadedHtml] = useState<string | undefined>(() => (pane.html ? pane.html : undefined));
  const [left, setLeft] = useState(false);
  const loads = useRef(0);
  const effectiveHtml = pane.html || loadedHtml || "";
  const { frame, height } = useRenderFrame(effectiveHtml, onAction ? { onAction } : undefined);
  useEffect(() => {
    setLoadedHtml(pane.html ? pane.html : undefined);
    setLeft(false);
    loads.current = 0;
  }, [pane.html, pane.path]);
  useEffect(() => {
    if (!running || effectiveHtml || !pane.path) return;
    let cancelled = false;
    void readRenderPage(pane.path).then((html) => {
      if (!cancelled && html) setLoadedHtml(html);
    });
    return () => {
      cancelled = true;
    };
  }, [running, effectiveHtml, pane.path]);
  useEffect(() => {
    onHeight(height);
  }, [height, onHeight]);
  if (!running || left || !effectiveHtml) return null;
  return (
    <div className="acpmux-render-card-well">
      {pane.label ? <div className="acpmux-render-card-pane-label">{pane.label}</div> : null}
      <iframe
        ref={frame}
        className="acpmux-render-card-frame"
        src={endpoint}
        title={pane.label ? `${title} — ${pane.label}` : title}
        sandbox="allow-scripts"
        allow=""
        referrerPolicy="no-referrer"
        onLoad={() => {
          loads.current += 1;
          if (loads.current > 2) setLeft(true);
        }}
        style={{ height: expanded ? height : Math.min(height, COLLAPSED_MAX_HEIGHT) }}
      />
    </div>
  );
}

/// `card` is a render tool call's card key (renderCall.ts `renderPages`): Open hands it with the page.
export function RenderCard({ call, card, actions }: { call: RenderCall; card?: string; actions?: ReactNode }) {
  const t = useT();
  const endpoint = renderFrameURL();
  const open = useContext(ArtifactContext);
  const { sessionId, onAction } = useContext(RenderActionContext);
  const contentKey = paneContentKey(call);
  const runKey = renderRunKey(sessionId, contentKey);
  const [loadedHtml, setLoadedHtml] = useState<string | undefined>(() => (call.html ? call.html : undefined));
  const effectiveHtml = call.html || loadedHtml || "";
  const { frame, height: singleHeight } = useRenderFrame(
    call.pair ? "" : effectiveHtml,
    onAction ? { onAction } : undefined,
  );
  const [pairHeights, setPairHeights] = useState<[number, number]>([0, 0]);
  const [expanded, setExpanded] = useState(false);
  const [running, setRunning] = useState(() => ranRenders.has(runKey));
  const [left, setLeft] = useState(false);
  const loads = useRef(0);
  useEffect(() => {
    setRunning(ranRenders.has(runKey));
    setLoadedHtml(call.html ? call.html : undefined);
    setLeft(false);
    loads.current = 0;
  }, [runKey, call.html]);
  useEffect(() => {
    if (call.pair || !endpoint || !running || effectiveHtml || !call.path) return;
    let cancelled = false;
    void readRenderPage(call.path).then((html) => {
      if (!cancelled && html) setLoadedHtml(html);
    });
    return () => {
      cancelled = true;
    };
  }, [call.pair, endpoint, running, effectiveHtml, call.path]);
  const openArtifact = () => {
    if (!open) return;
    const primary = call.pair ? call.pair[1] : { html: effectiveHtml, path: call.path };
    if (primary.html) {
      open({ kind: "html", lang: "html", code: primary.html, ...(card && { render: card }) });
      return;
    }
    if (!endpoint || !primary.path) return;
    void readRenderPage(primary.path).then((html) => {
      if (!html) return;
      if (!call.pair) setLoadedHtml(html);
      open({ kind: "html", lang: "html", code: html, ...(card && { render: card }) });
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
  const height = call.pair ? Math.max(pairHeights[0], pairHeights[1]) : singleHeight;
  const tall = height > COLLAPSED_MAX_HEIGHT;
  const active = !!endpoint && running && !left;
  // Only the gallery supports passive HTML outside the native pane. Other replays
  // keep the original card and escaped source without granting Run or reading files.
  if (!endpoint && call.html && artifactGallery())
    return <InlinePreview key={call.html} kind="html" code={call.html} lang="html" label={title} actions={actions} />;
  // A paired page in the gallery draws as two passive previews side by side, as a single one does above,
  // so `gallery:card` and the gallery's looks show the pair instead of a Run that cannot start.
  if (!endpoint && call.pair && call.pair.every((pane) => pane.html) && artifactGallery())
    return (
      <div className="acpmux-render-card-pair">
        {call.pair.map((pane, index) => (
          <InlinePreview
            key={`${index}:${pane.html}`}
            kind="html"
            code={pane.html}
            lang="html"
            label={pane.label ?? title}
            actions={index === 1 ? actions : undefined}
          />
        ))}
      </div>
    );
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
          <pre className="cv-code-plain selectable">
            {call.html || call.path || call.pair?.map((pane) => pane.path ?? pane.html).join("\n\n")}
          </pre>
        </div>
      )}
      {active && endpoint && call.pair ? (
        <div className="acpmux-render-card-pair">
          {call.pair.map((pane, index) => (
            <RenderPaneWell
              key={`${index}:${pane.path ?? pane.html.length}`}
              pane={pane}
              title={title}
              endpoint={endpoint}
              running={active}
              expanded={expanded}
              onAction={onAction}
              onHeight={(next) =>
                setPairHeights((prev) =>
                  prev[index] === next ? prev : index === 0 ? [next, prev[1]] : [prev[0], next],
                )
              }
            />
          ))}
        </div>
      ) : active && endpoint && effectiveHtml ? (
        <div className="acpmux-render-card-well">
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
            style={{ height: expanded ? height : Math.min(height, COLLAPSED_MAX_HEIGHT) }}
          />
        </div>
      ) : null}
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
    <RenderCard key={`${sessionId ?? ""}:${paneContentKey(shown)}`} call={shown} card={page?.first} />
  ) : null;
}
