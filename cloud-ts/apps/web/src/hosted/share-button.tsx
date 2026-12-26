import type { ThreadInfo } from "@cloud-ts/protocol";
import { useRef, useState } from "react";
import { ErrorNote, useAction } from "../ui.tsx";
import { type Access, type Member, shareWith, stopSharing, useMembers, useShares, useSharing } from "./shares.ts";
import { useSession } from "./state.ts";

// Who can see a chat, in its header, and the dialog that changes it. Letting somebody send
// messages is asked twice: it gives them the creator's machine.

const ACCESS: Record<Access, string> = { view: "Can view", prompt: "Can send prompts" };

export function ShareButton({ thread }: { thread: ThreadInfo }) {
  const on = useSharing();
  const { account, team } = useSession();
  const personal = !!account.teams.find((t) => t.id === team)?.personal;
  const made = !thread.id.startsWith("local_");
  const [open, setOpen] = useState(false);
  const dialog = useRef<HTMLDialogElement>(null);
  const shares = useShares(thread.id, on && made && !personal);
  return (
    <>
      <PrivacyTag count={on && made && !personal ? shares.data?.shares.length : 0} failed={!!shares.error} />
      {on && made && (
        <button
          type="button"
          className="btn sm"
          onClick={() => {
            setOpen(true);
            dialog.current?.showModal();
          }}
        >
          Share
        </button>
      )}
      {on && made && (
        <dialog ref={dialog} className="share" aria-label="Share this chat" onClose={() => setOpen(false)} onClick={(e) => e.target === e.currentTarget && e.currentTarget.close()}>
          {open && (
            <div className="share-body">
              <header className="row-gap">
                <h2 className="grow">Share this chat</h2>
                <button type="button" className="btn sm ghost" onClick={() => dialog.current?.close()}>
                  Close
                </button>
              </header>
              {personal ? <p>This chat is in your personal team, so there is nobody to share it with. To share a chat, pick another team and start it there.</p> : <ShareForm thread={thread.id} />}
            </div>
          )}
        </dialog>
      )}
    </>
  );
}

/** Says "Private to you" only when that is known: an unread share list is not an empty one. */
export function PrivacyTag({ count, failed }: { count: number | undefined; failed: boolean }) {
  if (count === undefined) return failed ? <span className="tag">Sharing not known</span> : null;
  return (
    <span className={`tag${count ? " busy" : ""}`} title={count ? "The people you chose can see this chat" : "Nobody else in the team can see this chat"}>
      {count ? `Shared with ${count}` : "Private to you"}
    </span>
  );
}

export function ShareForm({ thread }: { thread: string }) {
  const { account } = useSession();
  const shares = useShares(thread, true);
  const members = useMembers(true);
  const act = useAction();
  const [user, setUser] = useState("");
  const [access, setAccess] = useState<Access>("view");
  const [asking, setAsking] = useState<string | null>(null); // who is about to get "prompt"

  const have = shares.data?.shares ?? [];
  const others = (members.data?.members ?? []).filter((m) => m.id !== account.user.id && !have.some((s) => s.user === m.id));
  /** Two people of one name: the id says which. */
  const sameName = (m: Member) => !!m.name && others.some((o) => o.id !== m.id && o.name === m.name);
  const give = async (to: string, what: Access) => {
    if (!(await act.run(() => shareWith(thread, to, what)))) return;
    setAsking(null);
    setUser("");
    setAccess("view");
  };
  /** Viewing is given at once. Sending prompts waits for a yes. */
  const want = (to: string, what: Access) => (what === "prompt" ? setAsking(to) : void give(to, what));

  if (asking) return <ConfirmPrompt name={members.nameOf(asking)} pending={act.pending} error={act.error} onYes={() => void give(asking, "prompt")} onNo={() => setAsking(null)} />;
  return (
    <>
      <p className="muted">Only the people you add here can see this chat. They see all of it, also a password or key that the agent printed. They cannot open its terminal, files or machine.</p>
      {have.map((s) => (
        <div key={s.id} className="share-row">
          <span className="grow ellipsis">{members.nameOf(s.user)}</span>
          <select className="input" aria-label={`What ${members.nameOf(s.user)} can do`} value={s.access} disabled={act.pending} onChange={(e) => want(s.user, e.target.value as Access)}>
            <option value="view">{ACCESS.view}</option>
            <option value="prompt">{ACCESS.prompt}</option>
          </select>
          <button type="button" className="btn sm" disabled={act.pending} onClick={() => void act.run(() => stopSharing(thread, s.user))}>
            Remove
          </button>
        </div>
      ))}
      {others.length > 0 && (
        <form
          className="share-row"
          onSubmit={(e) => {
            e.preventDefault();
            if (user) want(user, access);
          }}
        >
          <select className="input grow" aria-label="Person" value={user} onChange={(e) => setUser(e.target.value)}>
            <option value="">Choose a person…</option>
            {others.map((m) => (
              <option key={m.id} value={m.id}>
                {sameName(m) ? `${m.name} (${m.id})` : members.nameOf(m.id)}
              </option>
            ))}
          </select>
          <select className="input" aria-label="Access" value={access} onChange={(e) => setAccess(e.target.value as Access)}>
            <option value="view">{ACCESS.view}</option>
            <option value="prompt">{ACCESS.prompt}</option>
          </select>
          <button type="submit" className="btn primary" disabled={!user || act.pending}>
            Share
          </button>
        </form>
      )}
      {members.data?.more && <p className="muted">The team is large, so this list does not have everybody.</p>}
      {members.data && !members.data.more && !others.length && <p className="muted">{have.length ? "Everybody else in the team has it already." : "There is nobody else in this team."}</p>}
      <ErrorNote>{act.error ?? shares.error ?? members.error ?? (members.unavailable && "The list of people is not available now.")}</ErrorNote>
    </>
  );
}

export function ConfirmPrompt(p: { name: string; pending: boolean; error: string | null; onYes: () => void; onNo: () => void }) {
  return (
    <div role="alertdialog" aria-label={`Let ${p.name} send prompts?`}>
      <p>
        <strong>Let {p.name} send prompts?</strong>
      </p>
      <p>{p.name} can then make the agent run any command on your machine, with your logins and your plan. That is the same as giving {p.name} a terminal on it.</p>
      <ErrorNote>{p.error}</ErrorNote>
      <div className="row-gap">
        <button type="button" className="btn danger" disabled={p.pending} onClick={p.onYes}>
          Let {p.name} send prompts
        </button>
        <button type="button" className="btn" autoFocus onClick={p.onNo}>
          Cancel
        </button>
      </div>
    </div>
  );
}
