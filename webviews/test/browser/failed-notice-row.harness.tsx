// l10n-allow-file: synthetic task names and messages, not shipped UI.
// A failed background task's notice line under a long task name (failed-notice-row-browser.test.ts;
// Leo, 2026-11-29: "ok so failed tasks make overlays we need to help this"). Each line sits in a
// transcript row's frame of the one line model.ts places it on, with the next row right under it, as
// VirtualTranscript.tsx places them. Every name here is synthetic.
import { createRoot } from "react-dom/client";
import "../../src/pages/shared/desktop.css";
import "../../src/ui/glass/glass.css";
import "../../src/ui/popupSurface.css";
import "../../src/agent-session/shared/styles.css";
import "../../src/agent-session/acpmux/styles.css";
import "../../src/agent-session/acpmux/conversation/conversation.css";
import { IncomingMessageLine } from "../../src/agent-session/acpmux/conversation/IncomingMessageCard";
import { incomingPrompt } from "../../src/agent-session/acpmux/conversation/incomingMessage";
import strings from "../../src/agent-session/acpmux/generated/strings.json";

globalThis.__cmuxPaneStrings = { en: strings.en };
document.documentElement.dataset.cmuxMotion = "off";
const params = new URLSearchParams(location.search);
const width = Number(params.get("width") ?? 640);
for (const [key, value] of Object.entries({
  "--agent-page-bg": "#202124",
  "--agent-text": "#f5f5f1",
  "--agent-muted": "#c9c9c4",
  "--agent-soft": "#95958f",
  "--font-ui": "system-ui",
}))
  document.documentElement.style.setProperty(key, value);
document.documentElement.style.colorScheme = "dark";
document.body.style.background = "#202124";
document.body.style.margin = "0";

/// A background task's end as acpmux sends it (hub/bg_notify.rs), the task's description its chip.
function bgEnd(task: string, label: string, command: string, exit: number) {
  const severity = exit === 0 ? "info" : "warn";
  const title = `Background command finished: ${command} (exit ${exit})`;
  const notice = { sender: "acpmux", severity, title };
  const text = `[notice from acpmux${exit === 0 ? "" : " · WARN"}] ${title}\nTask ${task}: ${command}\nLast 3 lines of its output:\nrefused: no host\n(bg_output reads all of it.)`;
  const provenance = {
    kind: "notice",
    from: "fromAgent",
    fromName: "acpmux",
    to: "s-1",
    notice,
    bgTaskId: task,
    bgTaskDescription: label,
  };
  const read = incomingPrompt(text, { _meta: { provenance } });
  if (read?.kind !== "message") throw new Error("not a message");
  return read.message;
}

const NAMES = [
  "retry lane owned-transport-no-ssh-storm-p1-count-what-spawns-ssh",
  "retry lane owned-transport-no-ssh-storm-p5-fix-every-caller-of",
  "build",
];

function App() {
  return (
    <main
      className="acpmux-shell"
      data-theme="dark"
      style={{
        display: "flex",
        flexDirection: "column",
        alignItems: "stretch",
        padding: 24,
        width,
        height: "auto",
        boxSizing: "content-box",
      }}
    >
      {NAMES.map((name, i) => (
        <div key={name} data-fixture-row={i}>
          {/* The row's frame of one line (model.ts `lineRow()`), as VirtualTranscript.tsx sizes it; what
              draws past it shows, as in the transcript. */}
          <div
            className="acpmux-row acpmux-row--line"
            style={{
              position: "relative",
              width: "100%",
              height: "var(--cv-message-line)",
              overflow: "visible",
              contain: "none",
            }}
          >
            <IncomingMessageLine
              id={`n-${i}`}
              message={bgEnd(`bg-${i}`, name, `${name} --base feat-cmux-next`, 5)}
              onOpen={() => undefined}
            />
          </div>
          <div className="cv-md" data-next-row={i} style={{ color: "var(--agent-text)" }}>
            Worked for 6s
          </div>
        </div>
      ))}
    </main>
  );
}
createRoot(document.getElementById("root")!).render(<App />);
