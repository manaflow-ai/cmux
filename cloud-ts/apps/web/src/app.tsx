import { useEffect, useMemo, useReducer, useRef, useState } from "react";
import type { AgentKind, FromControl, MachineInfo, StoredEvent, ThreadInfo, ToControl } from "@cloud-ts/protocol";

// One socket for everything: thread list, machine list, the open thread's stream, terminals.
// Opening a thread is a `sub` on the already-open socket: snapshot + live tail in one message.

type State = {
  threads: Record<string, ThreadInfo>;
  machines: Record<string, MachineInfo>;
  events: Record<string, StoredEvent[]>;
  loadMs: Record<string, number>;
};
type Action = { m: FromControl; at: number };

const subAt = new Map<string, number>();

function reduce(s: State, { m, at }: Action): State {
  switch (m.op) {
    case "thread":
      return { ...s, threads: { ...s.threads, [m.thread.id]: m.thread } };
    case "machine":
      return { ...s, machines: { ...s.machines, [m.machine.id]: m.machine } };
    case "snapshot": {
      const t0 = subAt.get(m.threadId);
      const prev = s.events[m.threadId] ?? [];
      const last = prev[prev.length - 1]?.seq ?? 0;
      const merged = [...prev, ...m.events.filter((e) => e.seq > last)];
      return {
        ...s,
        threads: { ...s.threads, [m.threadId]: m.thread },
        events: { ...s.events, [m.threadId]: merged },
        loadMs: t0 ? { ...s.loadMs, [m.threadId]: Math.round(at - t0) } : s.loadMs,
      };
    }
    case "event": {
      const prev = s.events[m.threadId] ?? [];
      return { ...s, events: { ...s.events, [m.threadId]: [...prev, m.e] } };
    }
    default:
      return s;
  }
}

function useLive() {
  const [state, dispatch] = useReducer(reduce, { threads: {}, machines: {}, events: {}, loadMs: {} });
  const ws = useRef<WebSocket | null>(null);
  const queue = useRef<string[]>([]);
  const termSinks = useRef(new Map<string, (d: string) => void>());
  useEffect(() => {
    let closed = false;
    const open = () => {
      const sock = new WebSocket(`${location.origin.replace(/^http/, "ws")}/v1/live${location.search}`);
      ws.current = sock;
      sock.onopen = () => {
        sock.send(JSON.stringify({ op: "sub", threadId: "*" } satisfies ToControl));
        for (const q of queue.current.splice(0)) sock.send(q);
      };
      sock.onmessage = (e) => {
        const m = JSON.parse(e.data) as FromControl;
        if (m.op === "term.data") return termSinks.current.get(m.termId)?.(fromB64(m.data));
        dispatch({ m, at: performance.now() });
      };
      sock.onclose = () => !closed && setTimeout(open, 300);
    };
    open();
    void fetch(`/v1/threads${location.search}`)
      .then((r) => r.json())
      .then((j: { threads: ThreadInfo[] }) => j.threads.forEach((thread) => dispatch({ m: { op: "thread", thread }, at: 0 })));
    void fetch(`/v1/machines${location.search}`)
      .then((r) => r.json())
      .then((j: { machines: MachineInfo[] }) => j.machines.forEach((machine) => dispatch({ m: { op: "machine", machine }, at: 0 })));
    return () => {
      closed = true;
      ws.current?.close();
    };
  }, []);
  const send = (m: ToControl) => {
    if (m.op === "sub") subAt.set(m.threadId, performance.now());
    const s = JSON.stringify(m);
    if (ws.current?.readyState === WebSocket.OPEN) ws.current.send(s);
    else queue.current.push(s);
  };
  return { state, send, termSinks: termSinks.current };
}

export function App() {
  const { state, send, termSinks } = useLive();
  const [sel, setSel] = useState<string | null>(() => location.pathname.match(/^\/t\/(.+)$/)?.[1] ?? null);
  const [agent, setAgent] = useState<AgentKind>("echo");
  const [draft, setDraft] = useState("");
  const [term, setTerm] = useState<{ machineId: string; termId: string } | null>(null);

  useEffect(() => {
    if (!sel) return;
    const last = state.events[sel]?.at(-1)?.seq ?? 0;
    send({ op: "sub", threadId: sel, since: last });
    history.replaceState(null, "", `/t/${sel}${location.search}`);
    return () => send({ op: "unsub", threadId: sel });
  }, [sel]);

  const threads = useMemo(() => Object.values(state.threads).sort((a, b) => b.createdAt - a.createdAt), [state.threads]);
  const machines = Object.values(state.machines).filter((m) => m.state !== "deleted");
  const thread = sel ? state.threads[sel] : null;
  const events = sel ? compactView(state.events[sel] ?? []) : [];

  async function submit() {
    const text = draft.trim();
    if (!text) return;
    setDraft("");
    if (thread) return send({ op: "prompt", threadId: thread.id, text });
    const r = await fetch(`/v1/threads${location.search}`, { method: "POST", body: JSON.stringify({ prompt: text, agent }) });
    const j = (await r.json()) as { thread: ThreadInfo };
    setSel(j.thread.id);
  }

  return (
    <div className="app">
      <div className="side">
        <button onClick={() => setSel(null)} style={{ width: "100%" }}>
          New thread
        </button>
        <h3>Threads</h3>
        {threads.map((t) => (
          <div key={t.id} className={`row ${t.id === sel ? "sel" : ""}`} onClick={() => setSel(t.id)}>
            {t.title}
            <small>{t.status}</small>
          </div>
        ))}
        <h3>Machines</h3>
        {machines.map((m) => (
          <div key={m.id} className="row" title={m.id}>
            {m.name}
            <small>
              {m.size} · {m.pooled ? "spare" : m.state}
            </small>
            {!m.pooled && m.state === "ready" && (
              <button style={{ marginLeft: 6, padding: "0 6px" }} onClick={() => setTerm({ machineId: m.id, termId: `t${Date.now()}` })}>
                ›_
              </button>
            )}
          </div>
        ))}
      </div>
      <div className="main">
        {thread && (
          <div className="marks">
            {thread.agent} · {thread.marks.path ?? "…"} · {Object.entries(thread.marks).filter(([k]) => k !== "path").map(([k, v]) => `${k}=${v}`).join(" ")}
            {state.loadMs[thread.id] !== undefined && ` · chat load ${state.loadMs[thread.id]}ms`}
          </div>
        )}
        <div className="log">
          {!thread && <p style={{ color: "var(--muted)" }}>Start a thread. It opens on a warm spare machine with its agent already running.</p>}
          {events.map((e) => (
            <EventView key={e.seq} e={e} onPermission={(rid, oid) => send({ op: "permission", threadId: thread!.id, requestId: rid, optionId: oid })} />
          ))}
        </div>
        {term && <Terminal {...term} send={send} sinks={termSinks} onClose={() => setTerm(null)} />}
        <div className="composer">
          {!thread && (
            <select value={agent} onChange={(e) => setAgent(e.target.value as AgentKind)}>
              <option value="echo">echo</option>
              <option value="claude">claude</option>
              <option value="codex">codex</option>
            </select>
          )}
          <textarea
            rows={2}
            value={draft}
            placeholder={thread ? "Reply…" : "What should the agent do?"}
            onChange={(e) => setDraft(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === "Enter" && !e.shiftKey) {
                e.preventDefault();
                void submit();
              }
            }}
          />
          {thread?.status === "working" ? <button onClick={() => send({ op: "cancel", threadId: thread.id })}>Stop</button> : <button onClick={() => void submit()}>Send</button>}
        </div>
      </div>
    </div>
  );
}

function compactView(events: StoredEvent[]): StoredEvent[] {
  const out: StoredEvent[] = [];
  for (const e of events) {
    const last = out[out.length - 1];
    if (last && (e.ev.t === "text" || e.ev.t === "thinking") && last.ev.t === e.ev.t) out[out.length - 1] = { ...e, ev: { t: e.ev.t, text: last.ev.text + e.ev.text } };
    else if (e.ev.t === "status") continue;
    else out.push(e);
  }
  return out;
}

function EventView({ e, onPermission }: { e: StoredEvent; onPermission: (rid: string, oid: string) => void }) {
  const ev = e.ev;
  switch (ev.t) {
    case "user":
    case "text":
    case "thinking":
      return <div className={`ev ${ev.t}`}>{ev.text}</div>;
    case "tool":
      return <div className="ev tool">⚙ {ev.title} · {ev.status}</div>;
    case "permission":
      return (
        <div className="ev">
          {ev.title}{" "}
          {ev.options.map((o) => (
            <button key={o.id} onClick={() => onPermission(ev.id, o.id)}>
              {o.label}
            </button>
          ))}
        </div>
      );
    case "error":
      return <div className="ev error">{ev.message}</div>;
    case "turn_end":
      return null;
    default:
      return null;
  }
}

function Terminal(p: { machineId: string; termId: string; send: (m: ToControl) => void; sinks: Map<string, (d: string) => void>; onClose: () => void }) {
  const [out, setOut] = useState("");
  const [line, setLine] = useState("");
  useEffect(() => {
    p.sinks.set(p.termId, (d) => setOut((o) => (o + d).slice(-20000)));
    p.send({ op: "term.open", machineId: p.machineId, termId: p.termId, cols: 120, rows: 30 });
    return () => {
      p.sinks.delete(p.termId);
      p.send({ op: "term.close", termId: p.termId });
    };
  }, [p.termId]);
  // A plain line terminal until a VT renderer is wired in (parity item: terminals).
  return (
    <div style={{ borderTop: "1px solid var(--line)" }}>
      <pre className="term">{out.replace(/\x1b\[[0-9;?]*[A-Za-z]/g, "")}</pre>
      <input
        style={{ width: "100%", font: "12px ui-monospace, monospace", boxSizing: "border-box" }}
        value={line}
        onChange={(e) => setLine(e.target.value)}
        onKeyDown={(e) => {
          if (e.key === "Enter") {
            p.send({ op: "term.input", termId: p.termId, data: toB64(`${line}\n`) });
            setLine("");
          }
          if (e.key === "Escape") p.onClose();
        }}
        placeholder="command, Enter to run, Esc to close"
      />
    </div>
  );
}

// UTF-8 safe base64 for terminal bytes (btoa/atob only take Latin-1).
const dec = new TextDecoder();
function fromB64(b64: string): string {
  return dec.decode(Uint8Array.from(atob(b64), (c) => c.charCodeAt(0)), { stream: true });
}
function toB64(s: string): string {
  return btoa(String.fromCharCode(...new TextEncoder().encode(s)));
}
