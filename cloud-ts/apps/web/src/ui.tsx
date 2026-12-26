import type { ThreadInfo } from "@cloud-ts/protocol";
import { type ComponentType, createContext, type ReactNode, useContext, useEffect, useState } from "react";
import type { Resource, Result } from "./api/http.ts";
import type { Choice } from "./catalog.ts";
import { HOSTED, say } from "./mode.ts";
import { machineWords, PLANS_URL, refusalWords } from "./refusal.ts";
import { Link } from "./router.tsx";

// Shared pieces every page uses: the page frame, sections, states for "nothing here",
// "not on this server" and errors, status dots, and time and number formats.

// ---------- slots: components another workstream supplies ----------

/** The machine's terminals (the terminals feature: its own socket, binary frames). The component owns its PTYs. */
export type TerminalProps = { machineId: string; cwd?: string | null; onClose: () => void };
export type FilesProps = { machineId: string; cwd?: string | null };
export type Slots = { Terminal: ComponentType<TerminalProps>; Files: ComponentType<FilesProps> | null; /** Who can see the chat (the hosted app). */ Share?: ComponentType<{ thread: ThreadInfo }>; /** A name for a teammate who sent a prompt. */ Person?: ComponentType<{ id: string }> };
export const SlotsContext = createContext<Slots | null>(null);
export const useSlots = () => useContext(SlotsContext)!;

// ---------- page frame ----------

export function Page(p: { title: string; description?: ReactNode; actions?: ReactNode; wide?: boolean; children: ReactNode }) {
  useEffect(() => {
    document.title = `${p.title} · ${say("cmux cloud", "cmux")}`;
  }, [p.title]);
  return (
    <div className="page">
      <div className={`page-inner${p.wide ? " wide" : ""}`}>
        <header className="page-head">
          <div>
            <h1>{p.title}</h1>
            {p.description && <p className="muted">{p.description}</p>}
          </div>
          {p.actions && <div className="row-gap">{p.actions}</div>}
        </header>
        {p.children}
      </div>
    </div>
  );
}

export function Section(p: { title: string; description?: ReactNode; actions?: ReactNode; children: ReactNode }) {
  return (
    <section className="section">
      <div className="section-head">
        <div>
          <h2>{p.title}</h2>
          {p.description && <p className="muted">{p.description}</p>}
        </div>
        {p.actions && <div className="row-gap">{p.actions}</div>}
      </div>
      {p.children}
    </section>
  );
}

export function Empty(p: { title: string; children?: ReactNode }) {
  return (
    <div className="empty">
      <strong>{p.title}</strong>
      {p.children && <div className="muted">{p.children}</div>}
    </div>
  );
}

/** A page area whose routes are not on this server (its workstream is not merged or not enabled). */
export function Unavailable(p: { what: string; children?: ReactNode }) {
  return (
    <div className="empty" data-unavailable>
      <strong>{p.what} is not available on this server</strong>
      <div className="muted">{p.children ?? "It appears here once the server supports it."}</div>
    </div>
  );
}

export function ErrorNote({ children }: { children: ReactNode }) {
  return children ? (
    <div className="note error" role="alert">
      {children}
    </div>
  ) : null;
}

/** Loading, unavailable and error states for a resource; children render once there is data. */
export function Loaded<T>(p: { r: Resource<T>; what: string; unavailable?: ReactNode; children: (data: T) => ReactNode }) {
  if (p.r.data !== undefined) return <>{p.children(p.r.data)}</>;
  if (p.r.unavailable) return <Unavailable what={p.what}>{p.unavailable}</Unavailable>;
  if (p.r.error) return <ErrorNote>{p.r.error}</ErrorNote>;
  return <div className="skeleton" aria-busy="true" />;
}

/** Runs a mutation and keeps its pending and error state. */
export function useAction() {
  const [pending, setPending] = useState(false);
  const [error, setError] = useState<string | null>(null);
  async function run<T>(f: () => Promise<Result<T>>): Promise<T | undefined> {
    setPending(true);
    setError(null);
    const r = await f();
    setPending(false);
    if (r.ok) return r.data;
    const known = HOSTED ? refusalWords(r.code) : undefined;
    setError(r.unavailable ? "This server does not support that yet." : known ? `${known.title}. ${known.body}` : r.error);
    return undefined;
  }
  return { pending, error, run, clear: () => setError(null) };
}

/** Why Cloud refused, and where to do something about it. An unknown code keeps the server's message. */
export function RefusalNote({ code, message }: { code?: string; message: ReactNode }) {
  const known = refusalWords(code);
  if (!known) return <ErrorNote>{message}</ErrorNote>;
  return (
    <div className="note refusal" role="alert">
      <strong>{known.title}</strong>
      <span className="muted">{known.body}</span>
      {known.to === "plans" && (
        <a className="btn sm" href={PLANS_URL} target="_blank" rel="noreferrer noopener">
          See plans
        </a>
      )}
      {known.to === "machines" && (
        <Link className="btn sm" to="/app/machines">
          Show machines
        </Link>
      )}
    </div>
  );
}

// ---------- small things ----------

export function Pick<T extends string>(p: { label: string; value: T; choices: Choice<T>[]; onChange: (v: T) => void; disabled?: boolean; title?: string }) {
  return (
    <label className="pick" title={p.title ?? p.choices.find((c) => c.value === p.value)?.hint}>
      <span>{p.label}</span>
      <select value={p.value} disabled={p.disabled} onChange={(e) => p.onChange(e.target.value as T)}>
        {p.choices.map((c) => (
          <option key={c.value} value={c.value} disabled={c.off}>
            {c.label}
          </option>
        ))}
      </select>
    </label>
  );
}

const TONES: Record<string, string> = {
  working: "busy",
  starting: "busy",
  creating: "busy",
  booting: "busy",
  resuming: "busy",
  pausing: "busy",
  building: "busy",
  busy: "busy",
  ready: "ok",
  idle: "idle",
  paused: "idle",
  new: "idle",
  error: "bad",
  failed: "bad",
  deleted: "bad",
};

export function Dot({ status, label }: { status: string; label?: boolean }) {
  const tone = TONES[status] ?? "idle";
  return (
    <span className={`status ${tone}`} title={status}>
      <i className="dot" />
      {label && <span>{HOSTED ? machineWords(status) : status}</span>}
    </span>
  );
}

export function ago(ts: number, nowMs = Date.now()): string {
  const s = Math.max(0, Math.round((nowMs - ts) / 1000));
  if (s < 45) return "now";
  if (s < 3600) return `${Math.round(s / 60)}m`;
  if (s < 86_400) return `${Math.round(s / 3600)}h`;
  if (s < 86_400 * 14) return `${Math.round(s / 86_400)}d`;
  return new Date(ts).toLocaleDateString(undefined, { month: "short", day: "numeric" });
}

export function dateTime(ts: number): string {
  return new Date(ts).toLocaleString(undefined, { month: "short", day: "numeric", hour: "numeric", minute: "2-digit" });
}

export function num(n: number): string {
  if (n >= 1e9) return `${(n / 1e9).toFixed(1)}B`;
  if (n >= 1e6) return `${(n / 1e6).toFixed(1)}M`;
  if (n >= 1e4) return `${Math.round(n / 1e3)}k`;
  return n.toLocaleString();
}

export function Field(p: { label: string; hint?: ReactNode; children: ReactNode }) {
  return (
    <label className="field">
      <span className="field-label">{p.label}</span>
      {p.children}
      {p.hint && <span className="muted small">{p.hint}</span>}
    </label>
  );
}

export function Tabs<T extends string>(p: { tabs: { id: T; label: string }[]; value: T; onChange: (t: T) => void }) {
  return (
    <div className="tabs" role="tablist">
      {p.tabs.map((t) => (
        <button key={t.id} type="button" role="tab" aria-selected={t.id === p.value} className={t.id === p.value ? "on" : ""} onClick={() => p.onChange(t.id)}>
          {t.label}
        </button>
      ))}
    </div>
  );
}
