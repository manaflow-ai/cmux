import { useState } from "react";
import { type MachineSize, SIZES } from "@cloud-ts/protocol";
import { invalidate, useResource } from "../api/http.ts";
import * as api from "../api/machines.ts";
import { SIZE_CHOICES } from "../catalog.ts";
import { HOSTED, say } from "../mode.ts";
import { machineWords } from "../refusal.ts";
import { Link, navigate } from "../router.tsx";
import { useLists } from "../store.ts";
import { dateTime, Dot, Empty, ErrorNote, Page, Section, Unavailable, useAction, useSlots } from "../ui.tsx";
import { MachineActions } from "./machines.tsx";
import { ThreadTable } from "./threads.tsx";

export default function MachinePage({ params }: { params: Record<string, string> }) {
  const id = params.id!;
  const lists = useLists();
  const m = lists.machines[id];
  const slots = useSlots();
  const [termOpen, setTermOpen] = useState(false);
  const [made, setMade] = useState<{ id: string; at: number }[]>([]);
  const snaps = useResource(`machines.snapshots.${id}`, () => api.snapshots(id), 10_000);
  const snap = useAction();
  const edit = useAction();
  const [name, setName] = useState<string | null>(null);

  if (!m) {
    return (
      <Page title="Machine">
        <Empty title={lists.loaded ? "This machine is not here" : "Loading machine"}>
          {lists.loaded && (
            <>
              It may have been deleted. <Link to="/app/machines">All machines</Link>
            </>
          )}
        </Empty>
      </Page>
    );
  }

  const threads = Object.values(lists.threads)
    .filter((t) => t.machineId === id)
    .sort((a, b) => b.createdAt - a.createdAt);
  const spec = SIZES[m.size];
  const linked = m.state === "ready" || m.state === "busy";

  return (
    <Page
      title={m.name}
      wide
      description={
        <>
          <Dot status={m.state} label /> · {m.size.toUpperCase()} · {spec.vcpu} vCPU, {spec.memGiB} GB memory, {spec.diskGiB} GB disk
        </>
      }
      actions={
        <>
          <Link className="btn" to={`/?machine=${m.id}`}>
            {say("New thread here", "New chat here")}
          </Link>
          <button
            type="button"
            className="btn"
            disabled={snap.pending}
            title="A new machine with a copy of this one's disk"
            onClick={async () => {
              const r = await snap.run(() => api.fork(id));
              if (r) navigate(`/app/machines/${r.machine.id}`);
            }}
          >
            Fork
          </button>
          <MachineActions m={m} onDeleted={() => navigate("/app/machines")} />
        </>
      }
    >
      <Section title="Details">
        <dl className="props">
          <dt>State</dt>
          <dd>{m.pooled ? "warm spare" : HOSTED ? machineWords(m.state) : m.state}</dd>
          <dt>Created</dt>
          <dd>{dateTime(m.createdAt)}</dd>
          <dt>Last active</dt>
          <dd>{dateTime(m.lastActiveAt)}</dd>
          <dt>{say("Idle pause", "Sleeps")}</dt>
          <dd>{m.keep ? "Never (kept running)" : m.idlePauseMs ? `After ${Math.round(m.idlePauseMs / 60_000)} min idle` : "After the default idle time"}</dd>
          {m.ttlAt ? (
            <>
              <dt>Deleted on</dt>
              <dd>{dateTime(m.ttlAt)}</dd>
            </>
          ) : null}
          {m.environmentId ? (
            <>
              <dt>Environment</dt>
              <dd>{m.environmentId}</dd>
            </>
          ) : null}
        </dl>
        <form
          className="toolbar"
          onSubmit={async (e) => {
            e.preventDefault();
            if (name?.trim() && (await edit.run(() => api.update(id, { name: name.trim() })))) setName(null);
          }}
        >
          <input className="input grow" value={name ?? m.name} onChange={(e) => setName(e.target.value)} aria-label="Name" />
          <button type="submit" className="btn" disabled={edit.pending || name === null || name.trim() === m.name}>
            Rename
          </button>
          {!HOSTED && <select className="input" value={m.size} disabled={edit.pending} aria-label="Resize" onChange={(e) => void edit.run(() => api.resize(id, e.target.value as MachineSize))}>
            {SIZE_CHOICES.map((s) => (
              <option key={s.value} value={s.value}>
                {s.label} · {s.hint}
              </option>
            ))}
          </select>}
          {!HOSTED && <label className="check">
            <input type="checkbox" checked={!!m.keep} disabled={edit.pending} onChange={(e) => void edit.run(() => api.update(id, { keep: e.target.checked }))} />
            Keep running
          </label>}
        </form>
        <ErrorNote>{edit.error}</ErrorNote>
      </Section>

      <Section
        title="Terminals"
        description="A shell on the machine."
        actions={
          <button type="button" className="btn" disabled={!linked || termOpen} title={linked ? undefined : "Resume the machine first"} onClick={() => setTermOpen(true)}>
            Open terminal
          </button>
        }
      >
        {/* Terminal mount point: the component comes from the slots set in app.tsx. It has a tab per terminal on the machine. */}
        {termOpen && linked && (
          <div className="panel">
            <slots.Terminal machineId={id} onClose={() => setTermOpen(false)} />
          </div>
        )}
        {!(termOpen && linked) && <div className="muted small">{linked ? "No terminal open." : "The machine is not running."}</div>}
      </Section>

      {slots.Files && (
        <Section title="Files">
          <div className="panel">
            <slots.Files machineId={id} />
          </div>
        </Section>
      )}

      <Section
        title="Snapshots"
        description="A copy of the machine's disk at a moment. A new machine can start from one."
        actions={
          <button
            type="button"
            className="btn"
            disabled={snap.pending}
            onClick={async () => {
              const r = await snap.run(() => api.snapshot(id));
              if (r) {
                setMade((x) => [{ id: r.snapshotId, at: Date.now() }, ...x]);
                invalidate(`machines.snapshots.${id}`);
              }
            }}
          >
            {snap.pending ? "Taking snapshot…" : "Take snapshot"}
          </button>
        }
      >
        <ErrorNote>{snap.error}</ErrorNote>
        {snaps.data ? (
          snaps.data.snapshots.length ? (
            <div className="table">
              {snaps.data.snapshots.map((s) => (
                <div key={s.id} className="table-row static">
                  <span className="grow ellipsis">{s.name || s.id}</span>
                  <span className="muted small">{dateTime(s.createdAt)}</span>
                  <button type="button" className="btn sm" disabled={snap.pending} onClick={async () => {
                    // A new machine beside this one (`restore` would replace this machine instead).
                    const r = await snap.run(() => api.fromSnapshot(s.id));
                    if (r) navigate(`/app/machines/${r.machine.id}`);
                  }}>
                    New machine from this
                  </button>
                  <button type="button" className="btn sm" disabled={snap.pending} title={say("Puts this machine's disk back to the snapshot. The machine gets a new id; its threads stay in the list.", "Puts this machine's disk back to the snapshot. Its chats stay in the list.")} onClick={async () => {
                    if (!window.confirm(`Restore ${m.name} to this snapshot? Everything on its disk since then is lost.`)) return;
                    const r = await snap.run(() => api.restore(id, s.id));
                    if (r) navigate(`/app/machines/${r.machine.id}`, { replace: true });
                  }}>
                    Restore
                  </button>
                  <button type="button" className="btn sm ghost" disabled={snap.pending} onClick={async () => {
                    if (await snap.run(() => api.deleteSnapshot(s.id))) invalidate(`machines.snapshots.${id}`);
                  }}>
                    Delete
                  </button>
                </div>
              ))}
            </div>
          ) : (
            <div className="muted small">No snapshots yet.</div>
          )
        ) : snaps.unavailable ? (
          <>
            {made.length > 0 && (
              <div className="table">
                {made.map((s) => (
                  <div key={s.id} className="table-row static">
                    <span className="grow ellipsis">{s.id}</span>
                    <span className="muted small">taken {dateTime(s.at)}</span>
                  </div>
                ))}
              </div>
            )}
            <Unavailable what="The snapshot list">You can take a snapshot now; listing, restoring and deleting them appear once the server supports it.</Unavailable>
          </>
        ) : (
          <ErrorNote>{snaps.error}</ErrorNote>
        )}
      </Section>

      <Section title={say("Threads on this machine", "Chats on this machine")}>{threads.length ? <ThreadTable threads={threads} /> : <div className="muted small">None yet.</div>}</Section>
    </Page>
  );
}
