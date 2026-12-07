import { useEffect, useRef, useState } from "react";
import type { MachineSize } from "@cloud-ts/protocol";
import * as api from "../api/environments.ts";
import { invalidate, useResource } from "../api/http.ts";
import { parseRepo, SIZE_CHOICES } from "../catalog.ts";
import { Link } from "../router.tsx";
import { dateTime, Dot, Empty, ErrorNote, Field, Loaded, Page, Section, useAction } from "../ui.tsx";

// Environments: a repository and a setup script, built once into a snapshot, so a thread
// starts with the code cloned and dependencies installed.

/**
 * A build's log, followed while the build runs: each poll asks for what is new since the last
 * offset (`?since=`), so a long log is fetched once.
 */
export function BuildLog({ environmentId, buildId, onDone }: { environmentId: string; buildId: string; onDone: () => void }) {
  const [log, setLog] = useState("");
  const [status, setStatus] = useState<string>("");
  const box = useRef<HTMLPreElement>(null);
  const done = useRef(onDone);
  done.current = onDone;
  useEffect(() => {
    let live = true;
    let since = 0;
    let timer: ReturnType<typeof setTimeout> | null = null;
    setLog("");
    const tick = async () => {
      const r = await api.buildLog(environmentId, buildId, since);
      if (!live) return;
      if (r.ok) {
        since = r.data.logOffset;
        if (r.data.log) setLog((prev) => prev + r.data.log);
        setStatus(r.data.build.status);
        if (r.data.build.finishedAt) return done.current();
      }
      timer = setTimeout(tick, 700);
    };
    void tick();
    return () => {
      live = false;
      if (timer) clearTimeout(timer);
    };
  }, [environmentId, buildId]);
  useEffect(() => {
    if (box.current) box.current.scrollTop = box.current.scrollHeight;
  }, [log]);
  return (
    <pre className="build-log" ref={box} aria-label={`Build log${status ? ` (${status})` : ""}`}>
      {log || "Waiting for the build to start…"}
    </pre>
  );
}

export default function EnvironmentsPage() {
  const list = useResource("environments", api.list, 5_000);
  const act = useAction();
  const [name, setName] = useState("");
  const [repo, setRepo] = useState("");
  const [setup, setSetup] = useState("");
  const [size, setSize] = useState<MachineSize>("sm");
  const [open, setOpen] = useState<string | null>(null); // the environment whose build log is shown
  // A build changes the list by itself: follow it while one runs.
  const building = !!list.data?.environments.some((e) => e.status === "building");
  useEffect(() => {
    if (!building) return;
    const t = setInterval(() => invalidate("environments"), 1500);
    return () => clearInterval(t);
  }, [building]);
  const parsed = repo.trim() ? parseRepo(repo) : null;
  const repoBad = !!repo.trim() && !parsed;
  return (
    <Page title="Environments" description="Repositories are snapshotted automatically in the background after first use. Add an environment below to set a custom setup script.">
      <Loaded r={list} what="Environments" unavailable="New threads still start on a plain machine, and can clone a repository themselves.">
        {(d) => (
          <>
            {d.environments.length ? (
              <div className="table">
                {d.environments.map((e) => {
                  const displayName = e.auto ? e.name.replace(/ \(auto(?: \d+)?\)$/, "") : e.name;
                  const repoLabel = api.repoLabel(e);
                  return (
                  <div key={e.id} className="env-row">
                  <div className="table-row static">
                    <Dot status={e.status} />
                    <span className="grow ellipsis">
                      <strong>{displayName}</strong>
                      {repoLabel && repoLabel !== displayName && <span className="muted"> {repoLabel}</span>}
                      {e.build?.status === "failed" && e.build.error && <span className="bad-text"> {e.build.error}</span>}
                    </span>
                    {e.auto && <span className="tag">auto</span>}
                    <span className="tag">{e.size.toUpperCase()}</span>
                    <span className="muted small cell-status">{e.status}</span>
                    <span className="muted small">{e.snapshot ? `built ${dateTime(e.snapshot.builtAt)}` : "not built"}</span>
                    {e.snapshot && (
                      <Link className="btn sm primary" to={`/?environment=${e.id}`}>
                        New thread
                      </Link>
                    )}
                    {e.build && (
                      <button type="button" className={`btn sm${open === e.id ? " on" : ""}`} onClick={() => setOpen(open === e.id ? null : e.id)}>
                        Log
                      </button>
                    )}
                    <button
                      type="button"
                      className="btn sm"
                      disabled={act.pending || e.status === "building"}
                      onClick={async () => {
                        if (await act.run(() => api.build(e.id))) {
                          setOpen(e.id);
                          invalidate("environments");
                        }
                      }}
                    >
                      Rebuild
                    </button>
                    <button
                      type="button"
                      className="btn sm ghost"
                      disabled={act.pending}
                      onClick={async () => {
                        if (window.confirm(`Delete the environment "${e.name}"? Machines already made from it stay.`) && (await act.run(() => api.remove(e.id)))) invalidate("environments");
                      }}
                    >
                      Delete
                    </button>
                  </div>
                  {(open === e.id || (open === null && e.status === "building")) && e.build && <BuildLog environmentId={e.id} buildId={e.build.id} onDone={() => invalidate("environments")} />}
                  </div>
                  );
                })}
              </div>
            ) : (
              <Empty title="No environments yet">Make one below for a repository you work in often.</Empty>
            )}
            <Section title="New environment">
              <form
                className="form"
                onSubmit={async (ev) => {
                  ev.preventDefault();
                  if (!parsed) return; // the server needs a repository
                  const r = await act.run(() => api.create({ name: name.trim(), repo: parsed, setup, size }));
                  if (r) {
                    setName("");
                    setRepo("");
                    setSetup("");
                    invalidate("environments");
                  }
                }}
              >
                <Field label="Name">
                  <input className="input" required value={name} onChange={(e) => setName(e.target.value)} />
                </Field>
                <Field label="Repository" hint={repoBad ? "Write it as owner/name." : undefined}>
                  <input className={`input${repoBad ? " bad" : ""}`} required placeholder="owner/name" value={repo} onChange={(e) => setRepo(e.target.value)} />
                </Field>
                <Field label="Setup script" hint="Runs once in the repository when the environment is built.">
                  <textarea className="input mono" rows={5} placeholder={"bun install\nbun run build"} value={setup} onChange={(e) => setSetup(e.target.value)} />
                </Field>
                <Field label="Machine size">
                  <select className="input" value={size} onChange={(e) => setSize(e.target.value as MachineSize)}>
                    {SIZE_CHOICES.map((s) => (
                      <option key={s.value} value={s.value}>
                        {s.label} · {s.hint}
                      </option>
                    ))}
                  </select>
                </Field>
                <div>
                  <button type="submit" className="btn primary" disabled={act.pending || !name.trim() || !parsed}>
                    Create and build
                  </button>
                </div>
              </form>
            </Section>
            <ErrorNote>{act.error}</ErrorNote>
          </>
        )}
      </Loaded>
    </Page>
  );
}
