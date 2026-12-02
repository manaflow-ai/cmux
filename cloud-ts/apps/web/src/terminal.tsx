import { useEffect, useRef, useState } from "react";
import { FitAddon } from "@xterm/addon-fit";
import { Terminal as Xterm } from "@xterm/xterm";
import "@xterm/xterm/css/xterm.css";
import "./io.css";
import { StreamClient, TermSession, type TermState } from "../../../packages/client/src/streams.ts";
import { TERM_NS, type TermInfo } from "../../../packages/protocol/src/ext/index.ts";

// Terminals in the web app: xterm.js as the emulator, fed by binary frames. Self-contained:
// it opens its own socket for byte streams and needs nothing from the page but a machine id.
//
//   <Terminals machineId onClose />            tabs for every terminal on the machine, "+" for a new one
//   <Terminal machineId termId cwd? cmd? />    one terminal; created when it does not exist yet
//
// Unmounting detaches. The terminal keeps running on the machine with its scrollback, and
// mounting it again (this tab, another tab, after a reload) replays the screen.

let shared: StreamClient | null = null;
/** One byte-stream socket per page, shared by every terminal on it. */
export function streamClient(): StreamClient {
  return (shared ??= new StreamClient({ baseUrl: location.origin, query: location.search }));
}

const LABEL: Record<TermState, string> = {
  connecting: "connecting…",
  attached: "",
  disconnected: "reconnecting…",
  exited: "exited",
  error: "error",
};

export function Terminal(p: { machineId: string; termId: string; cwd?: string; cmd?: string[]; onState?: (s: TermState) => void }) {
  const host = useRef<HTMLDivElement>(null);
  const [state, setState] = useState<{ s: TermState; detail?: string }>({ s: "connecting" });
  const onState = useRef(p.onState);
  onState.current = p.onState;

  useEffect(() => {
    const el = host.current!;
    const dark = matchMedia("(prefers-color-scheme: dark)").matches;
    const term = new Xterm({
      fontFamily: "ui-monospace, SFMono-Regular, Menlo, Consolas, monospace",
      fontSize: 12,
      cursorBlink: true,
      scrollback: 10_000,
      theme: dark ? { background: "#0b0b0b", foreground: "#e6e6e6" } : { background: "#ffffff", foreground: "#1a1a1a", cursor: "#1a1a1a", selectionBackground: "#b4d5fe" },
    });
    const fit = new FitAddon();
    term.loadAddon(fit);
    term.open(el);
    fit.fit();
    const session = new TermSession(
      streamClient(),
      { machineId: p.machineId, termId: p.termId, cols: term.cols, rows: term.rows, create: { cwd: p.cwd, cmd: p.cmd } },
      {
        // xterm calls back when the bytes are parsed: that is the ack, so a flood cannot outrun the renderer.
        data: (bytes, done) => term.write(bytes, done),
        reset: () => term.reset(),
        exit: (code) => term.write(`\r\n\x1b[2m[process exited${code === null ? "" : ` with code ${code}`}]\x1b[0m\r\n`),
        state: (s, detail) => {
          setState({ s, detail });
          onState.current?.(s);
        },
      },
    );
    const subs = [
      term.onData((s) => session.write(s)),
      // Raw bytes (legacy mouse reports) arrive as a binary string.
      term.onBinary((s) => session.write(Uint8Array.from(s, (c) => c.charCodeAt(0)))),
      term.onResize(({ cols, rows }) => void session.resize(cols, rows)),
    ];
    const ro = new ResizeObserver(() => fit.fit());
    ro.observe(el);
    term.focus();
    return () => {
      ro.disconnect();
      for (const s of subs) s.dispose();
      session.detach();
      term.dispose();
    };
  }, [p.machineId, p.termId]);

  return (
    <div className="io-term">
      <div ref={host} className="io-term-host" />
      {state.s !== "attached" && <div className={`io-term-badge ${state.s}`}>{state.detail ?? LABEL[state.s]}</div>}
    </div>
  );
}

const newTermId = () => `t-${Math.random().toString(36).slice(2, 8)}`;

/** Every terminal of a machine as tabs. Closing the panel leaves them running. */
export function Terminals(p: { machineId: string; cwd?: string; onClose?: () => void }) {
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
      setActive(list[0]?.termId ?? newTermId());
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
            const id = newTermId();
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
      {active && (
        <Terminal
          key={`${p.machineId}:${active}`}
          machineId={p.machineId}
          termId={active}
          cwd={p.cwd}
          onState={(s) => s === "attached" && void refresh().then((list) => setTerms(list))}
        />
      )}
    </div>
  );
}
