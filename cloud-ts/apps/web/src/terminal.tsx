import { useEffect, useRef, useState } from "react";
import { FitAddon } from "@xterm/addon-fit";
import { Terminal as Xterm } from "@xterm/xterm";
import "@xterm/xterm/css/xterm.css";
import "./io.css";
import { TermSession, type TermState } from "../../../packages/client/src/streams.ts";
import { streamClient, TerminalTabs, type TerminalView, type TermLink, type ViewHandlers } from "./terminals.tsx";

// Terminals in the web app: xterm.js as the emulator, fed by binary frames. Self-contained:
// it opens its own socket for byte streams (terminals.tsx) and needs nothing from the page but a machine id.
//
//   <Terminals machineId onClose />            tabs for every terminal on the machine, "+" for a new one
//   <Terminal machineId termId cwd? cmd? />    one terminal; created when it does not exist yet
//
// Unmounting detaches. The terminal keeps running on the machine with its scrollback, and
// mounting it again (this tab, another tab, after a reload) replays the screen.

/** What xterm.js itself answers to a program. A terminal of `open` has its own end for that. */
const ANSWER = /^\x1b(?:\[[?>=]?[\d;]*(?:[cn]|\$y)|\[\??\d+;\d+R|\]\d+;|P)/;

const LABEL: Record<TermState, string> = {
  connecting: "connecting…",
  attached: "",
  disconnected: "reconnecting…",
  exited: "exited",
  error: "error",
};

export function Terminal(p: TerminalView & { cmd?: string[] }) {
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
    let following = false;
    const handlers: ViewHandlers = {
      // xterm calls back when the bytes are parsed: that is the ack, so a flood cannot outrun the renderer.
      data: (bytes, done) => term.write(bytes, done),
      reset: () => term.reset(),
      exit: (code) => term.write(`\r\n\x1b[2m[process exited${code === null ? "" : ` with code ${code}`}]\x1b[0m\r\n`),
      state: (s, detail) => {
        setState({ s, detail });
        onState.current?.(s);
      },
      grid: (cols, rows) => {
        following = true;
        term.resize(cols, rows);
        following = false;
      },
    };
    const size = { cols: term.cols, rows: term.rows };
    const session: TermLink = p.open
      ? p.open(size, handlers)
      : new TermSession(streamClient(), { machineId: p.machineId, termId: p.termId, ...size, create: { cwd: p.cwd, cmd: p.cmd } }, handlers);
    const subs = [
      term.onData((s) => {
        if (!p.open || !ANSWER.test(s)) session.write(s);
      }),
      // Raw bytes (legacy mouse reports) arrive as a binary string.
      term.onBinary((s) => session.write(Uint8Array.from(s, (c) => c.charCodeAt(0)))),
      term.onResize(({ cols, rows }) => {
        if (!following) void session.resize(cols, rows);
      }),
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

/** Every terminal of a machine as tabs. Closing the panel leaves them running. */
export const Terminals = (p: { machineId: string; cwd?: string; onClose?: () => void }) => <TerminalTabs {...p} View={Terminal} />;
