import { type ReactNode, useState } from "react";
import { ErrorNote } from "../ui.tsx";
import { type Down, signInUrl } from "./account.ts";

// The pages without the app: no account, no team, or a server that did not say whose page this is.

export function Card(p: { title: string; body: string; children: ReactNode }) {
  return (
    <main className="sign-in hosted-card">
      <div className="sign-in-card">
        <h1>{p.title}</h1>
        <p className="muted">{p.body}</p>
        {p.children}
      </div>
    </main>
  );
}

/** The app did not open. It says why, and whatever the reason, the person can sign in again or sign out. */
export function DownCard(p: { down: Down; retry: () => void; signOut: () => Promise<boolean> }) {
  const [failed, setFailed] = useState(false);
  const { title, error, reason, signIn } = p.down;
  return (
    <Card title={title} body={error}>
      <button type="button" className={signIn ? "btn block" : "btn primary block"} onClick={p.retry}>
        Try again
      </button>
      <a className={signIn ? "btn primary block" : "btn block"} href={signInUrl(location)}>
        Sign in again
      </a>
      <button type="button" className="btn ghost block" onClick={() => void p.signOut().then((done) => setFailed(!done))}>
        Sign out
      </button>
      <ErrorNote>{failed && "The server did not answer. You may still be signed in. Try again."}</ErrorNote>
      {reason && <p className="muted">Error: {reason}</p>}
    </Card>
  );
}
