import { useState } from "react";
import { Icon } from "./icons";
import { MacChat } from "./MacChat";
import type { CommandError, MacSession, MacTab } from "./session";
import { m } from "./strings";

/** A chat tab that holds no chat yet: its first message starts one, as on the Mac. */
function NewChat({ session, surface }: { session: MacSession; surface: number }) {
  const [draft, setDraft] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const start = async () => {
    const text = draft.trim();
    if (!text || busy) return;
    setBusy(true);
    setError(null);
    try {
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
  tab: MacTab;
}

/** A chat tab of this Mac, when the bridge serves it: messages, Stop and answers go through the cmux
 * session, the way cmux on a phone sends them. */
export function MacAgentPane({ session, tab }: Props) {
  if (!tab.session) return <NewChat key={tab.surface} session={session} surface={tab.surface} />;
  return <MacChat key={tab.surface} session={session} surface={tab.surface} />;
}
