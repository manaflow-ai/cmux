import { useContext, useMemo, useState } from "react";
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
import { RenderCard, RenderPageFrame } from "./RenderCard";
import { nativePassiveHtml, passiveDocument } from "./previewDocument";
import { SHARED_ARTIFACT_FRAME_URL } from "./artifactSandbox";
import "./outputScrollBox.css";
import "./renderInline.css";

const INLINE_MAX_HEIGHT = 6000;
const INLINE_CSS = ":where(body){margin:2px 0 4px}";

function RenderInline({ call, card, preview }: { call: RenderCall; card?: string; preview: string }) {
  const t = useT();
  const open = useContext(ArtifactContext);
  const { onAction } = useContext(RenderActionContext);
  const endpoint = renderFrameURL();
  const { frame, height } = useRenderFrame(preview, {
    ...(onAction ? { onAction } : {}),
    extraCss: INLINE_CSS,
    maxHeight: INLINE_MAX_HEIGHT,
  });
  const viewport = useMoreBelow<HTMLElement>(height, true);
  const [left, setLeft] = useState(false);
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
        <section ref={viewport} className="cv-scroll-box" aria-label={title}>
          <RenderPageFrame
            frame={frame}
            endpoint={endpoint}
            title={title}
            height={height}
            onLeave={() => setLeft(true)}
          />
        </section>
      )}
    </div>
  );
}

/// A render tool call's page (renderCall.ts `renderPages`). A page draws once, at the newest call that
/// showed it (`last`), with that call's version: an update (cx-ncc.94), such as an agent's retry after
/// its page was blocked, draws in the reply that sent it and starts again there, even with the same
/// HTML. The earlier calls draw nothing; their versions stay in the side panel.
export function RenderInlineToolCall({ tool }: { tool: NonNullable<AcpmuxActivity["tool"]> }) {
  const pages = useContext(RenderPages);
  const { sessionId } = useContext(RenderActionContext);
  const page = pages?.get(tool.id);
  const shown = page && page.last !== tool.id ? undefined : (page?.calls.at(-1) ?? renderCall(tool));
  const html = shown?.path ? undefined : shown?.html;
  const preview = useMemo(() => {
    if (!html || renderFrameURL() !== SHARED_ARTIFACT_FRAME_URL) return undefined;
    const inert = passiveDocument(html);
    return inert === undefined ? undefined : nativePassiveHtml(inert);
  }, [html]);
  if (!shown) return null;
  const key = `${sessionId ?? ""}:${shown.path ?? shown.html}`;
  return preview !== undefined ? (
    <RenderInline key={key} call={shown} card={page?.first} preview={preview} />
  ) : (
    <RenderCard key={key} call={shown} card={page?.first} />
  );
}
