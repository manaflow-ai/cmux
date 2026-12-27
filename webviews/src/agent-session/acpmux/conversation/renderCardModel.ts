import { ARTIFACT_FRAME_URL, SHARED_ARTIFACT_FRAME_URL } from "./artifactSandbox";

/// Legacy constant kept for tests; live render cards use the offline sandboxed endpoint
/// (`renderFrameURL()`) so generated HTML with interactive action buttons never loads remote CDNs.
export const RENDER_FRAME_URL = ARTIFACT_FRAME_URL;

/// The offline sandboxed render endpoint for the current agent pane origin (WebKit or Chromium).
/// Never returns an endpoint on `cmux.artifacts` or non-agent origins.
let cachedRenderHref: string | undefined;
let cachedRenderEndpoint: string | undefined;

export function renderFrameURL(): string | undefined {
  if (typeof location === "undefined") return undefined;
  const href = location.href;
  if (href === cachedRenderHref) return cachedRenderEndpoint;
  let endpoint: string | undefined;
  try {
    const page = new URL(href);
    if (!page.username && !page.password && !page.port) {
      const host = page.hostname.toLowerCase();
      if (page.protocol === "cmux-agent:" && host === "pane") endpoint = ARTIFACT_FRAME_URL;
      else if (page.protocol === "cmux-page:" && host === "cmux.agent") endpoint = SHARED_ARTIFACT_FRAME_URL;
    }
  } catch {
    endpoint = undefined;
  }
  cachedRenderHref = href;
  cachedRenderEndpoint = endpoint;
  return endpoint;
}

/// Whether this agent pane can frame render cards on its native offline endpoint.
export const canRender = () => renderFrameURL() !== undefined;
export {
  ranRenders,
  rememberRanRender,
  renderRunKey,
  RenderActionContext,
  useRenderFrame,
  type RenderActionPayload,
} from "./renderFrame";
