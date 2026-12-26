import { type ComponentType, useEffect, useRef, useState } from "react";
import { TERM_NS, type TermInfo } from "@cloud-ts/protocol/ext/index";
import { StreamClient, type TermHandlers, type TermSession, type TermState } from "../../../packages/client/src/streams.ts";
import "./io.css";
import { doubtAccount } from "./api/http.ts";
import { HOSTED } from "./mode.ts";
import { retryMs } from "./retry.ts";
import { scopeTeam, scopeUser } from "./scope.ts";

// What every terminal of the web app shares, whatever draws it: the page's one byte-stream
// socket and the tabs over a machine's terminals. The emulators are terminal.tsx (xterm.js) and
// hosted/ghostty-terminal.tsx (Ghostty's own renderer).

export type TerminalView = {
  machineId: string;
  termId: string;
  cwd?: string;
  /** This page starts the terminal, so what its program wrote so far is not a replay. */
  fresh?: boolean;
  onState?: (s: TermState) => void;
  /** Opens the terminal some other way than as a Cloud machine's (hosted/own: a person's own Mac). */
  open?: (size: { cols?: number; rows?: number }, h: ViewHandlers) => TermLink;
};
export type ViewHandlers = TermHandlers & {
  /** The grid that the terminal has now, which another viewer may have chosen. */
  grid?(cols: number, rows: number): void;
};
/** What a view needs of its terminal. */
export type TermLink = Pick<TermSession, "next" | "write" | "resize" | "detach"> & { readonly info: { head: number } | null };

let shared: StreamClient | null = null;
/** One byte-stream socket per page, shared by every terminal on it. */
export function streamClient(): StreamClient {
  return (shared ??= new StreamClient(HOSTED ? { baseUrl: location.origin, team: scopeTeam() ?? undefined, as: scopeUser() ?? undefined, retryMs, onDrop: doubtAccount } : { baseUrl: location.origin, query: location.search }));
}
export function closeStreams(): void {
  shared?.close();
  shared = null;
}

const newTermId = () => `t-${Math.random().toString(36).slice(2, 8)}`;

/** Every terminal of a machine as tabs, each drawn by `View`. Closing the panel leaves them running. */
export function TerminalTabs(p: { machineId: string; cwd?: string; onClose?: () => void; View: ComponentType<TerminalView> }) {
  const made = useRef(new Set<string>()); // the ones this panel starts
  const start = () => {
    const id = newTermId();
    made.current.add(id);
    return id;
  };
  const [terms, setTerms] = useState<TermInfo[] | null>(null);
  const [active, setActive] = useState<string | null>(null);
  const client = streamClient();
  const refresh = () =>
    client
      .ext<{ terms: TermInfo[] }>(TERM_NS, "list", { machineId: p.machineId })
      .then((r) => r.terms.filter((t) => !t.exited).sort((a, b) => a.createdAt - b.createdAt))
      .catch(() => [] as TermInfo[]);

  useEffect(() => {
    let live = true;
    setTerms(null);
    void refresh().then((list) => {
      if (!live) return;
      setTerms(list);
      // Reattach to what is already running; start one when there is nothing.
      setActive(list[0]?.termId ?? start());
    });
    return () => {
      live = false;
    };
  }, [p.machineId]);

  const ids = [...new Set([...(terms ?? []).map((t) => t.termId), ...(active ? [active] : [])])];
  const end = async (id: string) => {
    await client.ext(TERM_NS, "kill", { machineId: p.machineId, termId: id }).catch(() => {});
    const rest = ids.filter((x) => x !== id);
    setTerms((ts) => (ts ?? []).filter((t) => t.termId !== id));
    if (active === id) setActive(rest[0] ?? null);
    if (!rest.length) p.onClose?.();
  };

  return (
    <div className="io-terms">
      <div className="io-tabs">
        {ids.map((id, i) => (
          <span key={id} className={`io-tab ${id === active ? "sel" : ""}`} onClick={() => setActive(id)}>
            terminal {i + 1}
            <button title="End this terminal" onClick={(e) => (e.stopPropagation(), void end(id))}>
              ×
            </button>
          </span>
        ))}
        <button
          title="New terminal"
          onClick={() => {
            const id = start();
            setTerms((ts) => ts ?? []);
            setActive(id);
            void refresh().then((list) => setTerms(list));
          }}
        >
          +
        </button>
        <span style={{ flex: 1 }} />
        {p.onClose && (
          <button title="Hide the panel; terminals keep running" onClick={p.onClose}>
            Hide
          </button>
        )}
      </div>
      {!active && <div className="io-note">{terms ? "No terminal is open." : "Connecting…"}</div>}
      {active && (
        <p.View
          key={`${p.machineId}:${active}`}
          machineId={p.machineId}
          termId={active}
          cwd={p.cwd}
          fresh={made.current.has(active)}
          onState={(s) => s === "attached" && void refresh().then((list) => setTerms(list))}
        />
      )}
    </div>
  );
}
