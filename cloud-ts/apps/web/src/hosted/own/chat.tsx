import { useEffect, useReducer, useRef, useState } from "react";
import { Composer } from "../../composer.tsx";
import { Timeline } from "../../pages/thread.tsx";
import { Link } from "../../router.tsx";
import { ago, Dot, Empty, ErrorNote, Section } from "../../ui.tsx";
import { ChatView, hasChats, type MacChat, useChats } from "./chats.ts";
import type { MacLink } from "./mac.ts";
import type { OwnMachine } from "./machines.ts";

// The agent chats of one own Mac, on the page's own chat components.

const TONE: Record<string, string> = { running: "working", ready: "ready", disconnected: "error" };
const STATE: Record<string, string> = { running: "working", waiting: "waiting for you" };

export function ChatRows({ machine, chats }: { machine: string; chats: MacChat[] }) {
  return (
    <div className="table">
      {chats.map((c) => (
        <Link key={c.id} to={`/app/own/${machine}/chats/${encodeURIComponent(c.id)}`} className="table-row">
          <Dot status={TONE[c.state] ?? "idle"} />
          <span className="grow ellipsis">{c.title}</span>
          <span className="muted small">{STATE[c.state] ?? (c.at === null ? "" : ago(c.at))}</span>
        </Link>
      ))}
    </div>
  );
}

export function Chats({ machine, link }: { machine: OwnMachine; link: MacLink }) {
  const { chats, error } = useChats(link);
  if (!hasChats(link)) return null;
  return (
    <Section title="Chats" description="The newest agent chats on this Mac. Chats of incognito workspaces are not shown.">
      {chats?.length ? <ChatRows machine={machine.machine} chats={chats} /> : chats && <p className="muted">No chats yet.</p>}
      <ErrorNote>{error}</ErrorNote>
    </Section>
  );
}

/** `lost`: what the page says while the Mac is not open. The chat stays on the screen. */
export function Chat({ machine, link, id, lost }: { machine: OwnMachine; link: MacLink; id: string; lost: string | null }) {
  const [, bump] = useReducer((n: number) => n + 1, 0);
  const view = useRef<ChatView | null>(null);
  const [older, setOlder] = useState(false);
  const chat = useChats(link).chats?.find((c) => c.id === id);
  useEffect(() => {
    const v = new ChatView(link, id, bump);
    view.current = v;
    bump();
    return () => {
      v.close();
      view.current = null;
    };
  }, [link, id]);
  const v = view.current;
  const running = chat?.state === "running";
  useEffect(() => {
    if (!v) return;
    v.running = running;
    void v.poll();
  }, [v, running, link.state.k]);
  useEffect(() => {
    document.title = `${chat?.title ?? "Chat"} · cmux`;
  }, [chat?.title]);

  if (link.state.k === "open" && !hasChats(link)) return <Empty title="Chats need a newer cmux on this Mac">Update cmux on it, then open this page again.</Empty>;
  return (
    <div className="chat">
      <header className="chat-head">
        <div className="chat-title">
          {chat && <Dot status={TONE[chat.state] ?? "idle"} />}
          <h1 title={chat?.title}>{chat?.title ?? "Chat"}</h1>
        </div>
        <div className="chat-meta">
          {v?.more && (
            <button
              type="button"
              className="btn sm"
              disabled={older || !!lost}
              onClick={() => {
                setOlder(true);
                void v.older().finally(() => setOlder(false));
              }}
            >
              {older ? "Loading…" : "Show older"}
            </button>
          )}
          <Link className="tag link" to={`/app/own/${machine.machine}`}>
            {machine.name || machine.host || "Mac"}
          </Link>
        </div>
      </header>
      <Timeline key={id} items={v?.items ?? []} working={running} thread={undefined} loading={!v?.loaded && !v?.error && !lost} footer={null} />
      <div className="chat-dock">
        {lost && <p className="muted small dock-note">{lost}</p>}
        {chat?.state === "waiting" && <p className="small dock-note">The agent waits for an answer. Give it in cmux on this Mac.</p>}
        {v?.error && (
          <p className="small bad-text dock-note" role="alert">
            {v.error}
          </p>
        )}
        <Composer placeholder={running ? "Queue a follow-up" : "Reply"} attach={false} disabled={!!lost || !v?.loaded} onSend={(text) => void v?.send(text)} />
      </div>
    </div>
  );
}
