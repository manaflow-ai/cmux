// A render tool call drawn in the reply itself (rows/RenderRow.tsx): no card, no header, no Run. The
// agent's HTML starts as soon as the row draws, in the offline artifact frame
// (`cmux-page://cmux.render/__artifact` beside a `cmux.agent` chat, `cmux-agent://render/artifact` in
// the WebKit pane). That frame is a site of its own, sandboxed without same-origin and refused every
// network connection, so in Chromium the page runs in its own renderer: a busy loop in it cannot
// freeze the chat. The frame grows with its page up to `SOFT_MAX_HEIGHT`; a taller page folds there
// behind a fade with Expand (up to `INLINE_MAX_HEIGHT`) and Open preview, and a page taller than
// that opens in the side panel beside the chat (ArtifactPanel.tsx) instead of growing.
import { useContext, useEffect, useRef, useState } from "react";
import { useT } from "../i18n";
import { ArtifactContext } from "./artifactPreview";
import { ChevronDown, Expand } from "./icons";
import type { AcpmuxActivity } from "../model";
import { RenderActionContext, useRenderFrame } from "./renderFrame";
import { RenderPages, renderCall, type RenderCall } from "./renderCall";
import { renderFrameURL } from "./renderCardModel";
import "./renderInline.css";

/// The tallest a page draws before it folds behind the fade.
const SOFT_MAX_HEIGHT = 2400;
/// The tallest a page draws in the reply at all; a taller one goes to the side panel.
const INLINE_MAX_HEIGHT = 6000;

/// Seamless spacing inside the frame: the reply's own margins, no card inset.
const INLINE_CSS = ":where(body){margin:2px 0 4px}";

function RenderInline({ call, card }: { call: RenderCall; card?: string }) {
  const t = useT();
  const open = useContext(ArtifactContext);
  const { onAction } = useContext(RenderActionContext);
  const endpoint = renderFrameURL();
  const { frame, height, rawHeight } = useRenderFrame(call.html, {
    ...(onAction ? { onAction } : {}),
    extraCss: INLINE_CSS,
  });
  const [expanded, setExpanded] = useState(false);
  const [left, setLeft] = useState(false);
  const loads = useRef(0);
  useEffect(() => {
    setLeft(false);
    setExpanded(false);
    loads.current = 0;
  }, [call.html]);
  const title = call.title ?? t("render.untitled");
  const panelOnly = rawHeight > INLINE_MAX_HEIGHT;
  const folds = height > SOFT_MAX_HEIGHT;
  const folded = folds && (!expanded || panelOnly);
  const drawn = folded ? SOFT_MAX_HEIGHT : Math.min(height, INLINE_MAX_HEIGHT);
  const openPanel = open
    ? () => open({ kind: "html", lang: "html", code: call.html, ...(card && { render: card }) })
    : undefined;
  const openButton = openPanel && (
    <button
      type="button"
      className="cv-iconbtn cv-iconbtn--compact"
      aria-label={t("artifact.open")}
      title={t("artifact.open")}
      onClick={openPanel}
    >
      <Expand />
    </button>
  );
  return (
    <div className="acpmux-render-inline" data-folded={folded ? "true" : "false"}>
      <div className="acpmux-render-inline-tools">
        {folds && expanded && !panelOnly && (
          <button
            type="button"
            className="cv-iconbtn cv-iconbtn--compact"
            aria-expanded="true"
            aria-label={t("render.collapse")}
            title={t("render.collapse")}
            onClick={() => setExpanded(false)}
          >
            <ChevronDown size={12} />
          </button>
        )}
        {openButton}
      </div>
      {!left && endpoint && (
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
            // after that is a navigation the frame's policy should have refused: unmount it.
            loads.current += 1;
            if (loads.current > 2) setLeft(true);
          }}
          style={{ height: drawn }}
        />
      )}
      {folded && !left && endpoint && (
        <div className="acpmux-render-inline-fade">
          {!panelOnly && (
            <button type="button" className="acpmux-render-inline-more" onClick={() => setExpanded(true)}>
              {t("render.expand")}
            </button>
          )}
          {openPanel && (
            <button type="button" className="acpmux-render-inline-more" onClick={openPanel}>
              {t("artifact.open")}
            </button>
          )}
        </div>
      )}
    </div>
  );
}

/// A render tool call's inline page (renderCall.ts `renderPages`). A page draws once, at the newest
/// call that showed it (`last`), with that call's version: an update (cx-ncc.94), such as an agent's
/// retry after its page was blocked, draws in the reply that sent it and starts again there, even
/// with the same HTML. The earlier calls draw nothing; their versions stay in the side panel.
export function RenderInlineToolCall({ tool }: { tool: NonNullable<AcpmuxActivity["tool"]> }) {
  const pages = useContext(RenderPages);
  const { sessionId } = useContext(RenderActionContext);
  const page = pages?.get(tool.id);
  if (page && page.last !== tool.id) return null;
  const shown = page?.calls.at(-1) ?? renderCall(tool);
  return shown ? <RenderInline key={`${sessionId ?? ""}:${shown.html}`} call={shown} card={page?.first} /> : null;
}
