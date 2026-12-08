import { useState } from "react";
import { Term } from "./Term";
import { approxTokens, formatBytes, formatPct, formatTokens, hitRate, lineCuts, segments, turnLabel } from "./model";
import { useStrings } from "./strings";
import type { TurnPrompt, TurnRow } from "./types";
import { useApi } from "./useApi";

type Props = { turn: string; turns: TurnRow[]; onTurn: (key: string) => void; onZoom: (name: string) => void };

/** What the model saw at one turn: system parts, the view line by line, the new messages. */
export function PromptView({ turn, turns, onTurn, onZoom }: Props) {
  const { data, error, loading } = useApi<TurnPrompt>(`/api/turn?key=${encodeURIComponent(turn)}`);
  const row = turns.find((t) => t.turn === turn);
  const s = useStrings();
  return (
    <section className="prompt" aria-label={s.t("tab.prompt")}>
      <header className="bar">
        <label>
          <Term id="turn">{s.t("term.turn")}</Term>{" "}
          <select value={turn} onChange={(e) => onTurn(e.currentTarget.value)} aria-label={s.t("term.turn")}>
            <option value="now">{s.t("prompt.turnNow")}</option>
            {[...turns].reverse().map((t) => (
              <option key={t.turn} value={t.turn}>
                {turnLabel(t, s.language)}
              </option>
            ))}
          </select>
        </label>
        {data && <Badges prompt={data} />}
      </header>
      {loading && !data && <p className="muted">{s.t("loading")}</p>}
      {error && <p className="error">{error}</p>}
      {data && <PromptBody prompt={data} row={row} onZoom={onZoom} />}
    </section>
  );
}

function Badges({ prompt }: { prompt: TurnPrompt }) {
  const s = useStrings();
  const exact = prompt.exact.view && prompt.exact.system && (prompt.turn === "now" || prompt.exact.messages);
  return (
    <span className="badges">
      <span className={exact ? "badge ok" : "badge warn"}>
        <Term id="exact">{exact ? s.t("term.exact") : s.t("term.notExact")}</Term>
      </span>
      <span className="badge">
        <Term id="layout">{prompt.layout === "cached" ? s.t("term.layoutCached") : s.t("term.layoutBlocks")}</Term>
      </span>
      {prompt.harness && (
        <span className="badge">
          {prompt.harness}
          {prompt.model ? ` · ${prompt.model}` : ""}
        </span>
      )}
    </span>
  );
}

function PromptBody({ prompt, row, onZoom }: { prompt: TurnPrompt; row?: TurnRow; onZoom: (name: string) => void }) {
  const s = useStrings();
  const segs = segments(prompt.blocks);
  const total = segs.reduce((a, s) => a + s.bytes, 0) || 1;
  return (
    <>
      {prompt.note && <p className="note">{prompt.note}</p>}
      <div className="sizebar" aria-hidden="true">
        {segs.map((seg, i) => (
          <span
            key={i}
            className={`seg ${seg.tone}`}
            style={{ width: `${(100 * seg.bytes) / total}%` }}
            title={`${s.t(`segment.${seg.tone}`)}: ${formatBytes(seg.bytes)}`}
          />
        ))}
      </div>
      <ul className="legend">
        {segs.map((seg, i) => (
          <li key={i}>
            <span className={`dot ${seg.tone}`} />{" "}
            {s.f(
              "prompt.legend",
              s.t(`segment.${seg.tone}`),
              formatBytes(seg.bytes),
              formatTokens(approxTokens(seg.bytes)),
            )}
          </li>
        ))}
      </ul>
      {row && <CacheCard row={row} prompt={prompt} />}
      <SystemParts prompt={prompt} />
      <ViewLines prompt={prompt} onZoom={onZoom} />
      {prompt.messages.length > 0 && (
        <details open className="card">
          <summary>
            <h3>{s.f("prompt.newMessages", prompt.messages.length)}</h3>
          </summary>
          {prompt.messages.map((m) => (
            <div key={m.id} className="msg">
              <button className="name" onClick={() => onZoom(`${m.id}+1`)} title={`zoom(${m.id}, 1)`}>
                {m.id}+1
              </button>
              <span className="kind">{m.kind}</span>
              <pre>{m.text}</pre>
            </div>
          ))}
        </details>
      )}
    </>
  );
}

function CacheCard({ row, prompt }: { row: TurnRow; prompt: TurnPrompt }) {
  const u = row.first_usage;
  const unchanged = prompt.view?.unchanged_prefix_bytes;
  const s = useStrings();
  return (
    <div className="card cache">
      <h3>{s.r("prompt.cacheTitle", <Term id="cache">{s.t("term.cache")}</Term>)}</h3>
      {u ? (
        <div className="cachebar" aria-hidden="true">
          {(["cache_read", "cache_write", "input"] as const).map((k) => {
            const all = u.cache_read + u.cache_write + u.input || 1;
            return <span key={k} className={`seg ${k}`} style={{ width: `${(100 * u[k]) / all}%` }} />;
          })}
        </div>
      ) : (
        <p className="muted">{s.t("prompt.noUsage")}</p>
      )}
      {u && (
        <p>
          {s.f(
            "prompt.usage",
            formatTokens(u.cache_read),
            formatTokens(u.cache_write),
            formatTokens(u.input),
            formatPct(hitRate(u)),
          )}
        </p>
      )}
      {unchanged != null && prompt.view && (
        <p>
          {s.r(
            "prompt.unchanged",
            <Term id="unchanged">{s.t("term.unchanged")}</Term>,
            formatBytes(unchanged),
            formatBytes(prompt.view.bytes),
          )}
        </p>
      )}
    </div>
  );
}

function SystemParts({ prompt }: { prompt: TurnPrompt }) {
  const s = useStrings();
  return (
    <details className="card">
      <summary>
        <h3>{s.f("prompt.systemParts", prompt.system_parts.length)}</h3>
      </summary>
      {prompt.system_parts.map((p) => (
        <details key={p.label} className="part">
          <summary title={p.explain}>
            {p.label} <span className="muted">{formatBytes(p.bytes)}</span>
          </summary>
          <p className="muted">{p.explain}</p>
          <pre>{p.text}</pre>
        </details>
      ))}
    </details>
  );
}

function ViewLines({ prompt, onZoom }: { prompt: TurnPrompt; onZoom: (name: string) => void }) {
  const [filter, setFilter] = useState("");
  const s = useStrings();
  const view = prompt.view;
  const lines = prompt.lines ?? [];
  if (!view) return null;
  const cuts = lineCuts(lines, view.marks, view.grid, prompt.blocks, view.unchanged_prefix_bytes);
  const needle = filter.trim().toLowerCase();
  return (
    <div className="card">
      <div className="row">
        <h3>
          {s.r("prompt.viewTitle", lines.length, <Term id="view">{s.t("term.view")}</Term>, formatBytes(view.bytes))}
        </h3>
        <input
          type="search"
          placeholder={s.t("prompt.filter.placeholder")}
          value={filter}
          onChange={(e) => setFilter(e.currentTarget.value)}
          aria-label={s.t("prompt.filter.label")}
        />
      </div>
      <p className="muted">
        {s.r(
          "prompt.viewHelp",
          <Term id="node">{s.t("term.node")}</Term>,
          <Term id="zoom">{s.t("term.zoom")}</Term>,
          <Term id="level">{s.t("term.level")}</Term>,
        )}
      </p>
      <ol className="lines">
        {lines.map((l, i) => {
          if (needle && !l.text.toLowerCase().includes(needle) && !l.name.includes(needle)) return null;
          const c = cuts[i];
          return (
            <li key={l.name} className={c.unchanged ? "line unchanged" : "line"}>
              <button
                className={`name lv${Math.min(l.level, 9)}`}
                onClick={() => onZoom(l.name)}
                title={`zoom(${l.start}, ${l.n}): ${s.f("prompt.lineLevel", l.level)}`}
              >
                {l.name}
              </button>
              <span className={l.built ? "text" : "text placeholder"}>{l.text}</span>
              <span className="size">{l.bytes} B</span>
              {(c.systemEnd || c.marker || c.mark) && (
                <span className="cut" role="note">
                  {c.systemEnd && <Term id="mark">{s.t("prompt.cut.systemEnd")}</Term>}
                  {c.marker && <Term id="marker">{s.t("prompt.cut.marker")}</Term>}
                  {c.mark && !c.systemEnd && <Term id="mark">{s.t("prompt.cut.mark")}</Term>}
                </span>
              )}
              {c.grid && !c.mark && !c.marker && <span className="gridcut" aria-hidden="true" />}
            </li>
          );
        })}
      </ol>
    </div>
  );
}
