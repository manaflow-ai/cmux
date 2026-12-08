import { useState } from "react";
import { LiveView } from "./LiveView";
import { PromptView } from "./PromptView";
import { Term } from "./Term";
import { TimelineView } from "./TimelineView";
import { TreeView } from "./TreeView";
import { nextPath } from "./model";
import type { Status, TurnPrompt, TurnRow } from "./types";
import { useApi } from "./useApi";
import { useStrings } from "./strings";

export type Tab = "prompt" | "tree" | "timeline" | "live";

// Each tab's label is `inspector.tab.<id>`, its tooltip `inspector.tab.<id>.hint`.
const TABS: readonly Tab[] = ["prompt", "tree", "timeline", "live"];

/** The Chief memory inspector: four tabs over one shared turn choice and zoom path. */
export function App({ initialTab = "prompt" }: { initialTab?: Tab }) {
  const str = useStrings();
  const [tab, setTab] = useState<Tab>(initialTab);
  const [turn, setTurn] = useState("now");
  const [path, setPath] = useState<string[]>([]);
  const status = useApi<Status>("/api/status", tab === "live" ? 2000 : undefined);
  const turns = useApi<{ turns: TurnRow[] }>("/api/turns").data?.turns ?? [];
  const now = useApi<TurnPrompt>(tab === "tree" ? "/api/turn?key=now" : null);
  const zoom = (name: string) => {
    setPath((p) => nextPath(p, name));
    setTab("tree");
  };
  const s = status.data;
  return (
    <div className="app">
      <header className="top">
        <h1>{str.t("title")}</h1>
        {s && (
          <p className="summary">
            {str.f("summary.messages", s.messages)} ·{" "}
            {str.r("summary.viewLines", s.view_lines, <Term id="view">{str.t("term.view")}</Term>)} ·{" "}
            {s.settled ? str.t("summary.settled") : str.f("summary.unsummarized", s.unbuilt)}
            {s.running_turn ? ` · ${str.t("summary.running")}` : ""}
          </p>
        )}
        {status.error && <p className="error">{status.error}</p>}
      </header>
      <div className="tabs" role="tablist">
        {TABS.map((id) => (
          <button
            key={id}
            role="tab"
            aria-selected={tab === id}
            title={str.t(`tab.${id}.hint`)}
            onClick={() => setTab(id)}
          >
            {str.t(`tab.${id}`)}
          </button>
        ))}
      </div>
      <main>
        {tab === "prompt" && <PromptView turn={turn} turns={turns} onTurn={setTurn} onZoom={zoom} />}
        {tab === "tree" && (
          <TreeView
            path={path}
            status={s}
            viewParts={now.data?.view?.parts ?? []}
            onFocus={(name) => setPath((p) => nextPath(p, name))}
            onReset={() => {
              setPath([]);
              setTab("prompt");
            }}
          />
        )}
        {tab === "timeline" && (
          <TimelineView
            turns={turns}
            onPick={(key) => {
              setTurn(key);
              setTab("prompt");
            }}
          />
        )}
        {tab === "live" && <LiveView status={s} />}
      </main>
    </div>
  );
}
