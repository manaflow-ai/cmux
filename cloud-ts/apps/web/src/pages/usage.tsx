import { useMemo, useState } from "react";
import type { ThreadInfo } from "@cloud-ts/protocol";
import { useResource } from "../api/http.ts";
import * as api from "../api/usage.ts";
import { HARNESSES } from "../catalog.ts";
import { Link } from "../router.tsx";
import { useLists } from "../store.ts";
import { Loaded, num, Page, Section } from "../ui.tsx";

// Usage: model tokens from the model route's records (when the server has them), and counts
// this page can always show from the thread and machine lists.

/** Threads per day for the last `days` days, oldest first. */
export function threadsPerDay(threads: ThreadInfo[], days: number, now = Date.now()): { day: string; label: string; count: number }[] {
  const start = new Date(now);
  start.setHours(0, 0, 0, 0);
  const out = Array.from({ length: days }, (_, i) => {
    const d = new Date(start.getTime());
    d.setDate(d.getDate() - (days - 1 - i));
    return { day: d.toDateString(), label: d.toLocaleDateString(undefined, { month: "short", day: "numeric" }), count: 0 };
  });
  const index = new Map(out.map((o, i) => [o.day, i]));
  for (const t of threads) {
    const i = index.get(new Date(t.createdAt).toDateString());
    if (i !== undefined) out[i]!.count++;
  }
  return out;
}

function Bars({ data, unit }: { data: { label: string; value: number }[]; unit: string }) {
  const max = Math.max(1, ...data.map((d) => d.value));
  return (
    <div className="bars" role="img" aria-label={`${unit} per day`}>
      {data.map((d, i) => (
        <div key={i} className="bar" title={`${d.label}: ${num(d.value)} ${unit}`}>
          <i style={{ height: `${Math.max(d.value ? 3 : 0, (d.value / max) * 100)}%` }} />
          {(i === 0 || i === data.length - 1 || data.length <= 14) && <span>{d.label}</span>}
        </div>
      ))}
    </div>
  );
}

function Stat({ label, value }: { label: string; value: string }) {
  return (
    <div className="stat">
      <div className="stat-value">{value}</div>
      <div className="muted small">{label}</div>
    </div>
  );
}

export default function UsagePage() {
  const [days, setDays] = useState(30);
  const lists = useLists();
  const usage = useResource(`usage.${days}`, () => api.usage(days), 30_000);
  const threads = useMemo(() => Object.values(lists.threads), [lists.threads]);
  const since = Date.now() - days * 86_400_000;
  const recent = threads.filter((t) => t.createdAt >= since);
  const perDay = useMemo(() => threadsPerDay(threads, Math.min(days, 30)), [threads, days]);
  const byAgent = HARNESSES.map((h) => ({ label: h.label, n: recent.filter((t) => t.agent === h.value).length })).filter((x) => x.n);
  const machines = Object.values(lists.machines).filter((m) => !m.pooled && m.state !== "deleted");

  return (
    <Page
      title="Usage"
      description="What your team used."
      actions={
        <div className="seg">
          {[7, 30, 90].map((d) => (
            <button key={d} type="button" className={days === d ? "on" : ""} onClick={() => setDays(d)}>
              {d} days
            </button>
          ))}
        </div>
      }
    >
      <Section title="Threads and machines">
        <div className="stats">
          <Stat label={`threads in ${days} days`} value={num(recent.length)} />
          <Stat label="working now" value={num(threads.filter((t) => t.status === "working" || t.status === "starting").length)} />
          <Stat label="machines" value={num(machines.length)} />
          <Stat label="machines running" value={num(machines.filter((m) => m.state === "ready" || m.state === "busy").length)} />
        </div>
        <Bars data={perDay.map((d) => ({ label: d.label, value: d.count }))} unit="threads" />
        {byAgent.length > 0 && (
          <div className="muted small">
            {byAgent.map((a) => `${a.label} ${a.n}`).join(" · ")}
          </div>
        )}
      </Section>

      <Section title="Model usage">
        <Loaded r={usage} what="Model usage" unavailable="Token counts appear here once the server records model requests.">
          {(u) => (
            <>
              <div className="stats">
                <Stat label="requests" value={num(u.totals.requests)} />
                <Stat label="input tokens" value={num(u.totals.inputTokens)} />
                <Stat label="output tokens" value={num(u.totals.outputTokens)} />
                {u.totals.cachedTokens !== undefined && <Stat label="cached tokens" value={num(u.totals.cachedTokens)} />}
                {u.totals.credits !== undefined && <Stat label={u.limit ? `of ${num(u.limit.credits)} credits` : "credits"} value={num(u.totals.credits)} />}
              </div>
              {u.byDay.length > 0 && <Bars data={u.byDay.map((d) => ({ label: d.day.slice(5), value: d.inputTokens + d.outputTokens }))} unit="tokens" />}
              {u.byModel.length > 0 && (
                <div className="table">
                  {u.byModel.map((m) => (
                    <div key={m.model} className="table-row static">
                      <span className="grow ellipsis">{m.model}</span>
                      <span className="muted small">{num(m.requests)} requests</span>
                      <span className="muted small">{num(m.inputTokens)} in</span>
                      <span className="muted small">{num(m.outputTokens)} out</span>
                    </div>
                  ))}
                </div>
              )}
              {!!u.byThread?.length && (
                <div className="table">
                  {u.byThread.slice(0, 20).map((t) => (
                    <Link key={t.threadId} to={`/t/${t.threadId}`} className="table-row">
                      <span className="grow ellipsis">{t.title ?? lists.threads[t.threadId]?.title ?? t.threadId}</span>
                      <span className="muted small">{num(t.inputTokens + t.outputTokens)} tokens</span>
                    </Link>
                  ))}
                </div>
              )}
              {!u.totals.requests && <div className="muted small">No model requests in this period.</div>}
            </>
          )}
        </Loaded>
      </Section>
    </Page>
  );
}
