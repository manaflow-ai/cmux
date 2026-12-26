import { useState } from "react";
import type { MachineInfo, MachineSize } from "@cloud-ts/protocol";
import * as api from "../api/machines.ts";
import { sizeChoices, sizeFor, startRefusal, useCapabilities } from "../api/capabilities.ts";
import { HOSTED, say } from "../mode.ts";
import { machineWords } from "../refusal.ts";
import { Link, navigate } from "../router.tsx";
import { useLists } from "../store.ts";
import { ago, Dot, Empty, ErrorNote, Page, RefusalNote, Section, useAction } from "../ui.tsx";

export function MachineActions({ m, onDeleted }: { m: MachineInfo; onDeleted?: () => void }) {
  const act = useAction();
  const [confirm, setConfirm] = useState(false);
  const canPause = m.state === "ready" || m.state === "busy";
  return (
    <span className="row-gap" onClick={(e) => e.preventDefault()}>
      {canPause && (
        <button type="button" className="btn sm" disabled={act.pending} onClick={() => void act.run(() => api.action(m.id, "pause"))}>
          Pause
        </button>
      )}
      {m.state === "paused" && (
        <button type="button" className="btn sm" disabled={act.pending} onClick={() => void act.run(() => api.action(m.id, "resume"))}>
          Resume
        </button>
      )}
      {confirm ? (
        <>
          <button
            type="button"
            className="btn sm danger"
            disabled={act.pending}
            onClick={async () => {
              if (await act.run(() => api.action(m.id, "delete"))) onDeleted?.();
            }}
          >
            Delete machine and its files
          </button>
          <button type="button" className="btn sm ghost" onClick={() => setConfirm(false)}>
            Keep
          </button>
        </>
      ) : (
        <button type="button" className="btn sm ghost" onClick={() => setConfirm(true)}>
          Delete
        </button>
      )}
      {act.error && <span className="small bad-text">{act.error}</span>}
    </span>
  );
}

export default function MachinesPage() {
  const lists = useLists();
  const caps = useCapabilities().data;
  const [picked, setSize] = useState<MachineSize>("sm");
  const size = sizeFor(caps, picked);
  const held = caps?.plan.machines;
  const [name, setName] = useState("");
  const create = useAction();
  const all = Object.values(lists.machines).filter((m) => m.state !== "deleted");
  const mine = all.filter((m) => !m.pooled).sort((a, b) => b.lastActiveAt - a.lastActiveAt);
  const spares = all.filter((m) => m.pooled);
  const threadsOn = (id: string) => Object.values(lists.threads).filter((t) => t.machineId === id).length;
  return (
    <Page title="Machines" description="The computers your agents run on. A machine pauses by itself when idle and resumes when it is needed." wide>
      <Section title="Your machines" description={held ? `${held.held} of the plan's ${held.max} machines are in use. A machine that is asleep counts too.` : undefined}>
        {mine.length ? (
          <div className="table">
            {mine.map((m) => (
              <Link key={m.id} to={`/app/machines/${m.id}`} className="table-row">
                <Dot status={m.state} />
                <span className="grow ellipsis">{m.name}</span>
                <span className="tag">{m.size.toUpperCase()}</span>
                <span className="muted small cell-status">{HOSTED ? machineWords(m.state) : m.state}</span>
                <span className="muted small cell-agent">
                  {threadsOn(m.id)} {say("thread", "chat")}{threadsOn(m.id) === 1 ? "" : "s"}
                </span>
                <span className="muted small cell-time" title="Last active">
                  {ago(m.lastActiveAt)}
                </span>
                <MachineActions m={m} />
              </Link>
            ))}
          </div>
        ) : (
          <Empty title={lists.loaded ? "No machines yet" : "Loading machines"}>{say("A thread", "A chat")} makes its own machine. You can also make one here and open a terminal on it.</Empty>
        )}
      </Section>

      <Section title="New machine">
        {startRefusal(caps) && <RefusalNote code={startRefusal(caps)} message="" />}
        <form
          className="toolbar"
          onSubmit={async (e) => {
            e.preventDefault();
            const r = await create.run(() => api.create(size, name.trim() || undefined));
            if (r) {
              setName("");
              navigate(`/app/machines/${r.machine.id}`);
            }
          }}
        >
          <input className="input grow" placeholder="Name (optional)" value={name} onChange={(e) => setName(e.target.value)} aria-label="Machine name" />
          <select className="input" value={size} onChange={(e) => setSize(e.target.value as MachineSize)} aria-label="Size">
            {sizeChoices(caps).map((s) => (
              <option key={s.value} value={s.value} disabled={s.off}>
                {s.label} · {s.hint}
              </option>
            ))}
          </select>
          <button type="submit" className="btn primary" disabled={create.pending || !!startRefusal(caps)}>
            Create
          </button>
        </form>
        <ErrorNote>{create.error}</ErrorNote>
      </Section>

      {/* Shared spares belong to no team until claimed, so a team's members do not see them: the section shows only what this caller can see. */}
      {spares.length > 0 && (
        <Section title="Warm spares" description="Booted machines with an agent already running, kept ready so a new thread starts at once.">
          <div className="table">
            {spares.map((m) => (
              <div key={m.id} className="table-row static">
                <Dot status={m.state} />
                <span className="grow">{m.name}</span>
                <span className="tag">{m.size.toUpperCase()}</span>
                <span className="muted small cell-status">{m.state === "ready" ? "ready" : m.state}</span>
              </div>
            ))}
          </div>
        </Section>
      )}
    </Page>
  );
}
