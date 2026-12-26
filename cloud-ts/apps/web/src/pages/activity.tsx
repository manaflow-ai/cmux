import { useEffect, useState } from "react";
import { type ActivityItem, type ActivityKind, activity as api } from "../api/features.ts";
import { invalidate, useResource } from "../api/http.ts";
import { say } from "../mode.ts";
import { Link } from "../router.tsx";
import { store } from "../store.ts";
import { Empty, Loaded, Page } from "../ui.tsx";

const KIND: Record<ActivityKind, { label: string; tone: string }> = {
  "thread.created": { label: "Started", tone: "idle" },
  "turn.finished": { label: "Finished a turn", tone: "ok" },
  "turn.cancelled": { label: "Stopped", tone: "idle" },
  "permission.requested": { label: "Needs approval", tone: "busy" },
  "thread.error": { label: "Error", tone: "bad" },
};

export function groupByDay(items: ActivityItem[]): { day: string; items: ActivityItem[] }[] {
  const out: { day: string; items: ActivityItem[] }[] = [];
  for (const it of items) {
    const day = new Date(it.ts).toLocaleDateString(undefined, { weekday: "long", month: "long", day: "numeric" });
    const last = out[out.length - 1];
    if (last?.day === day) last.items.push(it);
    else out.push({ day, items: [it] });
  }
  return out;
}

export default function ActivityPage() {
  const first = useResource("activity", () => api.list());
  const [older, setOlder] = useState<ActivityItem[]>([]);
  const [next, setNext] = useState<number | null | undefined>(undefined);
  const [loading, setLoading] = useState(false);

  // The server nudges when the feed changes; the first page reloads behind what is shown.
  useEffect(() => {
    let timer: ReturnType<typeof setTimeout> | null = null;
    const off = store().onExt("activity", () => {
      timer ??= setTimeout(() => {
        timer = null;
        invalidate("activity");
      }, 400);
    });
    return () => {
      off();
      if (timer) clearTimeout(timer);
    };
  }, []);

  const cursor = next === undefined ? first.data?.nextBefore : next;
  return (
    <Page title="Activity" description={say("What your team's agents did: threads started, turns finished, approvals asked for, errors.", "What your agents did: chats started, turns finished, approvals asked for, errors.")}>
      <Loaded r={first} what="Activity">
        {(d) => {
          const seen = new Set(d.items.map((i) => i.id));
          const items = [...d.items, ...older.filter((i) => !seen.has(i.id))];
          if (!items.length) return <Empty title="Nothing yet">{say("Activity appears here as threads run.", "Activity appears here as chats run.")}</Empty>;
          return (
            <>
              {groupByDay(items).map((g) => (
                <section key={g.day} className="feed-day">
                  <h2>{g.day}</h2>
                  <div className="table">
                    {g.items.map((it) => {
                      const k = KIND[it.kind] ?? { label: it.kind, tone: "idle" };
                      const row = (
                        <>
                          <span className={`status ${k.tone}`}>
                            <i className="dot" />
                          </span>
                          <span className="cell-kind">{k.label}</span>
                          <span className="grow ellipsis">
                            {it.title}
                            {it.detail && <span className="muted"> · {it.detail}</span>}
                          </span>
                          <span className="muted small cell-time">{new Date(it.ts).toLocaleTimeString(undefined, { hour: "numeric", minute: "2-digit" })}</span>
                        </>
                      );
                      return it.threadId ? (
                        <Link key={it.id} to={`/t/${it.threadId}`} className="table-row">
                          {row}
                        </Link>
                      ) : (
                        <div key={it.id} className="table-row static">
                          {row}
                        </div>
                      );
                    })}
                  </div>
                </section>
              ))}
              {cursor && (
                <button
                  type="button"
                  className="btn"
                  disabled={loading}
                  onClick={async () => {
                    setLoading(true);
                    const r = await api.list(cursor);
                    setLoading(false);
                    if (!r.ok) return;
                    setOlder((o) => [...o, ...r.data.items]);
                    setNext(r.data.nextBefore);
                  }}
                >
                  {loading ? "Loading…" : "Show older"}
                </button>
              )}
            </>
          );
        }}
      </Loaded>
    </Page>
  );
}
