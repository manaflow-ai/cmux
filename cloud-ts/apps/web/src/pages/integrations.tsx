import { useEffect, useState } from "react";
import * as github from "../api/github.ts";
import { invalidate, useResource } from "../api/http.ts";
import { Link } from "../router.tsx";
import { ErrorNote, Loaded, Page, Section, useAction } from "../ui.tsx";

export default function IntegrationsPage() {
  const gh = useResource("github", github.status, 10_000);
  const act = useAction();
  // GitHub sends the browser back here with how the install went.
  const [back] = useState(() => new URLSearchParams(location.search).get("github"));
  const [backWhy] = useState(() => new URLSearchParams(location.search).get("message"));
  useEffect(() => {
    if (!back) return;
    history.replaceState(null, "", location.pathname);
    invalidate("github");
  }, [back]);
  const connected = !!gh.data?.installations.some((i) => !i.suspended);
  const repos = useResource(connected ? "github.repos" : null, () => github.repos(), 60_000);
  return (
    <Page title="Integrations" description="What your team's agents can reach.">
      <Section title="GitHub" description="Scoped to only the repositories you select. Lets agents clone, push branches, and open pull requests with short-lived tokens that never touch the Cloud VM.">
        <Loaded r={gh} what="GitHub connect" unavailable="Agents can still work on public repositories, and on anything a machine is signed in to itself.">
          {(s) => (
            <>
              {back === "connected" && <div className="note">GitHub is connected.</div>}
              {back === "requested" && <div className="note">The install was requested. An owner of the GitHub organization has to approve it; then connect again.</div>}
              {back && back !== "connected" && back !== "requested" && <ErrorNote>{backWhy || `GitHub was not connected (${back}).`}</ErrorNote>}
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
              {connected && (
                <>
                  <h3 className="sub-head">Repositories agents can reach</h3>
                  {repos.data ? (
                    repos.data.repos.length ? (
                      <div className="table">
                        {repos.data.repos.map((r) => (
                          <div key={r.fullName} className="table-row static">
                            <span className="grow ellipsis">{r.fullName}</span>
                            <span className="muted small">
                              {r.private ? "private" : "public"} · {r.defaultBranch}
                              {r.canPush ? "" : " · read only"}
                            </span>
                            <Link className="btn sm" to={`/?repo=${encodeURIComponent(r.fullName)}`}>
                              New thread
                            </Link>
                          </div>
                        ))}
                        {repos.data.truncated && <div className="muted small pad">Showing the first {repos.data.repos.length}.</div>}
                      </div>
                    ) : (
                      <div className="muted small">The connected accounts share no repositories yet.</div>
                    )
                  ) : repos.error ? (
                    <ErrorNote>{repos.error}</ErrorNote>
                  ) : (
                    <div className="skeleton" aria-busy="true" />
                  )}
                </>
              )}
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
