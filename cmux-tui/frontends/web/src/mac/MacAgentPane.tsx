import { useEffect, useLayoutEffect, useRef, useState, useSyncExternalStore } from "react";
import type { ChatFrame } from "./chatFrame";
import { Icon } from "./icons";
import { MacChat } from "./MacChat";
import type { MacSession, MacTab } from "./session";
import { m } from "./strings";

const SIMPLE = "cmux.web.simpleChat";
export function simpleChat(): boolean {
  return localStorage.getItem(SIMPLE) === "1";
}
export function setSimpleChat(on: boolean) {
  if (on) localStorage.setItem(SIMPLE, "1");
  else localStorage.removeItem(SIMPLE);
}

/** A chat tab that holds no chat yet: its first message starts one and binds it to the tab. */
function NewChat({ session, frame, surface }: { session: MacSession; frame: ChatFrame; surface: number }) {
  const [draft, setDraft] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const started = useRef<string | null>(null);
  const start = async () => {
    const text = draft.trim();
    if (!text || busy) return;
    setBusy(true);
    setError(null);
    try {
      // A retry goes on with the chat the first try made, never a second one.
      started.current ??= await frame.start();
      const chat = started.current;
      await session.command("bind-chat", { surface, session: chat });
      await frame.send(text, chat);
    } catch (failure) {
      setError(failure instanceof Error ? failure.message : String(failure));
      setBusy(false);
    }
  };
  return (
    <form
      className="new-chat"
      onSubmit={(event) => {
        event.preventDefault();
        void start();
      }}
    >
      <h1>{m("newChatAsk")}</h1>
      <div className="composer">
        <textarea
          rows={2}
          value={draft}
          disabled={busy}
          placeholder={m("message")}
          aria-label={m("message")}
          onChange={(event) => setDraft(event.target.value)}
          onKeyDown={(event) => {
            const phone = matchMedia("(pointer: coarse)").matches;
            if (event.key !== "Enter" || event.shiftKey || phone || event.nativeEvent.isComposing) return;
            event.preventDefault();
            void start();
          }}
        />
        <button type="submit" aria-label={m("send")} disabled={busy || !draft.trim()}>
          <span className="send-mark">
            <Icon name="back" size={16} />
          </span>
        </button>
      </div>
      {busy && <p className="chat-note">{m("startingChat")}</p>}
      {error && (
        <p className="chat-note" role="alert">
          {error}
        </p>
      )}
    </form>
  );
}

interface Props {
  session: MacSession;
  frame: ChatFrame;
  tab: MacTab;
  focused: boolean;
}

/** A chat tab: the Mac's own agent pane in the focused pane, the simple view in any other. */
export function MacAgentPane({ session, frame, tab, focused }: Props) {
  const { paneToken } = useSyncExternalStore(session.subscribe, session.snapshot);
  const phase = useSyncExternalStore(frame.subscribe, frame.current);
  const slot = useRef<HTMLDivElement>(null);
  const chat = tab.session ?? null;
  const real = focused && paneToken !== null && !simpleChat();
  const start = real && !chat && phase === "ready";
  const covers = real && !start;

  useEffect(() => {
    if (real) session.askPane();
  }, [session, real]);
  useLayoutEffect(() => {
    const node = slot.current;
    if (!covers || !paneToken || !node) return;
    frame.show(node, chat, paneToken, tab.title || m("chat"));
    return () => frame.hide(node);
  }, [frame, covers, chat, paneToken, tab.surface, tab.title]);
  // A pane can move without changing size.
  useLayoutEffect(frame.place);

  if (start) return <NewChat key={tab.surface} session={session} frame={frame} surface={tab.surface} />;
  if (covers)
    return (
      <div className="chat-slot" ref={slot}>
        {!paneToken && <p className="note">{m("connecting")}</p>}
      </div>
    );
  if (chat) return <MacChat key={tab.surface} session={session} surface={tab.surface} />;
  return <p className="note">{m(real || !focused ? "newChat" : "noPane")}</p>;
}
