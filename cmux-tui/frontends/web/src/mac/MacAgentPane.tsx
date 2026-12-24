import { useEffect, useLayoutEffect, useRef, useState, useSyncExternalStore } from "react";
import type { ChatFrame } from "./chatFrame";
import { Icon } from "./icons";
import { MacChat } from "./MacChat";
import type { CommandError, MacSession, MacTab } from "./session";
import { m } from "./strings";

const SIMPLE = "cmux.web.simpleChat";
export function simpleChat(): boolean {
  return localStorage.getItem(SIMPLE) === "1";
}
export function setSimpleChat(on: boolean) {
  if (on) localStorage.setItem(SIMPLE, "1");
  else localStorage.removeItem(SIMPLE);
}

/** What a Cloud host can run (scripts/cloudState.mjs `AGENTS`). */
const CLOUD_AGENTS = { codex: "Codex", claude: "Claude Code", opencode: "OpenCode", pi: "Pi", agy: "Antigravity" };
const AGENT = "cmux.web.cloudAgent";

/** A chat tab that holds no chat yet: its first message starts one, as on the Mac. */
function NewChat({ session, surface, cloud = false }: { session: MacSession; surface: number; cloud?: boolean }) {
  const [agent, setAgent] = useState(() => localStorage.getItem(AGENT) ?? "codex");
  // One id per message, so trying again after a lost answer cannot send it twice.
  const cloudPrompt = useRef({ text: "", id: "" });
  const [draft, setDraft] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const start = async () => {
    const text = draft.trim();
    if (!text || busy) return;
    setBusy(true);
    setError(null);
    try {
      if (cloud) {
        const words = `${agent}\n${text}`;
        if (cloudPrompt.current.text !== words) cloudPrompt.current = { text: words, id: crypto.randomUUID() };
        await session.command("first-message", { surface, text, agent, prompt: cloudPrompt.current.id });
        return;
      }
      await session.command("start-chat", { surface }).catch(async (refusal: CommandError) => {
        // The Mac started this tab's chat in the meantime: the message goes there.
        if (refusal.code === "agent_session.bound") return;
        const { cwd } = refusal;
        if (refusal.code !== "agent_session.untrusted_folder" || !cwd) throw refusal;
        if (!confirm(m("trustAsk", { folder: cwd }))) throw refusal;
        await session.command("trust-folder", { surface, cwd });
        await session.command("start-chat", { surface });
      });
      const prompt = crypto.randomUUID();
      // The tab shows its chat by now and this box is gone, so a lost message is given back here.
      await session.command("first-message", { surface, text, prompt }).catch((failure: Error) => {
        alert(`${failure.message}\n\n${text}`);
      });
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
      {cloud && !busy && (
        <label className="agent-pick">
          {m("agent")}
          <select
            value={agent}
            onChange={(event) => {
              setAgent(event.target.value);
              localStorage.setItem(AGENT, event.target.value);
            }}
          >
            {Object.entries(CLOUD_AGENTS).map(([id, name]) => (
              <option key={id} value={id}>
                {name}
              </option>
            ))}
          </select>
        </label>
      )}
      {busy && <p className="chat-note">{m(cloud ? "cloudOpening" : "startingChat")}</p>}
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

/** A chat tab: the Mac's own agent pane in the focused pane, the simple view in any other. acpmux
 * lets a browser read this Mac's chats but not steer them, so messages, Stop and answers go through
 * the cmux session, the way cmux on a phone sends them. */
export function MacAgentPane({ session, frame, tab, focused }: Props) {
  const { paneToken } = useSyncExternalStore(session.subscribe, session.snapshot);
  const phase = useSyncExternalStore(frame.subscribe, frame.current);
  const slot = useRef<HTMLDivElement>(null);
  const chat = tab.session ?? null;
  // The Mac's agent pane cannot reach a chat on Cloud.
  const real = !tab.cloud && focused && paneToken !== null && !simpleChat();
  const covers = real && chat !== null;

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

  if (!chat) return <NewChat key={tab.surface} session={session} surface={tab.surface} cloud={tab.cloud} />;
  if (!covers) return <MacChat key={tab.surface} session={session} surface={tab.surface} />;
  return (
    <div className="agent-pane">
      <div className="chat-slot" ref={slot}>
        {!paneToken && <p className="note">{m("connecting")}</p>}
      </div>
      {phase === "ready" && <MacChat key={tab.surface} bar session={session} surface={tab.surface} />}
    </div>
  );
}
