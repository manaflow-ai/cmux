import { useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { foldChat, mergeRecords, type ChatRecord } from "./chatLog";
import { Icon } from "./icons";
import { Markdown } from "./Markdown";
import type { MacSession } from "./session";
import { m } from "./strings";

interface Ask {
  id: string;
  title: string;
  options: { optionId: string; name: string }[];
}

/** A permission request in either form acpmux uses: its own, or the agent's JSON-RPC inside it. */
function toAsk(value: unknown): Ask | null {
  const request = value as {
    permissionId?: string;
    id?: string | number;
    title?: string;
    toolCall?: { title?: string };
    options?: Ask["options"];
    params?: { toolCall?: { title?: string }; options?: Ask["options"] };
  };
  const options = request?.options ?? request?.params?.options;
  const id = request?.permissionId ?? request?.id;
  if (id === undefined || !Array.isArray(options)) return null;
  return {
    id: String(id),
    title: request.toolCall?.title ?? request.params?.toolCall?.title ?? request.title ?? "",
    options,
  };
}

interface Props {
  session: MacSession;
  surface: number;
  /** The Mac's own pane draws the chat: only the questions and the message box show. */
  bar?: boolean;
}

export function MacChat({ session, surface, bar = false }: Props) {
  const [records, setRecords] = useState<ChatRecord[]>([]);
  const [more, setMore] = useState(false);
  const [asks, setAsks] = useState<Ask[]>([]);
  const [error, setError] = useState<string | null>(null);
  const [loaded, setLoaded] = useState(false);
  const [draft, setDraft] = useState("");
  const scroller = useRef<HTMLDivElement>(null);
  const atEnd = useRef(true);
  const { items, working } = useMemo(() => foldChat(records), [records]);

  useEffect(
    () =>
      session.stream(
        surface,
        () => ({ t: "chat", surface }),
        (message) => {
          if (message.t === "page") {
            const page = message as unknown as {
              events: ChatRecord[];
              more: boolean;
              session: { pendingPermissions?: unknown };
            };
            setRecords((current) => mergeRecords(current, page.events));
            setMore(page.more);
            setLoaded(true);
            setError(null);
            const pending = page.session.pendingPermissions;
            if (!message.older) setAsks(Array.isArray(pending) ? pending.map(toAsk).filter((ask) => ask !== null) : []);
          } else if (message.t === "record") {
            setRecords((current) => mergeRecords(current, [message.record as ChatRecord]));
          } else if (message.t === "ask") {
            const ask = toAsk(message.request);
            if (ask) setAsks((current) => [...current.filter(({ id }) => id !== ask.id), ask]);
          } else if (message.t === "fail") {
            setError(message.code === "cloud-lost" ? m("cloudLost") : String(message.error));
            // A refused message goes back in the box.
            if (typeof message.text === "string") setDraft((current) => current || String(message.text));
          }
        },
      ),
    [session, surface],
  );

  useLayoutEffect(() => {
    const node = scroller.current;
    if (node && atEnd.current) node.scrollTop = node.scrollHeight;
  }, [items, asks]);

  const send = () => {
    const text = draft.trim();
    if (!text) return;
    // A question with no choices is answered by the message.
    setAsks((current) => current.filter(({ options }) => options.length));
    atEnd.current = true;
    session.post({ t: "say", surface, text });
    setDraft("");
    setError(null);
  };

  const questions = asks.map((ask) => (
    <div className="chat-ask" key={ask.id} role="group" aria-label={m("permission")}>
      <strong>{m("permission")}</strong>
      <span>{ask.title}</span>
      <div>
        {ask.options.map((option) => (
          <button
            type="button"
            key={option.optionId}
            onClick={() => {
              session.post({ t: "answer", surface, permission: ask.id, option: option.optionId });
              setAsks((current) => current.filter(({ id }) => id !== ask.id));
            }}
          >
            {option.name}
          </button>
        ))}
      </div>
    </div>
  ));

  return (
    <div className={bar ? "chat bar" : "chat"}>
      {bar ? (
        <div className="chat-asks">
          {questions}
          {error && (
            <p className="chat-note" role="alert">
              {error}
            </p>
          )}
        </div>
      ) : (
        <div
          className="chat-scroll"
          ref={scroller}
          onScroll={(event) => {
            const node = event.currentTarget;
            atEnd.current = node.scrollHeight - node.scrollTop - node.clientHeight < 60;
          }}
        >
          <div className="chat-column">
            {more && (
              <button
                type="button"
                className="chat-older"
                onClick={() => session.post({ t: "chat", surface, before: records[0]?.seq })}
              >
                {m("older")}
              </button>
            )}
            {!loaded && !error && <p className="chat-note">{m("connecting")}</p>}
            {items.map((item) =>
              item.type === "user" ? (
                <div className="chat-user" key={item.id}>
                  {item.text}
                </div>
              ) : item.type === "agent" ? (
                <Markdown key={item.id} text={item.text} />
              ) : (
                <div className="chat-tool" key={item.id} data-status={item.status}>
                  <Icon name="terminal" size={13} />
                  <span>{item.title || m("tool")}</span>
                </div>
              ),
            )}
            {questions}
            {working && <p className="chat-note working">{m("working")}</p>}
            {error && (
              <p className="chat-note" role="alert">
                {error}
              </p>
            )}
          </div>
        </div>
      )}
      <form
        className="composer"
        onSubmit={(event) => {
          event.preventDefault();
          send();
        }}
      >
        <textarea
          rows={1}
          value={draft}
          placeholder={m("message")}
          aria-label={m("message")}
          onChange={(event) => setDraft(event.target.value)}
          onKeyDown={(event) => {
            const phone = matchMedia("(pointer: coarse)").matches;
            if (event.key !== "Enter" || event.shiftKey || phone || event.nativeEvent.isComposing) return;
            event.preventDefault();
            send();
          }}
        />
        {working && !draft.trim() ? (
          <button type="button" aria-label={m("stop")} onClick={() => session.post({ t: "stop", surface })}>
            <span className="stop-mark" />
          </button>
        ) : (
          <button type="submit" aria-label={m("send")} disabled={!draft.trim()}>
            <span className="send-mark">
              <Icon name="back" size={16} />
            </span>
          </button>
        )}
      </form>
    </div>
  );
}
