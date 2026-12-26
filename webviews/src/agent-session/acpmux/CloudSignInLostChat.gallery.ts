// l10n-allow-file: gallery fixtures (a sample chat), not shipped UI.
//
// CloudSignInLost.tsx in its chat: the stopped turn above it, once with the sentence in the chat's own text (cmux was
// open) and once without (the chat was opened again).
import { agentPaneEntry } from "../../gallery/format";
import { activity, assistant, CATALOG, chat, summary, tool, user } from "../../gallery/fixtures/acpmux";

const words = (login: string) =>
  `Cloud lost your ${login} while this was running, so the work stopped. Your message is still here.`;

function stopped(family: "claude" | "codex", said: boolean) {
  const message = words(family === "codex" ? "OpenAI key" : "Claude sign-in");
  const snapshot = chat(
    [
      user("Run the whole test suite and fix what fails", 24),
      activity(
        [tool("bun test", "execute", "completed", { description: "Ran the test suite", output: "412 pass\n3 fail\n" })],
        23,
      ),
      assistant(`Three tests fail in the sidebar. I am looking at the first one.${said ? `\n\n${message}` : ""}`, 5),
      summary(4.8, { durationMs: 1_140_000, toolCount: 1 }),
    ],
    { harness: "cloud-v2", title: "Fix the failing tests", catalog: CATALOG },
  );
  if (snapshot.summary)
    snapshot.summary = {
      ...snapshot.summary,
      family,
      cloudV2: {
        threadId: "th_gallery",
        refusal: { code: "cloud_setup_required", message, details: { family, reason: "missing", held: true } },
      },
    };
  return snapshot;
}

export default agentPaneEntry({
  id: "agent-pane.cloud-sign-in-lost-chat",
  title: "Cloud chat: sign-in lost, in the chat",
  area: "Agent pane",
  height: 520,
  covers: ["agent-session/acpmux/CloudSignInLost.tsx"],
  keywords: ["cloud", "sign in", "login", "continue", "stopped"],
  variants: {
    open: {
      note: "cmux was open: the chat's text says it, the notice only offers Continue.",
      snapshot: stopped("claude", true),
    },
    reopened: { note: "Opened again later: the notice says it.", snapshot: stopped("claude", false) },
    "reopened-key": { note: "The person's own OpenAI key.", snapshot: stopped("codex", false) },
  },
});
