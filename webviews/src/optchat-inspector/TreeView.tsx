import { useState } from "react";
import { Term } from "./Term";
import { formatBytes, parseName } from "./model";
import { useStrings } from "./strings";
import type { Level, NodeBrief, NodeDetail, SearchHit, Status } from "./types";
import { useApi } from "./useApi";

type Props = {
  path: string[];
  status?: Status;
  viewParts: string[];
  onFocus: (name: string) => void;
  onReset: () => void;
};

/** The memory tree: zoom panel with breadcrumb, search, date lookup, and one strip per level. */
export function TreeView({ path, status, viewParts, onFocus, onReset }: Props) {
  const focus = path[path.length - 1];
  const s = useStrings();
  return (
    <section className="tree" aria-label={s.t("tab.tree")}>
      <div className="bar">
        <Search onFocus={onFocus} />
        <DateLookup />
      </div>
      <nav className="crumbs" aria-label={s.t("tree.zoomPath")}>
        <button onClick={onReset}>{s.t("tree.crumbRoot")}</button>
        {path.map((name, i) => (
          <span key={name}>
            {" › "}
            {i === path.length - 1 ? <b>{name}</b> : <button onClick={() => onFocus(name)}>{name}</button>}
          </span>
        ))}
        {path.length > 1 && <span className="muted"> {s.f("tree.hops", path.length - 1)}</span>}
      </nav>
      {focus ? (
        <Focus name={focus} onFocus={onFocus} />
      ) : (
        <p className="muted">{s.r("tree.pick", <Term id="view">{s.t("term.view")}</Term>)}</p>
      )}
      {status && status.messages > 0 && <Levels status={status} viewParts={viewParts} path={path} onFocus={onFocus} />}
    </section>
  );
}

function Focus({ name, onFocus }: { name: string; onFocus: (name: string) => void }) {
  const { data, error } = useApi<NodeDetail>(`/api/node?name=${encodeURIComponent(name)}`);
  const s = useStrings();
  if (error) return <p className="error">{error}</p>;
  if (!data) return <p className="muted">{s.t("loading")}</p>;
  return (
    <div className="focus">
      <div className="card">
        <h3>
          <Term id="node">{s.t("term.nodeTitle")}</Term> {data.name}{" "}
          <span className="muted">
            {s.r(
              data.in_view ? "tree.nodeLevelInView" : "tree.nodeLevel",
              <Term id="level">{s.t("term.level")}</Term>,
              data.level,
              data.start,
              data.end - 1,
            )}
          </span>
        </h3>
        <p className="muted">
          {data.n > 1 ? s.f("tree.dateRange", data.date_first ?? "–", data.date_last ?? "–") : data.date_first} ·{" "}
          {data.built ? formatBytes(data.bytes) : s.t("tree.notBuilt")}
          {data.parent && (
            <>
              {" · "}
              <button className="link" onClick={() => onFocus(data.parent!)}>
                {s.f("tree.parent", data.parent)}
              </button>
            </>
          )}
        </p>
        <pre className={data.built ? "" : "placeholder"}>{data.text ?? s.t("tree.notSummarized")}</pre>
      </div>
      <div className="card agent">
        <h4>{s.r("tree.agentGets", <code>{data.zoom.call}</code>)}</h4>
        <pre>{data.zoom.answer}</pre>
      </div>
      {data.children ? (
        <div className="kids">
          {data.children.map((c) => (
            <Child key={c.name} node={c} onFocus={onFocus} />
          ))}
        </div>
      ) : (
        data.message && (
          <div className="card">
            <h4>
              {s.f("tree.messageFull", data.message.id)}{" "}
              <span className="muted">
                ({data.message.kind}, {formatBytes(data.message.bytes)})
              </span>
            </h4>
            <pre>{data.message.text}</pre>
          </div>
        )
      )}
    </div>
  );
}

function Child({ node, onFocus }: { node: NodeBrief; onFocus: (name: string) => void }) {
  const s = useStrings();
  return (
    <div className="card child">
      <div className="row">
        <b>{node.name}</b>
        <button onClick={() => onFocus(node.name)} title={`zoom(${node.start}, ${node.n})`}>
          {node.n === 1 ? s.t("tree.openMessage") : s.t("tree.zoomIn")}
        </button>
      </div>
      <p className={node.built ? "" : "placeholder"}>{node.text ?? s.t("tree.notSummarized")}</p>
    </div>
  );
}

function Levels({
  status,
  viewParts,
  path,
  onFocus,
}: {
  status: Status;
  viewParts: string[];
  path: string[];
  onFocus: (n: string) => void;
}) {
  const top = status.top_level ?? 0;
  const levels = Array.from({ length: top + 1 }, (_, i) => top - i);
  const s = useStrings();
  return (
    <div className="card levels">
      <h3>
        {s.t("tree.levels")} <span className="muted">{s.t("tree.levelsNote")}</span>
      </h3>
      {levels.map((l) => (
        <LevelStrip key={l} level={l} viewParts={viewParts} path={path} onFocus={onFocus} />
      ))}
    </div>
  );
}

const STRIP = 48;

function LevelStrip({
  level,
  viewParts,
  path,
  onFocus,
}: {
  level: number;
  viewParts: string[];
  path: string[];
  onFocus: (n: string) => void;
}) {
  const [from, setFrom] = useState<number | null>(null);
  const url = `/api/level?l=${level}&limit=${STRIP}${from != null ? `&from=${from}` : ""}`;
  const { data } = useApi<Level>(url);
  const inView = new Set(viewParts);
  const onPath = new Set(path);
  const s = useStrings();
  return (
    <div className="strip">
      <span className="lvlabel" title={s.f("tree.stripTitle", 2 ** level)}>
        L{level}
      </span>
      <button
        className="page"
        disabled={!data || data.from === 0}
        onClick={() => setFrom(Math.max(0, (data?.from ?? 0) - STRIP))}
        aria-label={s.t("tree.older")}
      >
        ‹
      </button>
      <div className="cells">
        {data?.nodes.map((n) => (
          <button
            key={n.name}
            className={[
              "cell",
              n.built ? "built" : "unbuilt",
              inView.has(n.name) ? "inview" : "",
              onPath.has(n.name) ? "onpath" : "",
            ].join(" ")}
            title={s.f(
              inView.has(n.name) ? "tree.cellTitleInView" : "tree.cellTitle",
              n.name,
              n.text ?? s.t("tree.notBuilt"),
            )}
            aria-label={n.name}
            onClick={() => onFocus(n.name)}
          />
        ))}
      </div>
      <button
        className="page"
        disabled={!data || data.from + data.nodes.length >= data.count}
        onClick={() => setFrom((data?.from ?? 0) + STRIP)}
        aria-label={s.t("tree.newer")}
      >
        ›
      </button>
      <span className="muted count">{data ? s.f("tree.nodeCount", data.count) : ""}</span>
    </div>
  );
}

function Search({ onFocus }: { onFocus: (name: string) => void }) {
  const [q, setQ] = useState("");
  const [asked, setAsked] = useState("");
  const { data, error } = useApi<{ hits: SearchHit[] }>(asked ? `/api/search?q=${encodeURIComponent(asked)}` : null);
  const s = useStrings();
  return (
    <div className="search">
      <form
        onSubmit={(e) => {
          e.preventDefault();
          const direct = parseName(q);
          if (direct) onFocus(q.trim());
          else setAsked(q.trim());
        }}
      >
        <input
          type="search"
          placeholder={s.t("tree.search.placeholder")}
          value={q}
          onChange={(e) => setQ(e.currentTarget.value)}
          aria-label={s.t("tree.search.label")}
        />
      </form>
      {error && <p className="error">{error}</p>}
      {asked && data && (
        <ul className="hits">
          {data.hits.length === 0 && <li className="muted">{s.f("tree.noMatch", asked)}</li>}
          {data.hits.map((h) => (
            <li key={`${h.type}-${h.name}`}>
              <button onClick={() => onFocus(h.name)}>{h.name}</button>{" "}
              <span className="muted">
                {h.type === "message" ? s.f("tree.hit.message", h.kind) : s.f("tree.hit.summary", h.level)}
              </span>{" "}
              <span className="snippet">{h.snippet}</span>
            </li>
          ))}
        </ul>
      )}
    </div>
  );
}

function DateLookup() {
  const [id, setId] = useState("");
  const [asked, setAsked] = useState<string | null>(null);
  const s = useStrings();
  const { data, error } = useApi<{ date: string; call: string }>(
    asked != null ? `/api/date?id=${encodeURIComponent(asked)}` : null,
  );
  return (
    <form
      className="date"
      onSubmit={(e) => {
        e.preventDefault();
        setAsked(id.trim());
      }}
    >
      <label>
        {/* The agent's tool call, as the agent writes it: code, not a word to translate. */}
        <Term id="date">{"date(id)"}</Term>{" "}
        <input
          inputMode="numeric"
          size={8}
          value={id}
          onChange={(e) => setId(e.currentTarget.value)}
          aria-label={s.t("tree.messageId")}
        />
      </label>
      {asked != null && (error ? <span className="error">{error}</span> : data && <span>{data.date}</span>)}
    </form>
  );
}
