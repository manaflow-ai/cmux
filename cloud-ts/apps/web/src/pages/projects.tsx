import { useState } from "react";
import { projects as api } from "../api/features.ts";
import { invalidate, useResource } from "../api/http.ts";
import { parseRepo } from "../catalog.ts";
import { say } from "../mode.ts";
import { Link, navigate } from "../router.tsx";
import { useLists } from "../store.ts";
import { ago, Empty, ErrorNote, Loaded, Page, Section, useAction } from "../ui.tsx";
import { ThreadTable } from "./threads.tsx";

// Projects group threads, usually by repository. A thread started in a repository joins that
// repository's project by itself.

export default function ProjectsPage({ params }: { params: Record<string, string> }) {
  const lists = useLists();
  // Thread counts come from the server; a change in the thread list refreshes them.
  const list = useResource("projects", api.list);
  const [text, setText] = useState("");
  const create = useAction();
  const edit = useAction();
  const [name, setName] = useState<string | null>(null);
  const [confirm, setConfirm] = useState(false);

  if (params.id) {
    const p = list.data?.projects.find((x) => x.id === params.id);
    const threads = Object.values(lists.threads)
      .filter((t) => t.projectId === params.id)
      .sort((a, b) => b.createdAt - a.createdAt);
    if (!p) {
      return (
        <Page title="Project">
          <Loaded r={list} what="Projects">
            {() => (
              <Empty title="This project is not here">
                <Link to="/app/projects">All projects</Link>
              </Empty>
            )}
          </Loaded>
        </Page>
      );
    }
    const repo = p.repo ? `${p.repo.owner}/${p.repo.name}` : "";
    return (
      <Page
        title={p.name}
        wide
        description={repo || "No repository"}
        actions={
          <Link className="btn primary" to={`/?project=${p.id}${repo ? `&repo=${encodeURIComponent(repo)}` : ""}`}>
            {say("New thread", "New chat")}
          </Link>
        }
      >
        <Section title={say("Threads", "Chats")}>{threads.length ? <ThreadTable threads={threads} machines={lists.machines} /> : <Empty title={say("No threads in this project yet", "No chats in this project yet")} />}</Section>
        <Section title="Project settings">
          <form
            className="toolbar"
            onSubmit={async (e) => {
              e.preventDefault();
              if (name?.trim() && (await edit.run(() => api.rename(p.id, name.trim())))) {
                setName(null);
                invalidate("projects");
              }
            }}
          >
            <input className="input grow" value={name ?? p.name} onChange={(e) => setName(e.target.value)} aria-label="Project name" />
            <button type="submit" className="btn" disabled={edit.pending || name === null || name.trim() === p.name}>
              Rename
            </button>
            {confirm ? (
              <>
                <button
                  type="button"
                  className="btn danger"
                  onClick={async () => {
                    if (await edit.run(() => api.remove(p.id))) {
                      invalidate("projects");
                      navigate("/app/projects");
                    }
                  }}
                >
                  {say("Delete project (threads stay)", "Delete project (chats stay)")}
                </button>
                <button type="button" className="btn ghost" onClick={() => setConfirm(false)}>
                  Keep
                </button>
              </>
            ) : (
              <button type="button" className="btn ghost" onClick={() => setConfirm(true)}>
                Delete
              </button>
            )}
          </form>
          <ErrorNote>{edit.error}</ErrorNote>
        </Section>
      </Page>
    );
  }

  return (
    <Page title="Projects" description={say("Threads grouped by repository. A thread started in a repository joins its project by itself.", "Chats grouped by repository. A chat started in a repository joins its project by itself.")}>
      <form
        className="toolbar"
        onSubmit={async (e) => {
          e.preventDefault();
          const v = text.trim();
          if (!v) return;
          const repo = v.includes("/") ? parseRepo(v) : null;
          const r = await create.run(() => api.create(repo ? { repo } : { name: v }));
          if (r) {
            setText("");
            invalidate("projects");
          }
        }}
      >
        <input className="input grow" placeholder="owner/name, or a project name" value={text} onChange={(e) => setText(e.target.value)} aria-label="New project" />
        <button type="submit" className="btn primary" disabled={create.pending || !text.trim()}>
          Add project
        </button>
      </form>
      <ErrorNote>{create.error}</ErrorNote>
      <Loaded r={list} what="Projects">
        {(d) =>
          d.projects.length ? (
            <div className="table">
              {d.projects.map((p) => (
                <Link key={p.id} to={`/app/projects/${p.id}`} className="table-row">
                  <span className="grow ellipsis">
                    <strong>{p.name}</strong>
                    {p.repo && (
                      <span className="muted">
                        {" "}
                        {p.repo.owner}/{p.repo.name}
                      </span>
                    )}
                  </span>
                  {p.workingCount > 0 && <span className="tag busy">{p.workingCount} working</span>}
                  <span className="muted small cell-agent">
                    {p.threadCount} {say("thread", "chat")}{p.threadCount === 1 ? "" : "s"}
                  </span>
                  <span className="muted small cell-time">{ago(p.lastActiveAt)}</span>
                </Link>
              ))}
            </div>
          ) : (
            <Empty title="No projects yet">{say("Add a repository above, or start a thread in one.", "Add a repository above, or start a chat in one.")}</Empty>
          )
        }
      </Loaded>
    </Page>
  );
}
