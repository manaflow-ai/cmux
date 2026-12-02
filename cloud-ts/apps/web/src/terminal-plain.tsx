import { useEffect, useRef, useState } from "react";
import { encodeTerm } from "./store.ts";
import type { TerminalProps } from "./ui.tsx";

// A plain line terminal: output with escape codes stripped, and a command line. It stands in
// until the terminals workstream's VT component replaces it at the mount point in app.tsx.
export function PlainTerminal(p: TerminalProps) {
  const [out, setOut] = useState("");
  const [line, setLine] = useState("");
  const pre = useRef<HTMLPreElement>(null);
  useEffect(() => {
    p.sinks.set(p.termId, (d) => setOut((o) => (o + d).slice(-20000)));
    p.send({ op: "term.open", machineId: p.machineId, termId: p.termId, cols: 120, rows: 30 });
    return () => {
      p.sinks.delete(p.termId);
      p.send({ op: "term.close", termId: p.termId });
    };
  }, [p.termId, p.machineId]);
  useEffect(() => {
    if (pre.current) pre.current.scrollTop = pre.current.scrollHeight;
  }, [out]);
  return (
    <div className="term">
      <pre ref={pre}>{out.replace(/\x1b\[[0-9;?]*[A-Za-z]|\x1b\][^\x07]*\x07|\r/g, "")}</pre>
      <input
        value={line}
        aria-label="Terminal command"
        onChange={(e) => setLine(e.target.value)}
        onKeyDown={(e) => {
          if (e.key === "Enter") {
            p.send({ op: "term.input", termId: p.termId, data: encodeTerm(`${line}\n`) });
            setLine("");
          }
          if (e.key === "Escape") p.onClose();
        }}
        placeholder="command, Enter to run, Esc to close"
      />
    </div>
  );
}
