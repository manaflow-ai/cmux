import { useState } from "react";
import * as accounts from "../api/accounts.ts";
import { setToken, useResource } from "../api/http.ts";
import { ErrorNote, useAction } from "../ui.tsx";

// Sign-in: email and password when the server has accounts (`GET /v1/auth/config`), or an API
// token when it only has token auth. The page stands alone (no data from the signed-in lists).

export default function SignInPage() {
  const config = useResource("auth.config", accounts.authConfig, 60_000);
  const act = useAction();
  const [email, setEmail] = useState("");
  const [password, setPassword] = useState("");
  const [tok, setTok] = useState("");
  const byPassword = !!config.data?.password;

  async function enter(how: typeof accounts.login) {
    if (!(await act.run(() => how({ email: email.trim(), password })))) return;
    // The answer set the session cookie. A saved token would be sent first and win over it.
    setToken(null);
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
                void enter(accounts.login);
              }}
            >
              <input className="input" type="email" autoComplete="username" autoFocus required placeholder="Email" value={email} onChange={(e) => setEmail(e.target.value)} aria-label="Email" />
              <input className="input" type="password" autoComplete="current-password" required placeholder="Password" value={password} onChange={(e) => setPassword(e.target.value)} aria-label="Password" />
              <button type="submit" className="btn primary block" disabled={act.pending || !email.trim() || !password}>
                Sign in
              </button>
              {config.data?.signup && (
                <button type="button" className="btn block" disabled={act.pending || !email.trim() || !password} onClick={() => void enter(accounts.signup)}>
                  Create account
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
