// l10n-allow-file: public-safe gallery fixtures.
// The Cloud chat's states over the page's own screen, with no Mac behind it.
import { useState } from "react";
import { CloudStudioScreen } from "./CloudStudioPage";
import { EMPTY, type StudioRow, type StudioState } from "./state";

const row = (seq: number, kind: string, fields: Partial<StudioRow> = {}): StudioRow => ({
  seq,
  at: 1_790_000_000_000 + seq * 1_000,
  kind,
  turn: "t1",
  id: "",
  label: "",
  text: "",
  choices: [],
  ...fields,
});

export const CHAT_ROWS: StudioRow[] = [
  row(1, "user", { id: "t1", text: "Why does the parser drop the last line?" }),
  row(2, "started"),
  row(3, "tool", { label: "Terminal", text: "rg -n readLine src" }),
  row(4, "result", { label: "Terminal", text: "src/parser.ts:12: const line = readLine();" }),
  row(5, "diff", {
    label: "src/parser.ts",
    text: "@@ -12,2 +12,2 @@\n-while (rest.length > 1) {\n+while (rest.length > 0) {\n   take();\n",
  }),
  row(6, "text", { text: "The loop stopped **one line early**. " }),
  row(7, "text", { text: "It now reads `rest` to the end." }),
  row(8, "completed"),
];

export const STATE: StudioState = {
  ...EMPTY,
  session: "0123456789abcdef0123456789abcdef",
  workspace: "sand-newt",
  agents: [
    { id: "codex", name: "Codex" },
    { id: "claude", name: "Claude Code" },
    { id: "opencode", name: "OpenCode" },
    { id: "pi", name: "Pi" },
    { id: "agy", name: "Antigravity" },
  ],
  efforts: ["low", "medium", "high", "xhigh"],
  modes: ["read-only", "ask", "deny", "workspace"],
  link: "online",
};

export type CloudStudioGalleryProps = { state?: Partial<StudioState>; draft?: string };

export function CloudStudioGallery({ state = {}, draft: typed = "" }: CloudStudioGalleryProps) {
  const [draft, setDraft] = useState(typed);
  return <CloudStudioScreen state={{ ...STATE, ...state }} draft={draft} onDraft={setDraft} onCall={() => {}} />;
}
