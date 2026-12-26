import { memo, type ReactNode, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import type { QuestionField, ThreadInfo, Usage } from "@cloud-ts/protocol";
import { projects } from "../api/features.ts";
import * as github from "../api/github.ts";
import * as harnesses from "../api/harnesses.ts";
import { invalidate, useResource } from "../api/http.ts";
import { EFFORTS, harnessName, labelOf, MODES } from "../catalog.ts";
import { Composer } from "../composer.tsx";
import { diffStat, type FileDiff, rowsOf } from "../diff.ts";
import { Markdown, safeHref } from "../markdown.tsx";
import { HOSTED, say } from "../mode.ts";
import { machineWords } from "../refusal.ts";
import { Link, navigate } from "../router.tsx";
import { store, useLists, useThreadView } from "../store.ts";
import { type Attachment, isStarting, type Item, startSteps } from "../transcript.ts";
import { Dot, Empty, ErrorNote, num, RefusalNote, useAction, useSlots } from "../ui.tsx";

// The chat view. It paints whatever this browser already has for the thread, subscribes with
// `since`, and then only the last block re-renders as tokens arrive.

export default function ThreadPage({ params }: { params: Record<string, string> }) {
  const lists = useLists();
  const s = store();
  const id = s.resolve(params.id!);
  const thread = lists.threads[id];
  const view = useThreadView(id);
  const slots = useSlots();
  const [panel, setPanel] = useState<"terminal" | "files" | null>(null);
  // The same answer the new-thread page keeps: harness names, and what each one can take.
  // The hosted app asks about this chat's machine only: there, asking about none readies a new one.
  const about = HOSTED ? thread?.machineId : "";
  const reported = useResource(about === undefined || about === null ? null : `harnesses:${about}`, () => harnesses.list(about || undefined), 30_000);
  const harness = reported.data?.harnesses.find((h) => h.id === thread?.agent);

  // A thread made in this session gets its server id a moment later; the address follows.
  useEffect(() => {
    if (id !== params.id) navigate(`/t/${id}`, { replace: true });
  }, [id, params.id]);

  useEffect(() => {
    s.open(id);
    return () => s.close(id);
  }, [id, s]);

  useEffect(() => {
    document.title = `${thread?.title ?? say("Thread", "Chat")} · ${say("cmux cloud", "cmux")}`;
  }, [thread?.title]);

  useEffect(() => setPanel(null), [id]);

  const machine = thread?.machineId ? lists.machines[thread.machineId] : undefined;
  const busy = view.busy;
  // The server's list decides. A copy this browser kept (of a deleted thread, or one another account opened here) does not.
  const missing = !thread && lists.loaded && view.loaded === false && (!view.items.length || view.fromCache);
  useEffect(() => {
    if (missing && view.fromCache) store().forget(id);
  }, [missing, view.fromCache, id]);

  if (missing) {
    return (
      <div className="page">
        <div className="page-inner">
          <Empty title={say("This thread is not here", "This chat is not here")}>
            {say("It may have been deleted, or it belongs to another team.", "It may have been deleted, or it is in another team, or it is private to somebody else.")}{" "}
            <Link to="/app/threads">{say("All threads", "All chats")}</Link>
          </Empty>
        </div>
      </div>
    );
  }

  return (
    <div className="chat">
      <header className="chat-head">
        <div className="chat-title">
          {thread && <Dot status={thread.status} />}
          <h1 title={thread?.title}>{thread?.title ?? say("Thread", "Chat")}</h1>
        </div>
        <div className="chat-meta">
          {thread && (
            <>
              {slots.Share && <slots.Share key={thread.id} thread={thread} />}
              <span className="tag">{harnessName(reported.data?.harnesses, thread.agent)}</span>
              <ConfigPickers thread={thread} onChange={(patch) => s.configure(id, patch)} />
              {thread.repo && (
                <span className="tag">
                  {thread.repo.owner}/{thread.repo.name}
                  {thread.repo.ref ? `#${thread.repo.ref}` : ""}
                </span>
              )}
              <ProjectPicker thread={thread} />
              {machine && (
                <Link className="tag link" to={`/app/machines/${machine.id}`}>
                  {machine.name} · {HOSTED ? machineWords(machine.state) : machine.state}
                </Link>
              )}
            </>
          )}
          {machine && (
            <>
              <button type="button" className={`btn sm${panel === "terminal" ? " on" : ""}`} onClick={() => setPanel(panel === "terminal" ? null : "terminal")}>
                Terminal
              </button>
              {slots.Files && (
                <button type="button" className={`btn sm${panel === "files" ? " on" : ""}`} onClick={() => setPanel(panel === "files" ? null : "files")}>
                  Files
                </button>
              )}
            </>
          )}
        </div>
      </header>

      <Timeline
        key={id}
        items={view.items}
        working={view.working}
        thread={thread}
        loading={!view.loaded && !view.items.length && !id.startsWith("local_")}
        onAnswer={(rid, oid) => s.answer(id, rid, oid)}
        onQuestion={(rid, action, content) => s.answerQuestion(id, rid, action, content)}
        footer={
          thread && (
            <div className="chat-foot muted small">
              {!HOSTED && thread.marks.path && <span>start: {thread.marks.path}</span>}
              {!HOSTED && thread.marks.first_text !== undefined && <span>first answer {Math.round(thread.marks.first_text)} ms</span>}
              {usageText(thread.usage) && <span className="usage">{usageText(thread.usage)}</span>}
              {!HOSTED && view.loadMs !== undefined && (
                <span>
                  loaded in {view.loadMs} ms{view.fromCache ? " (shown from this browser first)" : ""}
                </span>
              )}
            </div>
          )
        }
      />

      {/* Terminal and files mount here; the components come from the slots set in app.tsx. */}
      {panel === "terminal" && machine && (
        <div className="chat-panel">
          <slots.Terminal machineId={machine.id} cwd={thread?.cwd} onClose={() => setPanel(null)} />
        </div>
      )}
      {panel === "files" && machine && slots.Files && (
        <div className="chat-panel">
          <slots.Files machineId={machine.id} cwd={thread?.cwd} />
        </div>
      )}

      <div className="chat-dock">
        {thread?.repo && !id.startsWith("local_") && <GithubCard thread={thread} />}
        {view.queue.length > 0 && (
          <div className="queue" aria-label="Queued messages">
            {/* The server's queue (its latest `queue` event), then what waits here for the agent to exist. */}
            {view.queue.map((q, i) => (
              <div key={q.id || `${i}:${q.text}`} className="queued">
                <span className="muted small">{q.held ? "Waiting" : i === 0 ? "Next" : "Queued"}</span>
                <span className="queued-text">{q.text.replace(/<attachment[\s\S]*?<\/attachment>\s*/g, "[file] ")}</span>
                {!q.held && (
                  <button
                    type="button"
                    className="btn ghost sm"
                    onClick={() => {
                      s.unqueue(id, q.id);
                      s.steer(id, q.text);
                    }}
                    title="Send this into the running turn now"
                  >
                    Send now
                  </button>
                )}
                <button type="button" className="btn ghost sm" onClick={() => s.unqueue(id, q.id)} aria-label="Remove queued message">
                  ×
                </button>
              </div>
            ))}
          </div>
        )}
        {HOSTED && machine?.state === "paused" && <p className="muted small dock-note">The machine is asleep. It wakes when you send a message.</p>}
        <Composer
          placeholder={busy ? "Queue a follow-up, or steer with Cmd/Ctrl+Enter" : "Reply"}
          busy={busy}
          autoFocus={!HOSTED || !matchMedia("(pointer: coarse)").matches}
          draftKey={id.startsWith("local_") ? undefined : id}
          commands={view.commands}
          images={harness?.caps?.images}
          onSend={(text, how, content) => (how === "steer" ? s.steer(id, text, content) : s.prompt(id, text, false, content))}
          onStop={view.working ? () => s.cancel(id) : undefined}
        />
      </div>
    </div>
  );
}

/** Context in use and the last turn's tokens, as the harness reports them (`usage` events, kept on the thread). */
export function usageText(u: Usage | null | undefined): string {
  if (!u) return "";
  const parts: string[] = [];
  if (u.used !== undefined) parts.push(u.size ? `context ${num(u.used)} of ${num(u.size)} (${Math.round((u.used / u.size) * 100)}%)` : `context ${num(u.used)}`);
  const t = u.turn;
  if (t && (t.input !== undefined || t.output !== undefined)) parts.push(`last turn ${num(t.input ?? 0)} in, ${num(t.output ?? 0)} out`);
  else if (t?.total !== undefined) parts.push(`last turn ${num(t.total)} tokens`);
  if (u.cost) parts.push(`${u.cost.amount.toFixed(u.cost.amount < 1 ? 4 : 2)} ${u.cost.currency}`);
  return parts.join(" · ");
}

/**
 * GitHub access for a thread in a repository. Shown only when something needs doing or is worth
 * knowing: no credential serves the repository (connect the GitHub App as primary, or explicitly
 * opt in to a repo-scoped proxy with your own login for this thread), or an opted-in login is active.
 */
function GithubCard({ thread }: { thread: ThreadInfo }) {
  const st = useResource(`github.thread.${thread.id}`, () => github.threadStatus(thread.id), 30_000);
  const act = useAction();
  const d = st.data;
  if (!d || (!d.needs && d.githubLogin !== "carried")) return null;
  const reload = () => invalidate(`github.thread.${thread.id}`);
  if (d.githubLogin === "carried") {
    return (
      <div className="gh-card">
        <span className="small">
          This thread is opted in to proxy {d.repo} through your Mac GitHub login{d.githubUser ? ` (${d.githubUser})` : ""}. Scoped to this repository only — your token never leaves your Mac.
        </span>
        <button
          type="button"
          className="btn sm ghost"
          disabled={act.pending}
          onClick={async () => {
            if (await act.run(() => github.forgetLogin(thread.id))) reload();
          }}
        >
          Stop using it
        </button>
        <ErrorNote>{act.error}</ErrorNote>
      </div>
    );
  }
  return (
    <div className="gh-card" role="group" aria-label="GitHub access">
      <div className="small">
        {d.needs === "not_connected"
          ? `Your team has not connected the cmux GitHub App, so the agent cannot push to ${d.repo} or read it if it is private.`
          : HOSTED
            ? `The agent cannot use ${d.repo} on GitHub now.`
          : d.needs === "not_configured"
            ? "GitHub App is not set up on this server."
            : `The connected cmux GitHub App cannot reach ${d.repo}.`}
      </div>
      {HOSTED && <div className="muted small">Connect GitHub in the cmux app on your Mac, under Settings.</div>}
      {!HOSTED && d.needs !== "not_configured" && (
        <div className="gh-card-primary">
          <Link className="btn sm primary" to="/app/integrations">
            Connect GitHub App
          </Link>
          <span className="muted small">
            Recommended — scoped to selected repos; short-lived tokens never touch the Cloud VM.
          </span>
        </div>
      )}
      {!HOSTED && <div className="small muted">
        Or enable the opt-in repo-scoped Mac GitHub proxy (<code>cloud.useMyGitHubLogin</code>) in cmux Settings on your Mac — your GitHub token never leaves your Mac.
      </div>}
      <ErrorNote>{act.error}</ErrorNote>
    </div>
  );
}

function ProjectPicker({ thread }: { thread: ThreadInfo }) {
  const list = useResource("projects", projects.list);
  if (!list.data?.projects.length || thread.id.startsWith("local_")) return null;
  return (
    <select
      className="tag select"
      value={thread.projectId ?? ""}
      aria-label="Project"
      onChange={async (e) => {
        await projects.moveThread(thread.id, e.target.value || null);
        invalidate("projects");
      }}
    >
      <option value="">No project</option>
      {list.data.projects.map((p) => (
        <option key={p.id} value={p.id}>
          {p.name}
        </option>
      ))}
    </select>
  );
}

/**
 * Model, effort and mode. Pickers once the harness has reported its choices
 * (`thread.options`, from its `config` events); a change goes out as the `config` op and the
 * harness's answer comes back on the thread. Before that, what was asked for, as plain tags.
 */
export function ConfigPickers({ thread, onChange }: { thread: Pick<ThreadInfo, "id" | "options" | "model" | "effort" | "mode">; onChange: (patch: { model?: string; effort?: string; mode?: string }) => void }) {
  const o = thread.options;
  const local = thread.id.startsWith("local_");
  const pick = (key: "model" | "effort" | "mode", label: string, current: string | null | undefined, list: { id: string; name: string }[] | undefined, suffix = "") => {
    if (!list?.length || local) return null;
    return (
      <select className="tag select" value={current ?? ""} aria-label={label} title={label} onChange={(e) => e.target.value && onChange({ [key]: e.target.value })}>
        {!list.some((c) => c.id === current) && <option value="">{current || label}</option>}
        {list.map((c) => (
          <option key={c.id} value={c.id}>
            {c.name || c.id}
            {suffix}
          </option>
        ))}
      </select>
    );
  };
  return (
    <>
      {pick("model", "Model", o?.model ?? thread.model, o?.models) ?? (thread.model && <span className="tag">{thread.model}</span>)}
      {pick("effort", "Effort", o?.effort ?? thread.effort, o?.efforts, " effort") ?? (thread.effort && <span className="tag">{labelOf(EFFORTS, thread.effort)} effort</span>)}
      {pick("mode", "Mode", o?.mode ?? thread.mode, o?.modes) ?? (thread.mode && thread.mode !== "default" && <span className="tag">{labelOf(MODES, thread.mode)}</span>)}
    </>
  );
}

// ---------- the transcript ----------

type OnQuestion = (requestId: string, action: "accept" | "decline" | "cancel", content?: Record<string, unknown>) => void;

export function Timeline(p: {
  items: Item[];
  working: boolean;
  thread: ThreadInfo | undefined;
  loading: boolean;
  /** Absent for somebody else's chat: its creator answers. */
  onAnswer?: (requestId: string, optionId: string) => void;
  onQuestion?: OnQuestion;
  /** Where a yes can only be given somewhere else: the words that say where. A no can be given here. */
  yesElsewhere?: string;
  footer: ReactNode;
}) {
  const scroller = useRef<HTMLDivElement>(null);
  const stick = useRef(true);
  const onAnswer = useRef(p.onAnswer);
  onAnswer.current = p.onAnswer;
  const answer = useMemo(() => (rid: string, oid: string) => onAnswer.current?.(rid, oid), []);
  const onQuestion = useRef(p.onQuestion);
  onQuestion.current = p.onQuestion;
  const question = useMemo<OnQuestion>(() => (rid, action, content) => onQuestion.current?.(rid, action, content), []);

  // Follow the stream while the reader is at the bottom; leave them alone once they scroll up.
  useLayoutEffect(() => {
    const el = scroller.current;
    if (el && stick.current) el.scrollTop = el.scrollHeight;
  });

  // When the transcript is first on screen, for measurements (`performance.getEntriesByName`).
  const painted = useRef(false);
  useEffect(() => {
    if (painted.current || !p.items.length) return;
    painted.current = true;
    requestAnimationFrame(() => performance.mark("cloud-ts:history-paint"));
  }, [p.items.length]);

  const last = p.items[p.items.length - 1];
  const starting = p.thread ? isStarting(p.thread) && p.items.some((i) => i.k === "user") : false;
  return (
    <div
      className="chat-scroll"
      ref={scroller}
      onScroll={(e) => {
        const el = e.currentTarget;
        stick.current = el.scrollHeight - el.scrollTop - el.clientHeight < 80;
      }}
    >
      <div className="chat-col">
        {p.loading && <div className="skeleton" aria-busy="true" />}
        {p.items.map((it, i) => (
          <ItemView key={it.key} item={it} live={p.working && i === p.items.length - 1} owned={!!p.onAnswer} yesElsewhere={p.yesElsewhere} onAnswer={answer} onQuestion={question} />
        ))}
        {p.thread && starting && <StartProgress thread={p.thread} />}
        {p.working && !starting && last?.k !== "text" && last?.k !== "thinking" && last?.k !== "permission" && last?.k !== "question" && (
          <div className="working muted small" aria-live="polite">
            <i className="pulse" /> Working
          </div>
        )}
        {p.footer}
      </div>
    </div>
  );
}

const HOSTED_STEPS: Record<string, string> = { thread: "Chat created", machine: "Machine found", link: "Machine running", agent: "Agent started", answer: "First answer" };

function StartProgress({ thread }: { thread: ThreadInfo }) {
  const steps = startSteps(thread, !thread.id.startsWith("local_"));
  return (
    <ol className="start" aria-label="Starting">
      {steps.map((s) => (
        <li key={s.id} className={s.state}>
          <i className={s.state === "active" ? "pulse" : "dot"} />
          <span>{HOSTED ? HOSTED_STEPS[s.id] : s.label}</span>
          {!HOSTED && s.ms !== undefined && s.ms > 0 && <span className="muted small">{s.ms < 10 ? s.ms.toFixed(1) : Math.round(s.ms)} ms</span>}
        </li>
      ))}
    </ol>
  );
}

const TOOL_MARK: Record<string, string> = { pending: "○", running: "◐", done: "✓", failed: "✕" };

const OUTCOMES: Record<string, string> = { accept: "Answered", decline: "Declined", cancel: "Dismissed" };

/** The answer as text: option labels for a choice, the value itself otherwise. */
function answerText(f: QuestionField, v: unknown): string {
  const label = (x: unknown) => f.options?.find((o) => o.value === x)?.label ?? String(x);
  if (v === undefined || v === null || v === "") return "";
  if (Array.isArray(v)) return v.map(label).join(", ");
  return typeof v === "boolean" ? (v ? "Yes" : "No") : label(v);
}

/**
 * An ask-user question: one control per field (`QuestionField.kind`), answered with the
 * values by field key. A question that is only a link (`url`) has no fields to fill.
 */
function QuestionCard({ item, yesElsewhere, onQuestion }: { item: Extract<Item, { k: "question" }>; yesElsewhere?: string; onQuestion: OnQuestion }) {
  const [values, setValues] = useState<Record<string, unknown>>({});
  const closed = item.outcome !== undefined || item.stale;
  const set = (key: string, v: unknown) => setValues((prev) => ({ ...prev, [key]: v }));
  const empty = (f: QuestionField) => {
    const v = values[f.key];
    return v === undefined || v === "" || (Array.isArray(v) && !v.length);
  };
  const content = () => {
    const out: Record<string, unknown> = {};
    for (const f of item.fields) {
      if (f.kind === "boolean") out[f.key] = values[f.key] === true;
      else if (!empty(f)) out[f.key] = values[f.key];
    }
    return out;
  };
  return (
    <div className={`ask${closed ? " closed" : ""}`} role={closed ? undefined : "group"} aria-label="Question">
      <div className="card-label">Question</div>
      {item.message && <div className="ask-title">{item.message}</div>}
      {item.url && safeHref(item.url) && (
        <p className="small">
          <a href={safeHref(item.url)!} target="_blank" rel="noreferrer noopener">
            {item.url}
          </a>
        </p>
      )}
      {closed ? (
        <div className="muted small">
          {item.outcome ? (OUTCOMES[item.outcome] ?? item.outcome) : "No longer waiting"}
          {item.outcome === "accept" &&
            item.values &&
            item.fields
              .map((f) => [f, answerText(f, item.values![f.key])] as const)
              .filter(([, text]) => text)
              .map(([f, text]) => (
                <div key={f.key}>
                  {f.title ?? f.key}: {text}
                </div>
              ))}
        </div>
      ) : (
        <form
          className="form"
          onSubmit={(e) => {
            e.preventDefault();
            onQuestion(item.id, "accept", content());
          }}
        >
          <fieldset className="ask-fields" disabled={!!yesElsewhere}>
            {item.fields.map((f) => (
              <FieldInput key={f.key} field={f} value={values[f.key]} onChange={(v) => set(f.key, v)} />
            ))}
          </fieldset>
          {yesElsewhere && <div className="muted small">{yesElsewhere}</div>}
          <div className="ask-options">
            <button type="submit" className="btn sm primary" disabled={!!yesElsewhere || item.fields.some((f) => f.required && f.kind !== "boolean" && empty(f))}>
              {item.fields.length ? "Answer" : "Done"}
            </button>
            <button type="button" className="btn sm" onClick={() => onQuestion(item.id, "decline")}>
              Decline
            </button>
            {!yesElsewhere && (
              <button type="button" className="btn ghost sm" onClick={() => onQuestion(item.id, "cancel")}>
                Dismiss
              </button>
            )}
          </div>
        </form>
      )}
    </div>
  );
}

function FieldInput({ field: f, value, onChange }: { field: QuestionField; value: unknown; onChange: (v: unknown) => void }) {
  const title = f.title ?? f.key;
  const picked = Array.isArray(value) ? (value as string[]) : [];
  return (
    <fieldset className="ask-field">
      <legend className="small">
        {title}
        {f.required ? " *" : ""}
      </legend>
      {f.description && <div className="muted small">{f.description}</div>}
      {f.kind === "boolean" ? (
        <label className="small">
          <input type="checkbox" checked={value === true} onChange={(e) => onChange(e.target.checked)} /> Yes
        </label>
      ) : f.kind === "number" ? (
        <input className="input sm" type="number" aria-label={title} value={typeof value === "number" ? value : ""} onChange={(e) => onChange(e.target.value === "" ? undefined : Number(e.target.value))} />
      ) : (f.kind === "select" || f.kind === "multiselect") && f.options?.length ? (
        f.options.map((o) => (
          <label key={o.value} className="small ask-choice" title={o.description}>
            {f.kind === "select" ? (
              <input type="radio" name={f.key} checked={value === o.value} onChange={() => onChange(o.value)} />
            ) : (
              <input type="checkbox" checked={picked.includes(o.value)} onChange={(e) => onChange(e.target.checked ? [...picked, o.value] : picked.filter((x) => x !== o.value))} />
            )}{" "}
            {o.label}
            {o.description && <span className="muted"> · {o.description}</span>}
          </label>
        ))
      ) : (
        <input className="input sm" aria-label={title} value={typeof value === "string" ? value : ""} onChange={(e) => onChange(e.target.value)} />
      )}
    </fieldset>
  );
}

function SentBy({ id }: { id: string }) {
  const Person = useSlots().Person;
  return Person ? (
    <div className="card-label muted">
      <Person id={id} />
    </div>
  ) : null;
}

const ItemView = memo(function ItemView({ item, live, owned, yesElsewhere, onAnswer, onQuestion }: { item: Item; live: boolean; owned: boolean; yesElsewhere?: string; onAnswer: (rid: string, oid: string) => void; onQuestion: OnQuestion }) {
  switch (item.k) {
    case "user":
      return (
        <div className={`msg user${item.pending ? " pending" : ""}`}>
          {item.by && <SentBy id={item.by} />}
          {item.attachments.length > 0 && <Attachments files={item.attachments} />}
          {item.text && <div className="user-text">{item.text}</div>}
        </div>
      );
    case "text":
      return (
        <div className="msg assistant">
          <Markdown text={item.text} />
        </div>
      );
    case "thinking":
      return (
        <details className="thinking" open={live || undefined}>
          <summary>{live ? "Thinking…" : "Thought"}</summary>
          <div className="thinking-body">{item.text}</div>
        </details>
      );
    case "tool": {
      const stats = item.diffs.map((d) => diffStat(rowsOf(d)));
      const add = stats.reduce((n, s) => n + s.add, 0);
      const del = stats.reduce((n, s) => n + s.del, 0);
      const has = !!item.input || !!item.output || !!item.term || item.diffs.length > 0;
      return (
        <details className={`tool ${item.status}`} open={item.diffs.length > 0 && item.diffs.length <= 2 ? true : undefined}>
          <summary className={has ? "" : "flat"}>
            <span className={`tool-mark ${item.status}`} title={item.status}>
              {TOOL_MARK[item.status]}
            </span>
            {item.kind && <span className="tool-kind">{item.kind}</span>}
            <span className="tool-title">{item.title}</span>
            {item.exit !== undefined && item.exit !== null && item.exit !== 0 && <span className="small del-text">exit {item.exit}</span>}
            {(add > 0 || del > 0) && (
              <span className="small">
                <span className="add-text">+{add}</span> <span className="del-text">−{del}</span>
              </span>
            )}
          </summary>
          {has && (
            <div className="tool-body">
              {item.input && <pre className="tool-input">{item.input}</pre>}
              {item.diffs.map((d, i) => (
                <DiffView key={i} diff={d} />
              ))}
              {item.term && <pre className="tool-output term">{item.term}</pre>}
              {item.output && item.output !== item.term?.trimEnd() && <pre className="tool-output">{item.output}</pre>}
            </div>
          )}
        </details>
      );
    }
    case "plan":
      return (
        <div className="plan">
          <div className="card-label">Plan</div>
          <ul>
            {item.entries.map((e, i) => (
              <li key={i} className={e.status}>
                <span className="plan-mark">{e.status === "completed" ? "✓" : e.status === "in_progress" ? "◐" : "○"}</span>
                <span>{e.content}</span>
              </li>
            ))}
          </ul>
        </div>
      );
    case "permission": {
      const chosen = item.options.find((o) => o.id === item.answered);
      const closed = item.answered !== undefined || item.stale;
      return (
        <div className={`ask${closed ? " closed" : ""}`} role={closed ? undefined : "group"} aria-label="Permission">
          <div className="card-label">{owned ? "Needs your approval" : "Needs approval"}</div>
          <div className="ask-title">{item.title}</div>
          {!closed && item.diffs?.map((d, i) => <DiffView key={i} diff={d} />)}
          {!closed && !item.diffs?.length && item.input && <pre className="tool-input">{item.input}</pre>}
          {closed ? (
            <div className="muted small">{chosen ? `Answered: ${chosen.label}` : item.answered !== undefined ? "Answered" : "No longer waiting"}</div>
          ) : !owned ? (
            <div className="muted small">Waiting for the owner</div>
          ) : (
            <>
              {yesElsewhere && <div className="muted small">{yesElsewhere}</div>}
              <div className="ask-options">
                {item.options.map((o, i) => (
                  <button
                    key={o.id}
                    type="button"
                    className={`btn sm${i === 0 ? " primary" : ""}`}
                    title={o.description}
                    disabled={!!yesElsewhere && !o.kind?.startsWith("reject")}
                    onClick={() => onAnswer(item.id, o.id)}
                  >
                    {o.label}
                  </button>
                ))}
              </div>
            </>
          )}
        </div>
      );
    }
    case "question":
      if (!owned)
        return (
          <div className={`ask${item.outcome || item.stale ? " closed" : ""}`}>
            <div className="card-label">Question</div>
            <div className="ask-title">{item.message}</div>
            <div className="muted small">{item.outcome ? (OUTCOMES[item.outcome] ?? item.outcome) : item.stale ? "No longer waiting" : "Waiting for the owner"}</div>
          </div>
        );
      return <QuestionCard item={item} yesElsewhere={yesElsewhere} onQuestion={onQuestion} />;
    case "attachment":
      return item.file.url && item.file.mime?.startsWith("image/") ? <img className="attached-image" src={item.file.url} alt={item.file.name} /> : <Attachments files={[item.file]} />;
    case "error":
      return HOSTED ? (
        <RefusalNote code={item.code} message={item.message} />
      ) : (
        <div className="note error" role="alert">
          {item.message}
        </div>
      );
    case "note":
      return <div className="note">{item.text}</div>;
    case "stop":
      return <div className="stop muted small">{item.stop === "cancelled" ? "Stopped" : `Turn ended: ${item.stop.replace(/_/g, " ")}`}</div>;
  }
});

function Attachments({ files }: { files: Attachment[] }) {
  return (
    <div className="chips">
      {files.map((f, i) =>
        f.url && f.mime?.startsWith("image/") ? (
          <a key={i} href={f.url} target="_blank" rel="noreferrer noopener" title={f.name}>
            <img className="attached-image" src={f.url} alt={f.name} />
          </a>
        ) : f.text ? (
          <details key={i} className="chip file">
            <summary>{f.name}</summary>
            <pre>{f.text}</pre>
          </details>
        ) : f.url ? (
          <a key={i} className="chip" href={f.url} download={f.name}>
            {f.name}
          </a>
        ) : (
          <span key={i} className="chip">
            {f.name}
          </span>
        ),
      )}
    </div>
  );
}

const MAX_DIFF_ROWS = 400;

export function DiffView({ diff }: { diff: FileDiff }) {
  const rows = useMemo(() => rowsOf(diff), [diff]);
  const [all, setAll] = useState(false);
  const shown = all ? rows : rows.slice(0, MAX_DIFF_ROWS);
  return (
    <div className="diff">
      {diff.path && <div className="diff-path">{diff.path}</div>}
      <div className="diff-rows">
        {shown.map((r, i) =>
          r.t === "hunk" ? (
            <div key={i} className="diff-row hunk">
              <span className="ln" />
              <span className="ln" />
              <code>{r.text || "⋯"}</code>
            </div>
          ) : (
            <div key={i} className={`diff-row ${r.t}`}>
              <span className="ln">{r.a ?? ""}</span>
              <span className="ln">{r.b ?? ""}</span>
              <code>
                {r.t === "add" ? "+" : r.t === "del" ? "−" : " "}
                {r.text}
              </code>
            </div>
          ),
        )}
      </div>
      {rows.length > shown.length && (
        <button type="button" className="btn ghost sm" onClick={() => setAll(true)}>
          Show {rows.length - shown.length} more lines
        </button>
      )}
    </div>
  );
}
