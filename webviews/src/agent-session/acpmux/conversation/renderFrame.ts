// Shared native render-frame transport and the session-scoped Run permission cache.
import { createContext, useEffect, useLayoutEffect, useRef, useState } from "react";
import { renderFrameCSS } from "./renderBase";
import { RENDER_FRAME_MIN_HEIGHT } from "./renderCall";

/// The tallest a frame draws unless its caller passes `maxHeight` (RenderInline.tsx passes 6000).
const EXPANDED_MAX_HEIGHT = 4000;
const RENDER_FRAME_REPORTED_MIN_HEIGHT = 40;

export type RenderActionPayload =
  | { action: "run-command"; command: string; cwd?: string }
  | { action: "open-url"; url: string }
  | { action: "draft-reply"; text: string };

export type RenderActionContextValue = {
  /// The active chat's session id; used to scope Run permissions and verify provenance.
  sessionId?: string;
  /// Only defined in writable, local owner chats. Undefined in remote, shared, read-only,
  /// subagent, quick, or gallery views so actions are never enabled there.
  onAction?: (payload: RenderActionPayload) => Promise<void>;
};

export const RenderActionContext = createContext<RenderActionContextValue>({});

const MAX_RAN_RENDERS = 256;

/// Fast non-cryptographic dual-32-bit FNV-1a digest so `ranRenders` never retains raw megabyte HTML blobs.
function hashRenderHtml(html: string): string {
  let h1 = 0x811c9dc5;
  let h2 = 0x9e3779b1;
  for (let i = 0; i < html.length; i++) {
    const c = html.charCodeAt(i);
    h1 ^= c;
    h1 = Math.imul(h1, 0x01000193);
    h2 ^= c + (i & 0xff);
    h2 = Math.imul(h2, 0x85ebca6b);
  }
  return `${html.length}:${(h1 >>> 0).toString(16)}:${(h2 >>> 0).toString(16)}`;
}

/// Session-scoped Run cache key so switching chats never carries Run approval across sessions.
export function renderRunKey(sessionId: string | undefined, html: string): string {
  return `${sessionId ?? ""}\u0000${hashRenderHtml(html)}`;
}

/// The HTML the reader has run while this pane lives, keyed by `renderRunKey(sessionId, html)`.
export const ranRenders = new Set<string>();

/// Records a Run approval while keeping `ranRenders` bounded to `MAX_RAN_RENDERS` entries.
export function rememberRanRender(key: string): void {
  if (ranRenders.has(key)) {
    ranRenders.delete(key);
  } else if (ranRenders.size >= MAX_RAN_RENDERS) {
    const oldest = ranRenders.values().next().value;
    if (oldest !== undefined) ranRenders.delete(oldest);
  }
  ranRenders.add(key);
}

function isOpaqueOrigin(origin: string): boolean {
  // Real sandboxed iframes always post with opaque origin `"null"`. Synthetic jsdom MessageEvents
  // without an explicit origin default to `""`. Reject every non-opaque real origin.
  return origin === "null" || origin === "";
}

function isFrameVisibleInViewport(element: HTMLIFrameElement): boolean {
  if (typeof window === "undefined" || typeof element.getBoundingClientRect !== "function") return true;
  const rect = element.getBoundingClientRect();
  // jsdom returns an all-zero rect (0x0) for elements; allow only when layout isn't simulated.
  if (rect.width === 0 && rect.height === 0 && window.innerWidth === 0 && window.innerHeight === 0) return true;
  if (rect.width <= 0 || rect.height <= 0) return false;
  return rect.bottom > 0 && rect.right > 0 && rect.top < window.innerHeight && rect.left < window.innerWidth;
}

function parseRenderAction(data: Record<string, unknown>): RenderActionPayload | undefined {
  if (data.action === "run-command" && typeof data.command === "string" && data.command.trim().length > 0) {
    const cwd = typeof data.cwd === "string" && data.cwd.length > 0 ? data.cwd : undefined;
    return cwd
      ? { action: "run-command", command: data.command, cwd }
      : { action: "run-command", command: data.command };
  }
  if (data.action === "open-url" && typeof data.url === "string" && data.url.trim().length > 0) {
    return { action: "open-url", url: data.url };
  }
  if (data.action === "draft-reply" && typeof data.text === "string" && data.text.trim().length > 0) {
    return { action: "draft-reply", text: data.text.slice(0, 4000) };
  }
  return undefined;
}

function createActionToken(): string {
  const bytes = new Uint8Array(16);
  if (typeof crypto !== "undefined" && typeof crypto.getRandomValues === "function") {
    crypto.getRandomValues(bytes);
  } else {
    for (let i = 0; i < bytes.length; i++) bytes[i] = Math.floor(Math.random() * 256);
  }
  return Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");
}

const themeListeners = new Set<(css: string) => void>();
let themeObserver: MutationObserver | undefined;

function subscribeFrameTheme(listener: (css: string) => void) {
  themeListeners.add(listener);
  if (!themeObserver) {
    themeObserver = new window.MutationObserver(() => {
      const css = renderFrameCSS();
      for (const update of themeListeners) update(css);
    });
    themeObserver.observe(document.documentElement, { attributeFilter: ["style", "data-theme"] });
  }
  return () => {
    themeListeners.delete(listener);
    if (!themeListeners.size) {
      themeObserver?.disconnect();
      themeObserver = undefined;
    }
  };
}

/// Feeds `html` to a render frame once it asks for it (one-shot per mount), follows the height
/// the frame reports (frozen while an action confirmation is in flight), and forwards allowlisted
/// `cmux-render-action` messages only when `onAction` is explicitly provided by a local owner chat
/// and the message carries this mount's private capability `actionToken`.
export function useRenderFrame(
  html: string,
  options?: {
    onAction?: (payload: RenderActionPayload) => Promise<void>;
    /// Rules after the base stylesheet (RenderInline.tsx's seamless margins).
    extraCss?: string;
    /// The tallest the frame draws (default `EXPANDED_MAX_HEIGHT`).
    maxHeight?: number;
  },
) {
  const frame = useRef<HTMLIFrameElement>(null);
  const [reportedHeight, setHeight] = useState<number>();
  const onAction = options?.onAction;
  const onActionRef = useRef(onAction);
  useLayoutEffect(() => {
    onActionRef.current = onAction;
  }, [onAction]);
  const extraCss = options?.extraCss;
  const maxHeight = options?.maxHeight ?? EXPANDED_MAX_HEIGHT;
  const actionsEnabled = Boolean(options?.onAction);
  const actionPending = useRef(false);

  useEffect(() => {
    let unsubscribeTheme: (() => void) | undefined;
    const actionToken = actionsEnabled ? createActionToken() : undefined;
    const onMessage = (event: MessageEvent) => {
      const element = frame.current;
      const target = element?.contentWindow;
      if (!element || !target || event.source !== target) return;
      if (!isOpaqueOrigin(event.origin)) return;
      const data: unknown = event.data;
      if (!data || typeof data !== "object") return;
      const message = data as Record<string, unknown>;
      if (message.type === "cmux-render-ready") {
        if (unsubscribeTheme) return;
        let currentCss = renderFrameCSS();
        unsubscribeTheme = subscribeFrameTheme((css) => {
          if (css === currentCss || frame.current?.contentWindow !== target) return;
          currentCss = css;
          target.postMessage({ type: "cmux-render-theme", css: css + (extraCss ?? "") }, "*");
        });
        target.postMessage(
          {
            type: "cmux-render",
            html,
            css: currentCss + (extraCss ?? ""),
            actionsEnabled,
            ...(actionToken ? { actionToken } : {}),
          },
          "*",
        );
      } else if (
        message.type === "cmux-render-size" &&
        typeof message.height === "number" &&
        Number.isFinite(message.height)
      ) {
        if (actionPending.current) return;
        const measured = Math.max(RENDER_FRAME_REPORTED_MIN_HEIGHT, Math.ceil(message.height));
        setHeight(Math.min(maxHeight, measured));
      } else if (message.type === "cmux-render-action") {
        const handler = onActionRef.current;
        if (!handler || !actionToken || message.token !== actionToken || actionPending.current) return;
        if (!isFrameVisibleInViewport(element)) return;
        const payload = parseRenderAction(message);
        if (!payload) return;
        actionPending.current = true;
        void Promise.resolve(handler(payload))
          .catch(() => undefined)
          .finally(() => {
            actionPending.current = false;
          });
      }
    };
    addEventListener("message", onMessage);
    return () => {
      unsubscribeTheme?.();
      removeEventListener("message", onMessage);
    };
  }, [html, actionsEnabled, extraCss, maxHeight]);
  return {
    frame,
    height: reportedHeight ?? RENDER_FRAME_MIN_HEIGHT,
    reported: reportedHeight !== undefined,
  };
}
