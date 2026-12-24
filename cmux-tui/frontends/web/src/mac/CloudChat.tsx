import { useEffect, useLayoutEffect, useRef } from "react";
import type { ITheme } from "ghostty-web";
import { cloudTheme } from "./cloudTheme";
import type { MacSession } from "./session";
import { m, type MacText } from "./strings";

/** What a host message of the Mac's page can be (webviews/src/pages/shared/pageClient.ts). */
interface Envelope {
  t: string;
  id: number;
  op?: string;
  stream?: string;
  sub?: number;
  params?: Record<string, unknown>;
}
interface PageWindow extends Window {
  webkit?: unknown;
  cmuxTheme?: unknown;
  cmuxServesHighlightWorker?: boolean;
  __cmuxPageReceive?: (event: object) => void;
}
type HostFrame = HTMLIFrameElement & { cmuxFrame?: (page: PageWindow) => void };

export interface CloudChatActions {
  onTerminal(): void;
  onOptions(): void;
  onConnect(): void;
  onNote(text: string): void;
}
interface Props extends CloudChatActions {
  session: MacSession;
  surface: number;
  title: string;
  theme: ITheme | null;
}

const OP = "cmux.cloudStudio.";
// The bridge names these; a Cloud host's own words come through as they are.
const NOTES: Record<string, MacText> = {
  "@tooLong": "cloudTooLong",
  "@sendFailed": "cloudSendFailed",
  "@waiting": "cloudWaiting",
  "@noReceipt": "cloudNoReceipt",
  "@noCheck": "cloudNoCheck",
  "@answerFailed": "cloudAnswerFailed",
  "@badModel": "cloudBadModel",
};

/** An address inside the workspace: only the Mac app can show it. */
const inside = (url: URL) => /^(localhost|.*\.localhost|127\..*|\[::1\]|0\.0\.0\.0)$/.test(url.hostname);

/** A Cloud chat: the Mac app's own page (webviews/src/pages/cloud-studio) in a frame, with this
 * client as its host. The bridge holds its state (scripts/cloudChat.mjs). */
export function CloudChat({ session, surface, title, theme, ...actions }: Props) {
  const frame = useRef<HostFrame>(null);
  const host = useRef({ actions, theme });
  useLayoutEffect(() => {
    host.current = { actions, theme };
  });
  useEffect(() => {
    const page = frame.current?.contentWindow as PageWindow | null | undefined;
    if (page?.document) applyTheme(page, theme);
  }, [theme]);

  useEffect(() => {
    const node = frame.current;
    if (!node) return undefined;
    let page: PageWindow | null = null;
    let subs: { id: number; seq: number }[] = [];
    let state: Record<string, unknown> | null = null;
    const tell = (data: object) => {
      for (const sub of subs) page?.__cmuxPageReceive?.({ t: "ev", sub: sub.id, seq: (sub.seq += 1), data });
    };
    const perform = (op: string, params: Record<string, unknown> = {}) => {
      const { onTerminal, onOptions, onConnect, onNote } = host.current.actions;
      if (op === "openTerminal") onTerminal();
      else if (op === "openBrowser") onNote(m("cloudBrowser"));
      else if (op === "options") onOptions();
      else if (op === "reconnect") onConnect();
      else if (op === "openUrl") {
        const url = URL.parse(String(params.url));
        if (url && inside(url)) onNote(m("cloudBrowser"));
        else if (url && /^https?:$/.test(url.protocol)) window.open(url.href, "_blank", "noopener,noreferrer");
      } else if (op === "model") {
        const model = prompt(m("cloudModelAsk"), String(state?.model ?? ""));
        if (model !== null) session.post({ t: "studio-op", surface, op, params: { model } });
      } else session.post({ t: "studio-op", surface, op, params });
    };
    node.cmuxFrame = (opened) => {
      page = opened;
      subs = [];
      const postMessage = async ({ t, id, op, stream, sub, params }: Envelope) => {
        if (t === "sub" && stream === `${OP}state`) {
          const entry = { id, seq: 0 };
          subs.push(entry);
          // The answer names the subscription, so its first state goes after it.
          setTimeout(() => session.post({ t: "studio", surface }));
          return { t: "ok", id, value: { sub: id } };
        }
        if (t === "unsub") subs = subs.filter((entry) => entry.id !== sub);
        else if (t === "call" && op?.startsWith(OP)) {
          perform(op.slice(OP.length), params);
          return { t: "ok", id, value: null };
        } else if (t === "call" || t === "sub")
          return { t: "err", id, code: "cmux.protocol.unknown_op", message: op ?? stream ?? "" };
        return null;
      };
      // The bridge serves the page's code color worker, as the app does (highlightPool.ts).
      opened.cmuxServesHighlightWorker = true;
      opened.webkit = { messageHandlers: { cmuxPage: { postMessage } } };
      applyTheme(opened, host.current.theme);
    };
    node.src = "/cloud-page/cloud-studio/index.html";
    const stop = session.stream(
      surface,
      () => ({ t: "studio", surface }),
      (message) => {
        if (message.t !== "studio") return;
        const next = message.state as Record<string, unknown>;
        const note = NOTES[String(next.notice)];
        state = { session: `cloud-${surface}`, ...next, ...(note ? { notice: m(note) } : {}) };
        tell(state);
      },
    );
    return () => {
      stop();
      node.cmuxFrame = undefined;
    };
  }, [session, surface]);

  return <iframe ref={frame} className="cloud-chat" title={title} />;
}

/** The Mac's page reads its colors from these (CmuxNextDesign/Windows/WebTheme.swift). */
function applyTheme(page: PageWindow, theme: ITheme | null) {
  const payload = cloudTheme(theme);
  const root = page.document.documentElement;
  for (const [name, value] of Object.entries(payload.variables)) root.style.setProperty(name, value);
  root.style.colorScheme = payload.colorScheme;
  for (const [name, value] of Object.entries({
    "data-scrollers": "overlay",
    "data-status-indicators": "animated",
    "data-working-look": "breathe",
    "data-cmux-motion": matchMedia("(prefers-reduced-motion: reduce)").matches ? "reduced" : "full",
    "data-glass": "plain",
    "data-cmux-font-smoothing": "antialiased",
  }))
    root.setAttribute(name, value);
  page.cmuxTheme = { bootstrapped: true, current: payload, apply: () => undefined, backdrop: () => undefined };
  page.dispatchEvent(new CustomEvent("cmux-theme", { detail: payload }));
}
