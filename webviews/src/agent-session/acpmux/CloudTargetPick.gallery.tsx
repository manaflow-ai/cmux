// l10n-allow-file: gallery fixtures exercise picker states and labels, not shipped copy.
// A new chat with Cloud as its target, after this Mac's Claude Code (sr2 internal) launch profile was the
// pick Cloud's chips were handed: the model chip names the agent a Cloud machine runs (Claude Code), the
// same one the picker under it lists, and the account card names the Cloud connection a start on it runs on
// (the Settings > Cloud models row), never this Mac's CLI login (targetAvailability.ts, cloudServed.ts).
import { useState } from "react";
import { componentEntry } from "../../gallery/format";
import type { AcpmuxSnapshot } from "./model";
import type { CloudServed } from "./cloudServed";

const OPUS = { id: "claude-opus-5-5", name: "Opus 5.5" };
/// This Mac's catalog: Claude Code, its sr2 launch profile (Claude's mark), Codex and Gemini CLI.
const CATALOG: AcpmuxSnapshot["catalog"] = [
  {
    id: "claude",
    name: "Claude Code",
    family: "claude",
    models: [OPUS, { id: "claude-haiku-5-5", name: "Haiku 5.5" }],
  },
  { id: "claude-sr2", name: "Claude Code (sr2 internal)", family: "claude-sr2", icon: "claude", models: [] },
  { id: "codex", name: "Codex", family: "codex", models: [{ id: "gpt-6.2-sol", name: "GPT-6.2 Sol" }] },
  { id: "gemini", name: "Gemini CLI", family: "gemini", models: [{ id: "gemini-4-neon", name: "Gemini 4 Neon" }] },
];

/// The host's `cloud.setupState` answer: Claude Code and Codex run on Cloud, Claude on the person's setup token.
const SERVED: CloudServed = {
  runnableFamilies: ["claude", "codex"],
  families: { claude: true, codex: true },
  accounts: { claude: { id: "claude-token-1", label: "Work token", kind: "claude-token" } },
};

type Props = { place: "cloud" | "local"; v2?: boolean; started?: boolean };

async function load() {
  const [{ ChatComposerChips }, { CloudServedContext }, { holdCloudAgentPick }, { QueryClient, QueryClientProvider }] =
    await Promise.all([
      import("./pane/ComposerChips"),
      import("./cloudServed"),
      import("./cloudAgentPick"),
      import("@tanstack/react-query"),
    ]);
  return function GalleryCloudTargetPick({ place, v2, started }: Props) {
    const [client] = useState(() => {
      // The pick Cloud's chips were handed: this Mac's sr2 chat, split with Cloud picked.
      holdCloudAgentPick({ harness: "claude-sr2" }, { remember: false });
      return new QueryClient();
    });
    const snapshot: AcpmuxSnapshot = {
      type: "snapshot",
      protocolVersion: 1,
      rows: [],
      sessions: [],
      connection: "connected",
      isWorking: false,
      queue: [],
      canLoadOlder: false,
      catalog: v2
        ? [
            ...CATALOG,
            { id: "cloud-v2", name: "Cloud V2", models: [{ id: "claude/claude-opus-5-5", name: "Opus 5.5" }] },
            { id: "pi", name: "pi", models: [] },
            { id: "opencode", name: "OpenCode", models: [] },
          ]
        : CATALOG,
      origin: "local",
      summary: {
        sessionId: started ? "cloud-chat" : "",
        harness: started ? "cloud-v2" : "claude-sr2",
        model: started ? "claude/claude-opus-5-5" : OPUS.id,
        turnCount: started ? 2 : 0,
        cwd: "/Users/you/src/cmuxterm-hq",
      },
      ...(place === "cloud" && !started ? { startsOnCloud: true as const } : {}),
    };
    return (
      <QueryClientProvider client={client}>
        <CloudServedContext.Provider
          value={place === "cloud" ? { served: SERVED, openSettings: () => undefined } : undefined}
        >
          <div className="acpmux-composer-gallery-shell">
            <ChatComposerChips snapshot={snapshot} />
          </div>
        </CloudServedContext.Provider>
      </QueryClientProvider>
    );
  };
}

export default componentEntry<Props>({
  id: "agent-pane.cloud-target-pick",
  title: "Cloud target: model chip and account",
  area: "Agent pane",
  pane: true,
  height: 420,
  widths: { narrow: 400, normal: 640, wide: 860 },
  anchors: [{ selector: ".acpmux-chips" }],
  covers: [
    "agent-session/acpmux/targetAvailability.ts",
    "agent-session/acpmux/pane/ComposerChips.tsx#ChatComposerChips",
  ],
  load,
  styles: () =>
    Promise.all([
      import("./styles.css"),
      import("./composerControls.css"),
      import("./modelPicker.css"),
      import("./ComposerPickers.gallery.css"),
    ]),
  variants: {
    cloud: {
      note: "Cloud picked after an sr2 pick: the chip names Claude Code, as the picker lists it, and its card names the Cloud setup token.",
      props: { place: "cloud" },
      play: async (ctx) => {
        await ctx.waitFor(() => !!ctx.document.querySelector(".acpmux-chips"));
        const rail = ctx.document.querySelector(".acpmux-chips")?.textContent ?? "";
        if (rail.includes("sr2")) throw new Error(`Cloud's chip names this Mac's profile: ${rail}`);
      },
    },
    "cloud-v2": {
      note: "Cloud v2 offers Claude and Codex only, with the setup-token account.",
      props: { place: "cloud", v2: true },
    },
    "cloud-v2-started": {
      note: "The opened v2 chat keeps the same Cloud setup-token account.",
      props: { place: "cloud", v2: true, started: true },
    },
    local: {
      note: "This Mac picked: the same chat keeps its sr2 profile.",
      props: { place: "local" },
    },
  },
});
