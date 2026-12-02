import { useState } from "react";
import * as accounts from "../api/accounts.ts";
import { setToken, useResource } from "../api/http.ts";

// Sign-in: the providers the accounts workstream offers, or an API token when the server only
// has token auth. The page stands alone (no data from the signed-in lists).

export default function SignInPage() {
  const providers = useResource("auth.providers", accounts.authProviders, 60_000);
  const [tok, setTok] = useState("");
  return (
    <div className="page sign-in">
      <div className="sign-in-card">
        <h1>Sign in to cmux cloud</h1>
        {providers.data?.providers.map((p) => (
          <a key={p.id} className="btn primary block" href={p.url}>
            Continue with {p.label}
          </a>
        ))}
        {providers.data && providers.data.providers.length > 0 && <div className="muted small">or use an API token</div>}
        <form
          className="form"
          onSubmit={(e) => {
            e.preventDefault();
            setToken(tok.trim());
            location.assign("/");
          }}
        >
          <input className="input" type="password" autoComplete="off" autoFocus required placeholder="API token" value={tok} onChange={(e) => setTok(e.target.value)} aria-label="API token" />
          <button type="submit" className={`btn block${providers.data?.providers.length ? "" : " primary"}`} disabled={!tok.trim()}>
            Sign in with token
          </button>
        </form>
        <p className="muted small">The token stays in this browser.</p>
      </div>
    </div>
  );
}
