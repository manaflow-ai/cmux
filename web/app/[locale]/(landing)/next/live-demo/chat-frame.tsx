import { useEffect, useRef } from "react";

/** The page cmux NEXT's agent pane is built into (scripts/next-live-chat/build.sh). */
const CHAT_PAGE = "/next/live/chat/index.html";

/**
 * The Claude mark an agent chat's tab draws (feat-cmux-next design/agent-icons/svg/claude.svg, the
 * press kit's Claude Spark, in its brand tone). Trademark of Anthropic.
 */
export function AgentMark() {
  return (
    <svg className="tab-ic" width="13" height="13" viewBox="0 0 94 94" fill="#d97757" aria-hidden="true">
      <path d="m18.77 62.44 18.41-10.32.3-.9-.3-.51h-.9l-3.1-.19-10.52-.28-9.1-.38-8.86-.47-2.23-.47L.4 46.16l.2-1.37 1.87-1.26 2.69.23 5.92.42 8.9.61 6.43.38 9.56.99h1.52l.2-.61-.5-.38-.41-.38-9.21-6.24-9.97-6.57-5.2-3.8-2.8-1.93-1.4-1.78-.62-3.94 2.53-2.82 3.44.23.86.24 3.5 2.67 7.43 5.78 9.72 7.13 1.41 1.18.57-.39.1-.27-.67-1.08-5.26-9.53-5.61-9.72-2.53-4.03-.66-2.4c-.26-1-.4-1.83-.4-2.86L24.88.72 26.5.2l3.9.52 1.61 1.4 2.43 5.54 3.9 8.69 6.07 11.83 1.77 3.52.96 3.24.35.98h.61v-.56l.5-6.67.92-8.16.9-10.52.31-2.96 1.47-3.56 2.93-1.93 2.28 1.08 1.87 2.68-.25 1.73-1.11 7.23-2.18 11.32-1.42 7.6h.81l.96-.99 3.85-5.07 6.43-8.07 2.83-3.2 3.34-3.51 2.12-1.7h4.05l2.93 4.42-1.31 4.55-4.15 5.26-3.44 4.46-4.93 6.6-3.06 5.32.27.44.74-.06 11.13-2.4 6.02-1.07 7.18-1.23 3.24 1.5.36 1.56-1.27 3.14-7.69 1.88-9 1.83-13.42 3.16-.14.12.17.26 6.05.54 2.58.14h6.32l11.8.9 3.08 2.01L94 56.5l-.3 1.92-4.76 2.4-6.37-1.51-14.93-3.57-5.11-1.27h-.7v.43l4.24 4.17 7.84 7.05 9.77 9.1.5 2.25-1.26 1.79-1.32-.19-8.6-6.48-3.34-2.9-7.48-6.34h-.51V64l1.72 2.54 9.16 13.75.45 4.23-.65 1.36-2.38.84-2.58-.47-5.42-7.55-5.51-8.45-4.45-7.6-.54.33-2.65 28.3-1.22 1.45-2.83 1.08-2.38-1.78-1.26-2.91 1.26-5.78 1.52-7.5 1.22-5.97 1.1-7.42.69-2.47-.06-.17-.54.1-5.6 7.66-8.5 11.5-6.73 7.18-1.61.66-2.79-1.46.26-2.58 1.56-2.3 9.31-11.83 5.62-7.37 3.62-4.23-.04-.6-.2-.03L16.5 72.63l-4.4.56-1.93-1.78.26-2.91.9-.94z" />
    </svg>
  );
}

/**
 * cmux NEXT's real agent pane in a frame. It loads as soon as it mounts (behind a New Tab that is
 * being typed into, `shown` false) and plays its one turn once it is shown and its page is ready.
 * The page tells this window `ready` and `done` (`{cmuxChatDemo}` messages, same origin only).
 */
export function ChatFrame({ shown }: { shown: boolean }) {
  const frame = useRef<HTMLIFrameElement>(null);
  const ready = useRef(false);
  const shownRef = useRef(shown);

  useEffect(() => {
    const play = () => frame.current?.contentWindow?.postMessage({ cmuxChatDemo: "play" }, location.origin);
    const onMessage = (event: MessageEvent) => {
      if (event.origin !== location.origin || event.source !== frame.current?.contentWindow) return;
      if ((event.data as { cmuxChatDemo?: string } | null)?.cmuxChatDemo !== "ready") return;
      ready.current = true;
      if (shownRef.current) play();
    };
    addEventListener("message", onMessage);
    return () => removeEventListener("message", onMessage);
  }, []);

  useEffect(() => {
    shownRef.current = shown;
    if (shown && ready.current)
      frame.current?.contentWindow?.postMessage({ cmuxChatDemo: "play" }, location.origin);
  }, [shown]);

  return (
    <iframe
      ref={frame}
      className={`chat-frame${shown ? " on" : ""}`}
      src={CHAT_PAGE}
      title="cmux agent chat"
      tabIndex={-1}
      aria-hidden="true"
    />
  );
}

/** Resolves when the chat's turn is done (its page says `done`), or after `ms` at the latest. */
export function chatDone(ms: number): { promise: Promise<void>; cancel: () => void } {
  let finish = () => {};
  const promise = new Promise<void>((resolve) => {
    const onMessage = (event: MessageEvent) => {
      if (event.origin !== location.origin) return;
      if ((event.data as { cmuxChatDemo?: string } | null)?.cmuxChatDemo === "done") finish();
    };
    const timer = setTimeout(() => finish(), ms);
    finish = () => {
      clearTimeout(timer);
      removeEventListener("message", onMessage);
      resolve();
    };
    addEventListener("message", onMessage);
  });
  return { promise, cancel: () => finish() };
}
