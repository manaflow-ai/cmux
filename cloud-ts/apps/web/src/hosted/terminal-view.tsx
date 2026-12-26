import "@xterm/xterm/css/xterm.css"; // a chunk loaded later does not bring its styles
import { lazy, Suspense, useState } from "react";
import type { TerminalView } from "../terminals.tsx";

const Ghostty = lazy(() => import("./ghostty-terminal.tsx").then((m) => ({ default: m.GhosttyView })));
const Xterm = lazy(() => import("../terminal.tsx").then((m) => ({ default: m.Terminal })));

let plain = false; // this browser cannot run Ghostty's renderer (no WebGL2, or it did not start)
/** Any terminal of the hosted app: Ghostty's renderer, or xterm.js where that does not start. */
export function View(p: TerminalView) {
  const [other, setOther] = useState(plain);
  return (
    <Suspense fallback={<div className="io-note">Opening the terminal…</div>}>
      {other ? (
        <Xterm {...p} />
      ) : (
        <Ghostty
          {...p}
          onUnsupported={(error) => {
            console.warn("Ghostty's renderer did not start; using xterm.js", error);
            plain = true;
            setOther(true);
          }}
        />
      )}
    </Suspense>
  );
}
