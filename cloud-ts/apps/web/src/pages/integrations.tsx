import * as github from "../api/github.ts";
import { invalidate, useResource } from "../api/http.ts";
import { Link } from "../router.tsx";
import { ErrorNote, Loaded, Page, Section, useAction } from "../ui.tsx";

export default function IntegrationsPage() {
  const gh = useResource("github", github.status, 10_000);
  const act = useAction();
  return (
    <Page title="Integrations" description="What your team's agents can reach.">
      <Section title="GitHub" description="Lets agents clone your repositories, push branches and open pull requests, without a token on the machine.">
        <Loaded r={gh} what="GitHub connect" unavailable="Agents can still work on public repositories, and on anything a machine is signed in to itself.">
          {(s) => (
            <>
              {s.installations.length ? (
                <div className="table">
                  {s.installations.map((i) => (
                    <div key={i.id} className="table-row static">
                      <span className={`status ${i.suspended ? "idle" : "ok"}`}>
                        <i className="dot" />
                      </span>
                      <span className="grow ellipsis">{i.account}</span>
                      <span className="muted small">{i.suspended ? "suspended" : i.repositorySelection === "all" ? "all repositories" : "selected repositories"}</span>
                      <button
                        type="button"
                        className="btn sm ghost"
                        disabled={act.pending}
                        onClick={async () => {
                          if (window.confirm(`Disconnect ${i.account}? Agents lose access to its repositories.`) && (await act.run(() => github.disconnect(i.id)))) invalidate("github");
                        }}
                      >
                        Disconnect
                      </button>
                    </div>
                  ))}
                </div>
              ) : (
                <div className="muted small">Not connected.</div>
              )}
              {s.configured ? (
                <div>
                  <button
                    type="button"
                    className="btn primary"
                    disabled={act.pending}
                    onClick={async () => {
                      // The server answers the page that installs the App; GitHub sends the browser back here.
                      const r = await act.run(() => github.connect("/app/integrations"));
                      if (r) location.assign(r.url);
                    }}
                  >
                    {s.installations.length ? "Connect another account" : "Connect GitHub"}
                  </button>
                </div>
              ) : (
                <div className="muted small">GitHub is not set up on this server.</div>
              )}
              <ErrorNote>{act.error}</ErrorNote>
            </>
          )}
        </Loaded>
      </Section>
      <Section title="API, CLI and MCP" description="Everything this app does goes through the same HTTP API. Scripts, the command line and MCP clients sign in with an API token.">
        <div>
          <Link className="btn" to="/app/settings/tokens">
            Manage API tokens
          </Link>
        </div>
      </Section>
    </Page>
  );
}
