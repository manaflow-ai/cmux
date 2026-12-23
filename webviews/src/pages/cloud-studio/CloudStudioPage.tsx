import { useEffect, useRef, useState } from "react";
import type { PageClient } from "../shared/pageClient";

type StudioRow = { kind: string; text: string; label?: string; choices?: string[]; id?: string };
type StudioQuestion = { id: string; text: string; choices: string[] };
type StudioState = {
  workspace: string;
  agent: string;
  model: string;
  effort: string;
  draft: string;
  rows: StudioRow[];
  pending: boolean;
  online: boolean;
  status: string;
  retryable: boolean;
  question?: StudioQuestion;
};

const EMPTY: StudioState = {
  workspace: "Cloud workspace",
  agent: "Codex",
  model: "",
  effort: "",
  draft: "",
  rows: [],
  pending: false,
  online: false,
  status: "Connecting to Cloud…",
  retryable: false,
};

const OP = "cmux.cloudStudio.";

export function CloudStudioPage({ client }: { client: PageClient | null }) {
  const [state, setState] = useState<StudioState>(EMPTY);
  const [draft, setDraft] = useState("");
  const [answer, setAnswer] = useState("");
  const focused = useRef(false);

  useEffect(() => {
    if (!client) return;
    let alive = true;
    let unsubscribe: (() => void) | undefined;
    void client
      .subscribe<StudioState>(`${OP}state`, (next) => {
        if (!alive) return;
        setState(next);
        if (!focused.current) setDraft(next.draft);
      })
      .then((cancel) => {
        unsubscribe = cancel;
      })
      .catch(() => undefined);
    return () => {
      alive = false;
      unsubscribe?.();
    };
  }, [client]);

  const call = (op: string, params: Record<string, unknown> = {}) => {
    void client?.call(`${OP}${op}`, params).catch(() => undefined);
  };

  const send = () => {
    if (!draft.trim() || state.pending) return;
    call("submit");
    setDraft("");
  };

  return (
    <div className="nt-screen cloud-studio-screen" data-template="composer">
      <header className="cloud-studio-header">
        <div className="cloud-studio-title">{state.workspace}</div>
        <div className="cloud-studio-actions">
          <button
            type="button"
            className="cloud-studio-icon"
            title="Open terminal"
            onClick={() => call("openTerminal")}
          >
            ⌘
          </button>
          <button
            type="button"
            className="cloud-studio-icon"
            title="Open workspace port"
            onClick={() => call("openBrowser")}
          >
            ◉
          </button>
          <button type="button" className="cloud-studio-icon" title="Workspace options" onClick={() => call("options")}>
            ···
          </button>
        </div>
      </header>
      <section className="cloud-studio-transcript" aria-live="polite">
        {state.rows.length === 0 && !state.pending ? (
          <div className="cloud-studio-empty">
            <h1>What should we work on?</h1>
            <p>Your message stays on this Mac until you send it.</p>
          </div>
        ) : (
          state.rows.map((row, index) => (
            <article className={`cloud-studio-row cloud-studio-row-${row.kind}`} key={`${row.id ?? row.kind}-${index}`}>
              {row.label && <div className="cloud-studio-row-label">{row.label}</div>}
              <div className="cloud-studio-row-text">{row.text}</div>
            </article>
          ))
        )}
      </section>
      {state.question && (
        <section className="cloud-studio-question" aria-label="Question from the agent">
          <div>{state.question.text}</div>
          <div className="cloud-studio-question-actions">
            {state.question.choices.map((choice) => (
              <button
                type="button"
                key={choice}
                onClick={() => call("answer", { id: state.question?.id, text: choice })}
              >
                {choice}
              </button>
            ))}
            {state.question.choices.length === 0 && (
              <form
                onSubmit={(event) => {
                  event.preventDefault();
                  if (answer.trim()) call("answer", { id: state.question?.id, text: answer.trim() });
                }}
              >
                <input value={answer} onChange={(event) => setAnswer(event.target.value)} placeholder="Your reply" />
                <button type="submit">Reply</button>
              </form>
            )}
          </div>
        </section>
      )}
      <div className="nt-composer cloud-studio-composer">
        <div className="nt-box nt-composer-surface cloud-studio-box">
          <div className="nt-input cloud-studio-input">
            <textarea
              className="nt-field"
              value={draft}
              placeholder={`Message ${state.agent}…`}
              onFocus={() => {
                focused.current = true;
              }}
              onBlur={() => {
                focused.current = false;
              }}
              onChange={(event) => {
                setDraft(event.target.value);
                call("draft", { text: event.target.value });
              }}
              onKeyDown={(event) => {
                if (event.key === "Enter" && !event.shiftKey) {
                  event.preventDefault();
                  send();
                }
              }}
              aria-label="Message"
            />
          </div>
          <div className="cloud-studio-footer">
            <select
              value={state.agent}
              disabled={state.pending}
              aria-label="Agent"
              onChange={(event) => call("agent", { agent: event.target.value })}
            >
              {["Codex", "Claude Code", "OpenCode", "Pi", "Antigravity"].map((agent) => (
                <option key={agent}>{agent}</option>
              ))}
            </select>
            <button type="button" className="cloud-studio-quiet" onClick={() => call("model")}>
              {state.model || "Default model"}
            </button>
            <span className="cloud-studio-status">{state.status}</span>
            <button
              type="button"
              className="cloud-studio-send"
              disabled={!state.online || (!draft.trim() && !state.pending && !state.retryable)}
              onClick={() => (state.retryable ? call("retry") : state.pending ? call("cancel") : send())}
            >
              {state.pending ? "Stop" : state.retryable ? "Retry" : "↑"}
            </button>
          </div>
        </div>
      </div>
    </div>
  );
}
