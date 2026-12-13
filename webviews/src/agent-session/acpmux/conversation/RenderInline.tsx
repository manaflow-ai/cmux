// A render tool call drawn in the reply itself (rows/RenderRow.tsx): no card, no header, no Run. The
// agent's HTML starts as soon as the row draws, in the offline artifact frame on its own site
// (`cmux-page://cmux.render/__artifact` beside a `cmux.agent` chat), sandboxed without same-origin and
// refused every network connection, so in Chromium the page runs in its own renderer: a busy loop in
// it cannot freeze the chat. The WebKit pane (`cmux-agent://pane`) has no out-of-process frames, so
// there a page keeps its card and waits for Run (RenderCard.tsx).
import { useContext, useRef, useState } from "react";
import { Button } from "../../../ui/Button";
import { Tooltip } from "../../../ui/Tooltip";
import { useT } from "../i18n";
import { ArtifactContext } from "./artifactPreview";
import { Expand } from "./icons";
import { useMoreBelow } from "./moreBelow";
import type { AcpmuxActivity } from "../model";
import { RenderActionContext, useRenderFrame } from "./renderFrame";
import { RenderPages, renderCall, type RenderCall } from "./renderCall";
import { renderFrameURL } from "./renderCardModel";
import { RenderCard } from "./RenderCard";
import { SHARED_ARTIFACT_FRAME_URL } from "./artifactSandbox";
import "./outputScrollBox.css";
import "./renderInline.css";

const INLINE_MAX_HEIGHT = 6000;
const INLINE_CSS = ":where(body){margin:2px 0 4px}";

function RenderInline({ call, card }: { call: RenderCall; card?: string }) {
  const t = useT();
  const open = useContext(ArtifactContext);
  const { onAction } = useContext(RenderActionContext);
  const endpoint = renderFrameURL();
  const { frame, height } = useRenderFrame(call.html, {
    ...(onAction ? { onAction } : {}),
    extraCss: INLINE_CSS,
    maxHeight: INLINE_MAX_HEIGHT,
  });
  const viewport = useMoreBelow<HTMLDivElement>(height);
  const [left, setLeft] = useState(false);
  const loads = useRef(0);
  const title = call.title ?? t("render.untitled");
  return (
    <div className="acpmux-render-inline">
      {open && (
        <div className="acpmux-render-inline-tools">
          <Tooltip label={t("artifact.open")}>
            <Button
              bare
              className="cv-iconbtn cv-iconbtn--compact"
              aria-label={t("artifact.open")}
              onClick={() => open({ kind: "html", lang: "html", code: call.html, ...(card && { render: card }) })}
            >
              <Expand />
            </Button>
          </Tooltip>
        </div>
      )}
      {!left && endpoint && (
        <div ref={viewport} className="cv-scroll-box" tabIndex={0} role="region" aria-label={title}>
          <iframe
            ref={frame}
            className="acpmux-render-card-frame"
            src={endpoint}
            aria-label={title}
            sandbox="allow-scripts"
            allow=""
            referrerPolicy="no-referrer"
            onLoad={() => {
              loads.current += 1;
              if (loads.current > 2) setLeft(true);
            }}
            style={{ height }}
          />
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
