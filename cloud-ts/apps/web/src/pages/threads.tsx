import { useMemo, useState } from "react";
import type { ThreadInfo } from "@cloud-ts/protocol";
import { searchThreads } from "../search.ts";
import { HARNESSES, labelOf } from "../catalog.ts";
import { Link } from "../router.tsx";
import { useLists } from "../store.ts";
import { ago, Dot, Empty, Page } from "../ui.tsx";

type Filter = "all" | "active" | "idle" | "error";
const FILTERS: { id: Filter; label: string; test: (t: ThreadInfo) => boolean }[] = [
  { id: "all", label: "All", test: () => true },
  { id: "active", label: "Working", test: (t) => t.status === "working" || t.status === "starting" },
  { id: "idle", label: "Idle", test: (t) => t.status === "idle" || t.status === "ready" },
  { id: "error", label: "Errors", test: (t) => t.status === "error" },
];

export function ThreadTable({ threads, machines }: { threads: ThreadInfo[]; machines?: Record<string, { name: string }> }) {
  return (
    <div className="table">
      {threads.map((t) => (
        <Link key={t.id} to={`/t/${t.id}`} className="table-row">
          <Dot status={t.status} />
          <span className="grow ellipsis">{t.title}</span>
          {t.repo && (
            <span className="tag">
              {t.repo.owner}/{t.repo.name}
            </span>
          )}
          <span className="muted small cell-agent">
            {labelOf(HARNESSES, t.agent)}
            {t.model ? ` · ${t.model}` : ""}
          </span>
          {machines && <span className="muted small cell-machine ellipsis">{t.machineId ? (machines[t.machineId]?.name ?? "") : ""}</span>}
          <span className="muted small cell-status">{t.status}</span>
          <span className="muted small cell-time">{ago(t.createdAt)}</span>
        </Link>
      ))}
    </div>
  );
}

export default function ThreadsPage() {
  const lists = useLists();
  const [q, setQ] = useState("");
  const [filter, setFilter] = useState<Filter>("all");
  const all = useMemo(() => Object.values(lists.threads).sort((a, b) => b.createdAt - a.createdAt), [lists.threads]);
  const shown = useMemo(() => searchThreads(all, q).filter(FILTERS.find((f) => f.id === filter)!.test), [all, q, filter]);
  return (
    <Page
      title="Threads"
      description="Every agent run of your team. Search by title, agent, model, repository or status."
      wide
      actions={
        <Link to="/" className="btn primary">
          New thread
        </Link>
      }
    >
      <div className="toolbar">
        <input className="input grow" type="search" placeholder="Search threads" value={q} onChange={(e) => setQ(e.target.value)} autoFocus aria-label="Search threads" />
        <div className="seg">
          {FILTERS.map((f) => (
            <button key={f.id} type="button" className={filter === f.id ? "on" : ""} onClick={() => setFilter(f.id)}>
              {f.label}
              <span className="muted"> {all.filter(f.test).length}</span>
            </button>
          ))}
        </div>
      </div>
      {shown.length ? (
        <ThreadTable threads={shown} machines={lists.machines} />
      ) : (
        <Empty title={all.length ? "No thread matches" : lists.loaded ? "No threads yet" : "Loading threads"}>
          {!all.length && lists.loaded && (
            <>
              Start one from <Link to="/">New thread</Link>.
            </>
          )}
        </Empty>
      )}
    </Page>
  );
}
