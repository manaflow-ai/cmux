import { useEffect, useState } from "react";
import { forgetSavedThreads, stopSaving } from "../store.ts";
import * as accounts from "../api/accounts.ts";
import { setToken, useResource } from "../api/http.ts";
import { ErrorNote, useAction } from "../ui.tsx";

// Sign-in: email and password when the server has accounts (`GET /v1/auth/config`), or an API
// token when it only has token auth. The page stands alone (no data from the signed-in lists).

/** Whoever signs in here may not be who used this browser last: nothing the last account saw is kept. */
function forgetSaved() {
  stopSaving();
  forgetSavedThreads(localStorage, sessionStorage);
}

export default function SignInPage() {
  const config = useResource("auth.config", accounts.authConfig, 60_000);
  const act = useAction();
  const [email, setEmail] = useState("");
  const [password, setPassword] = useState("");
  const [tok, setTok] = useState("");
  const [name, setName] = useState("");
  const [creating, setCreating] = useState(false);
  const byPassword = !!config.data?.password;

  useEffect(() => {
    document.title = "Sign in · cmux cloud";
  }, []);

  async function enter(how: typeof accounts.login | typeof accounts.signup) {
    const body = how === accounts.signup && name.trim() ? { email: email.trim(), password, name: name.trim() } : { email: email.trim(), password };
    if (!(await act.run(() => how(body)))) return;
    // The answer set the session cookie. A saved token would be sent first and win over it.
    setToken(null);
    forgetSaved();
    location.assign("/");
  }

  return (
    <div className="page sign-in">
      <div className="sign-in-card">
        <h1>Sign in to cmux cloud</h1>
        {byPassword && (
          <>
            <form
              className="form"
              onSubmit={(e) => {
                e.preventDefault();
                void enter(creating ? accounts.signup : accounts.login);
              }}
            >
              {creating && <input className="input" autoComplete="name" autoFocus placeholder="Your name (optional)" value={name} onChange={(e) => setName(e.target.value)} aria-label="Name" />}
              <input className="input" type="email" autoComplete="username" autoFocus required placeholder="Email" value={email} onChange={(e) => setEmail(e.target.value)} aria-label="Email" />
              <input className="input" type="password" autoComplete={creating ? "new-password" : "current-password"} required minLength={creating ? 8 : undefined} placeholder="Password" value={password} onChange={(e) => setPassword(e.target.value)} aria-label="Password" />
              <button type="submit" className="btn primary block" disabled={act.pending || !email.trim() || !password}>
                {creating ? "Create account" : "Sign in"}
              </button>
              {config.data?.signup && (
                <button type="button" className="btn ghost block" onClick={() => (setCreating(!creating), act.clear())}>
                  {creating ? "I have an account" : "Create an account"}
                </button>
              )}
            </form>
            <ErrorNote>{act.error}</ErrorNote>
            <div className="muted small">or use an API token</div>
          </>
        )}
        <form
          className="form"
          onSubmit={(e) => {
            e.preventDefault();
            setToken(tok.trim());
            forgetSaved();
            location.assign("/");
          }}
        >
          <input className="input" type="password" autoComplete="off" autoFocus={!byPassword} required placeholder="API token" value={tok} onChange={(e) => setTok(e.target.value)} aria-label="API token" />
          <button type="submit" className={`btn block${byPassword ? "" : " primary"}`} disabled={!tok.trim()}>
            Sign in with token
          </button>
        </form>
        <p className="muted small">The token stays in this browser.</p>
      </div>
    </div>
  );
}
