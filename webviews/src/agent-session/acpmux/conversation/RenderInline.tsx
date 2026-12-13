// A render tool call drawn in the reply itself (rows/RenderRow.tsx): no card, no header, no Run. The
// agent's HTML starts as soon as the row draws, in the offline artifact frame on its own site
// (`cmux-page://cmux.render/__artifact` beside a `cmux.agent` chat), sandboxed without same-origin and
// refused every network connection, so in Chromium the page runs in its own renderer: a busy loop in
// it cannot freeze the chat. The WebKit pane (`cmux-agent://pane`) has no out-of-process frames, so
// there a page keeps its card and waits for Run (RenderCard.tsx). The frame grows with its page up to
// `SOFT_MAX_HEIGHT`; a taller page folds there behind a fade with Expand (up to `INLINE_MAX_HEIGHT`)
// and Open preview, and a page that was ever taller than that opens in the side panel beside the
// chat (ArtifactPanel.tsx) instead of growing.
import { useContext, useRef, useState } from "react";
import { useT } from "../i18n";
import { ArtifactContext } from "./artifactPreview";
import { ChevronDown, Expand } from "./icons";
import type { AcpmuxActivity } from "../model";
import { RenderActionContext, useRenderFrame } from "./renderFrame";
import { RenderPages, renderCall, type RenderCall } from "./renderCall";
import { renderFrameURL } from "./renderCardModel";
import { RenderCard } from "./RenderCard";
import { SHARED_ARTIFACT_FRAME_URL } from "./artifactSandbox";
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
    maxHeight: INLINE_MAX_HEIGHT,
  });
  const [expanded, setExpanded] = useState(false);
  const [left, setLeft] = useState(false);
  // Sticky: a page that grows with its frame (100vh) reports a new height each time the frame grows,
  // so once it passes the cap it stays in the side panel instead of growing without end.
  const [panelOnly, setPanelOnly] = useState(false);
  if (!panelOnly && rawHeight > INLINE_MAX_HEIGHT) setPanelOnly(true);
  const loads = useRef(0);
  const title = call.title ?? t("render.untitled");
  const openPanel = open
    ? () => open({ kind: "html", lang: "html", code: call.html, ...(card && { render: card }) })
    : undefined;
  // With no side panel (Quick Chat), Expand stays: the page draws up to the cap.
  const canExpand = !panelOnly || !openPanel;
  const folds = height > SOFT_MAX_HEIGHT;
  const folded = folds && (!expanded || !canExpand);
  const drawn = folded ? SOFT_MAX_HEIGHT : Math.min(height, INLINE_MAX_HEIGHT);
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
        {folds && expanded && canExpand && (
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
          {canExpand && (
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

/// A render tool call's page (renderCall.ts `renderPages`). A page draws once, at the newest call that
/// showed it (`last`), with that call's version: an update (cx-ncc.94), such as an agent's retry after
/// its page was blocked, draws in the reply that sent it and starts again there, even with the same
/// HTML. The earlier calls draw nothing; their versions stay in the side panel. Only a `cmux.agent`
/// chat, whose frame runs out of process, runs the page inline at once; the WebKit pane draws the card
/// that waits for Run.
export function RenderInlineToolCall({ tool }: { tool: NonNullable<AcpmuxActivity["tool"]> }) {
  const pages = useContext(RenderPages);
  const { sessionId } = useContext(RenderActionContext);
  const page = pages?.get(tool.id);
  if (page && page.last !== tool.id) return null;
  const shown = page?.calls.at(-1) ?? renderCall(tool);
  if (!shown) return null;
  const key = `${sessionId ?? ""}:${shown.path ?? shown.html}`;
  return !shown.path && renderFrameURL() === SHARED_ARTIFACT_FRAME_URL ? (
    <RenderInline key={key} call={shown} card={page?.first} />
  ) : (
    <RenderCard key={key} call={shown} card={page?.first} />
  );
}
