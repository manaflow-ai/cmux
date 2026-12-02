import { useState } from "react";
import type { MachineSize } from "@cloud-ts/protocol";
import * as api from "../api/environments.ts";
import { invalidate, useResource } from "../api/http.ts";
import { parseRepo, SIZE_CHOICES } from "../catalog.ts";
import { dateTime, Dot, Empty, ErrorNote, Field, Loaded, Page, Section, useAction } from "../ui.tsx";

// Environments: a repository and a setup script, built once into a snapshot, so a thread
// starts with the code cloned and dependencies installed.

export default function EnvironmentsPage() {
  const list = useResource("environments", api.list, 5_000);
  const act = useAction();
  const [name, setName] = useState("");
  const [repo, setRepo] = useState("");
  const [setup, setSetup] = useState("");
  const [size, setSize] = useState<MachineSize>("sm");
  const parsed = repo.trim() ? parseRepo(repo) : null;
  const repoBad = !!repo.trim() && !parsed;
  return (
    <Page title="Environments" description="A repository and its setup, built into a snapshot. A thread that uses an environment starts with the code and dependencies already there.">
      <Loaded r={list} what="Environments" unavailable="New threads still start on a plain machine, and can clone a repository themselves.">
        {(d) => (
          <>
            {d.environments.length ? (
              <div className="table">
                {d.environments.map((e) => (
                  <div key={e.id} className="table-row static">
                    <Dot status={e.status} />
                    <span className="grow ellipsis">
                      <strong>{e.name}</strong>
                      {e.repo && (
                        <span className="muted">
                          {" "}
                          {e.repo.owner}/{e.repo.name}
                        </span>
                      )}
                      {e.error && <span className="bad-text"> {e.error}</span>}
                    </span>
                    <span className="tag">{e.size.toUpperCase()}</span>
                    <span className="muted small cell-status">{e.status}</span>
                    <span className="muted small">{e.builtAt ? `built ${dateTime(e.builtAt)}` : "not built"}</span>
                    <button
                      type="button"
                      className="btn sm"
                      disabled={act.pending || e.status === "building"}
                      onClick={async () => {
                        if (await act.run(() => api.build(e.id))) invalidate("environments");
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
                ))}
              </div>
            ) : (
              <Empty title="No environments yet">Make one below for a repository you work in often.</Empty>
            )}
            <Section title="New environment">
              <form
                className="form"
                onSubmit={async (ev) => {
                  ev.preventDefault();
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
                  <input className={`input${repoBad ? " bad" : ""}`} placeholder="owner/name" value={repo} onChange={(e) => setRepo(e.target.value)} />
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
                  <button type="submit" className="btn primary" disabled={act.pending || !name.trim() || repoBad}>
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
