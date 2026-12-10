// l10n-allow-file: synthetic prompts for a layout regression, not shipped UI.
// A sent prompt's hover row under its bubble in every state the row's controls change with: while its
// turn still runs (Edit and Fork not yet usable), after the turn ended, short and wrapping text, a
// prompt with a file attachment, and an agent that forks only from its latest reply. Each is real
// UserBubble markup with the real transcript CSS, in a `.cv-user` column as the transcript draws it
// (https://github.com/manaflow-ai/cmux/issues/74115).
import type { ReactNode } from "react";
import { createRoot } from "react-dom/client";
import "../../src/pages/shared/desktop.css";
import "../../src/ui/glass/glass.css";
import "../../src/agent-session/shared/styles.css";
import "../../src/agent-session/acpmux/styles.css";
import "../../src/agent-session/acpmux/conversation/conversation.css";
import { UserBubble } from "../../src/agent-session/acpmux/conversation/UserBubble";
import { PendingSteer } from "../../src/agent-session/acpmux/conversation/PendingSteer";
import {
  TurnActionsContext,
  type QueuedActions,
  type TurnActions,
} from "../../src/agent-session/acpmux/conversation/turnActions";
import strings from "../../src/agent-session/acpmux/generated/strings.json";
import type { AcpmuxRow } from "../../src/agent-session/acpmux/model";

globalThis.__cmuxPaneStrings = { en: strings.en };
document.documentElement.dataset.cmuxMotion = "off";
for (const [key, value] of Object.entries({
  "--agent-page-bg": "#202124",
  "--agent-text": "#f5f5f1",
  "--agent-muted": "#c9c9c4",
  "--agent-soft": "#95958f",
  "--font-ui": "system-ui",
}))
  document.documentElement.style.setProperty(key, value);

const WIDE =
  "basically we need to make sure that the computer use previews with the GUI match the computer use previews in the terminal perfectly.";
const SHORT = "open up the PR for this.";
const prompt = (id: string, text: string, fields: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  version: 1,
  kind: "user",
  at: Date.now() - 20_000,
  text,
  ...fields,
});
const attachment: Partial<AcpmuxRow> = {
  retryAttachments: [
    { id: "notes", kind: "link", name: "notes.md", path: "/tmp/notes.md", mimeType: "text/markdown", size: 120 },
  ],
};

/// `ended`: the prompt's turn ended (its seq and its turn are known), else it still runs.
const actionsFor = (id: string, ended: boolean, forkAny = true): TurnActions => ({
  // Another prompt's turn ended earlier, so the chat can edit and fork (useTurnActions.ts).
  edit: { seqs: new Map([["earlier", 1], ...(ended ? [[id, 3] as [string, number]] : [])]), send: async () => true },
  fork: () => undefined,
  forkAny,
  forkSeq: ended && forkAny ? 4 : 9,
  promptTurns: new Map([["earlier", 2], ...(ended ? [[id, 4] as [string, number]] : [])]),
});

/// A steer waiting for the running turn, as MessageRow draws it: the queued row (PendingSteer.tsx), Send now last.
const waiting = prompt("queued", SHORT, {
  steer: "waiting",
  steerPromptId: "queued-steer",
  delivery: {
    state: "sending",
    queued: true,
    promptId: "queued-steer",
    sessionId: "edge",
    sentAt: Date.now() - 10_000,
  },
});
const queuedRow = (row: AcpmuxRow) => (actions: ReactNode, queued: QueuedActions) => (
  <PendingSteer row={row} send={async () => false} queued={queued}>
    {actions}
  </PendingSteer>
);

const cases: { name: string; row: AcpmuxRow; actions: TurnActions; pending?: typeof queuedRow }[] = [
  { name: "running-wide", row: prompt("running-wide", WIDE), actions: actionsFor("running-wide", false) },
  { name: "running-short", row: prompt("running-short", SHORT), actions: actionsFor("running-short", false) },
  { name: "ended-wide", row: prompt("ended-wide", WIDE), actions: actionsFor("ended-wide", true) },
  { name: "ended-short", row: prompt("ended-short", SHORT), actions: actionsFor("ended-short", true) },
  {
    name: "running-attachment",
    row: prompt("running-attachment", SHORT, attachment),
    actions: actionsFor("running-attachment", false),
  },
  {
    name: "latest-only-fork",
    row: prompt("latest-only-fork", WIDE),
    actions: actionsFor("latest-only-fork", true, false),
  },
  { name: "no-actions", row: prompt("no-actions", WIDE), actions: {} },
  { name: "queued", row: waiting, actions: actionsFor("queued", false), pending: queuedRow },
];
/// `?only=a,b`: just those cases, one after another as the transcript stacks them (the proof shots).
const only = new URLSearchParams(location.search).get("only")?.split(",");

function App() {
  return (
    <main
      className="acpmux-shell"
      style={{ display: "flex", flexDirection: "column", gap: "64px", padding: "24px", height: "auto" }}
    >
      <style>{`body { margin: 0; background: #202124; } .cv-user__actions { opacity: 1 !important; transition: none !important; }`}</style>
      {cases
        .filter(({ name }) => !only || only.includes(name))
        .map(({ name, row, actions, pending }) => (
          <TurnActionsContext.Provider key={name} value={actions}>
            <div className="cv-user" data-case={name} style={{ position: "relative" }}>
              <UserBubble row={row} text={row.text ?? ""} pending={pending?.(row)} />
            </div>
          </TurnActionsContext.Provider>
        ))}
    </main>
  );
}

createRoot(document.getElementById("root")!).render(<App />);
