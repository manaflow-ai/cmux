import { useEffect, useReducer, useRef, useState } from "react";
import { invalidate } from "../api/http.ts";
import { harnessName } from "../catalog.ts";
import { Composer, draft } from "../composer.tsx";
import { Timeline } from "../pages/thread.tsx";
import { retryMs } from "../retry.ts";
import { Link } from "../router.tsx";
import { Dot, Empty } from "../ui.tsx";
import { signInUrl } from "./account.ts";
import { SharedChat, SIGN_IN_AGAIN, useMembers } from "./shares.ts";

// A teammate's chat, shared with this person. It has no terminal, files, machine or settings:
// those stay the creator's. What waits for an approval waits for the creator.

export default function SharedPage({ params }: { params: Record<string, string> }) {
  const id = params.id!;
  const [, bump] = useReducer((n: number) => n + 1, 0);
  const chat = useRef<SharedChat | null>(null);
  const [error, setError] = useState("");
  const members = useMembers(true);

  useEffect(() => {
    let frame = 0;
    setError("");
    const c = new SharedChat(
      id,
      location.origin,
      () => {
        frame ||= requestAnimationFrame(() => {
          frame = 0;
          bump();
        });
      },
      retryMs,
    );
    chat.current = c;
    bump();
    return () => {
      cancelAnimationFrame(frame);
      c.close();
      chat.current = null;
    };
  }, [id]);

  const c = chat.current?.share === id ? chat.current : null;
  const thread = c?.thread;
  const signIn = c?.state === "sign-in";
  const over = c?.state === "ended" || c?.state === "left";
  useEffect(() => {
    if (over) invalidate("shared");
  }, [over]);
  useEffect(() => {
    document.title = `${thread?.title ?? "Shared chat"} · cmux`;
  }, [thread?.title]);

  if (signIn) return <SignInAgain />;
  if (over)
    return (
      <div className="page">
        <div className="page-inner">
          <Empty title="This chat is not shared with you now">
            {c.state === "left" ? "You are not in this team now." : "Its owner stopped sharing it, or deleted it."} <Link to="/">Your chats</Link>
          </Empty>
        </div>
      </div>
    );
  const owner = thread ? members.nameOf(thread.share.owner) : "";
  const canPrompt = thread?.share.access === "prompt";
  const working = !!c && (c.transcript.working || thread?.status === "working");
  return (
    <div className="chat">
      <header className="chat-head">
        <div className="chat-title">
          {thread && <Dot status={thread.status} />}
          <h1 title={thread?.title}>{thread?.title ?? "Shared chat"}</h1>
        </div>
        {thread && (
          <div className="chat-meta">
            <span className="tag">Shared by {owner}</span>
            <span className="tag">{canPrompt ? "You can send prompts" : "View only"}</span>
            <span className="tag">{harnessName(undefined, thread.agent)}</span>
            {thread.model && <span className="tag">{thread.model}</span>}
          </div>
        )}
      </header>
      <Timeline key={id} items={(c?.transcript.items ?? []).filter((i) => !(i.k === "user" && i.q))} working={working} thread={undefined} loading={!c?.loaded} footer={null} />
      <div className="chat-dock">
        {c?.state === "closed" && <p className="muted small dock-note">Disconnected. Trying again…</p>}
        {error && (
          <p className="small bad-text dock-note" role="alert">
            {error}
          </p>
        )}
        {(c?.transcript.queue ?? []).map((q) => (
          <div key={q.id} className="queued">
            <span className="muted small">Queued</span>
            <span className="queued-text">{q.text}</span>
          </div>
        ))}
        {canPrompt ? (
          <Composer
            placeholder={`Message ${owner}'s agent`}
            draftKey={`shared.${id}`}
            attach={false}
            onSend={(text) => {
              setError("");
              void c?.prompt(text).then((bad) => {
                if (!bad) return;
                // The page goes to the sign-in and comes back here: the message waits in the composer.
                if (bad.code === SIGN_IN_AGAIN) draft(`shared.${id}`, text);
                setError(`The message was not sent: ${bad.error}`);
              });
            }}
          />
        ) : (
          thread && <p className="muted small">You can read this chat. {owner} can let you send prompts.</p>
        )}
      </div>
    </div>
  );
}

/** The team's SSO ran out. The chat is still shared, so this is not the end of it. */
export function SignInAgain() {
  return (
    <div className="page">
      <div className="page-inner">
        <Empty title="Sign in again to see this chat">
          Your team asks you to sign in again with its single sign-on.
          <p>
            <a className="btn primary" href={signInUrl(location)}>
              Sign in
            </a>
          </p>
        </Empty>
      </div>
    </div>
  );
}
