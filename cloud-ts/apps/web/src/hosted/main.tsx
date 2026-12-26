import { type ReactNode, useEffect, useState } from "react";
import { createRoot } from "react-dom/client";
import { type Account, askAccount, chosenTeam, signInUrl, signOut } from "./account.ts";
import { begin, end, onElsewhere, recheck } from "./session.ts";
import { type Actions, SessionContext } from "./state.ts";
import { Shell } from "./shell.tsx";

// The hosted app. It asks who is signed in first: every list, socket and saved copy belongs to
// that account and team. A 401 from anywhere puts the sign-in page here, at the same address.

type View = { k: "asking" } | { k: "out" } | { k: "down"; error: string } | { k: "no-team"; account: Account } | { k: "in"; session: Actions };

function Boot() {
  const [view, setView] = useState<View>({ k: "asking" });
  const [tries, setTries] = useState(0);

  useEffect(() => {
    let gone = false;
    const out = () => {
      end();
      setView({ k: "out" });
    };
    void askAccount().then((asked) => {
      if (gone) return;
      if (asked.k === "out") return out();
      if (asked.k === "down") return setView(asked);
      const team = chosenTeam(asked.account, localStorage);
      if (!team) return setView({ k: "no-team", account: asked.account });
      setView({ k: "in", session: begin(asked.account, team, out) });
    });
    const shown = () => {
      if (!document.hidden) void recheck(out);
    };
    document.addEventListener("visibilitychange", shown);
    window.addEventListener("storage", onElsewhere);
    return () => {
      gone = true;
      document.removeEventListener("visibilitychange", shown);
      window.removeEventListener("storage", onElsewhere);
    };
  }, [tries]);

  switch (view.k) {
    case "in":
      return (
        <SessionContext value={view.session}>
          <Shell />
        </SessionContext>
      );
    case "out":
      return (
        <Card title="cmux Cloud" body="Your agents and terminals on cmux Cloud. Sign in with your cmux account.">
          <a className="btn primary block" href={signInUrl(location)}>
            Sign in
          </a>
        </Card>
      );
    case "down":
      return (
        <Card title="cmux Cloud cannot be reached" body={view.error}>
          <button
            type="button"
            className="btn block"
            onClick={() => {
              setView({ k: "asking" });
              setTries((n) => n + 1);
            }}
          >
            Try again
          </button>
        </Card>
      );
    case "no-team":
      return (
        <Card title="No team" body={`${view.account.user.email || "This account"} is not in a cmux team.`}>
          <button type="button" className="btn block" onClick={() => void signOut(localStorage, sessionStorage).then(() => location.replace("/"))}>
            Sign out
          </button>
        </Card>
      );
    default:
      return <div className="boot" aria-busy="true" />;
  }
}

function Card(p: { title: string; body: string; children: ReactNode }) {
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

/** Keeps the app above a phone's keyboard, which covers the page without making it smaller. */
function followViewport(): void {
  const view = window.visualViewport;
  if (!view) return;
  const fit = () => {
    document.documentElement.style.setProperty("--view-height", `${view.height}px`);
    document.documentElement.style.setProperty("--view-top", `${view.offsetTop}px`);
  };
  view.addEventListener("resize", fit);
  view.addEventListener("scroll", fit);
  fit();
}

// A credential in an address is not for this app. It is not read, sent or kept, and it leaves the address bar.
const query = new URLSearchParams(location.search);
if (query.has("token")) {
  query.delete("token");
  history.replaceState(null, "", location.pathname + (query.size ? `?${query}` : ""));
}
// A page the browser kept whole for the Back button may be from before a sign-out.
window.addEventListener("pageshow", (e) => e.persisted && location.reload());
followViewport();
createRoot(document.getElementById("root")!).render(<Boot />);
