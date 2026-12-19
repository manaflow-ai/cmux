// l10n-allow-file: synthetic transcript of the four replies Leo showed on 2026-12-09.
// "this was erroneously marked hq instead of infra"; "idk if we've fixed link guessing yet"; "i mean
// we ought to have like a known db of github link refernces either per chat or across the app";
// "like this became cmux instead of cmuxterm-hq for some reason". Each variant is one of those
// replies in a chat that has the evidence it had (githubRefsStore.ts).
import { componentEntry } from "../../../gallery/format";
import { activity, assistant, tool, user } from "../../../gallery/fixtures/acpmux";
import { VirtualTranscript } from "../App";

const listed = (repo: string, numbers: number[]) =>
  tool(`gh pr list -R ${repo}`, "execute", "completed", {
    command: `gh pr list -R ${repo} --json url -q '.[].url'`,
    output: numbers.map((number) => `https://github.com/${repo}/pull/${number}`).join("\n"),
    exitCode: 0,
  });

const CASES = {
  infra: {
    folder: "manaflow-ai/cmuxterm-hq",
    rows: [
      user("What is stuck in the land queue?", 4),
      activity([listed("manaflow-ai/cmux-infra", [3580]), listed("manaflow-ai/cmuxterm-hq", [3095])], 3),
      assistant(
        "**Stuck:** cmux#78652 (open, approved, all checks green), cmux#78659, and cmux-infra #3580 and #3095.",
        2,
      ),
    ],
  },
  hq: {
    folder: "teamleaderleo/leo-workspace",
    rows: [
      user("Did the Skills fix land?", 4),
      activity([listed("manaflow-ai/cmuxterm-hq", [52330])], 3),
      assistant("Both landed: the Skills job fix and its follow-up merged, hq#52828 and cmuxterm-hq#52330.", 2),
    ],
  },
  table: {
    folder: "teamleaderleo/leo-workspace",
    rows: [
      user("Where is each fix?", 4),
      activity(
        [
          listed("manaflow-ai/cmux-ci", [899]),
          listed("manaflow-ai/cmux-infra", [3699]),
          listed("manaflow-ai/cmuxterm-hq", [52826]),
        ],
        3,
      ),
      assistant(
        "| Fix | cmux-ci | infra | ci again | hq | app |\n| --- | --- | --- | --- | --- | --- |\n| Runner packing | cmux-ci#899 | cmux-infra#3699 | cmux-ci#900 | hq#52826 | cmux#78440 |",
        2,
      ),
    ],
  },
  bare: {
    folder: "teamleaderleo/leo-workspace",
    rows: [
      user("What is open in hq?", 6),
      activity([listed("manaflow-ai/cmuxterm-hq", [52801])], 5),
      user(
        "hq main is red on Skills; the fixes in the land queue are hq#52790, hq#52509, hq#52867, hq#52822, hq#52773 and hq#52290.",
        4,
      ),
      activity([listed("manaflow-ai/cmux", [78440])], 3),
      assistant(
        "- **Other failures:** six open PRs already in the land queue cover the rest: #52790, #52509, #52867, #52822, #52773 and #52290. Main turns green as they merge.",
        2,
      ),
    ],
  },
  port: {
    // Leo, 2026-12-16, of hq#59438 opened as github.com/8803/HQ/pull/59438: "github link heuristic? its' broken".
    // A line that wrote `8803/HQ#2` once made `HQ` a repository whose own name `hq` beat cmuxterm-hq's.
    folder: "manaflow-ai/cmux",
    rows: [
      user("What merged?", 4),
      activity(
        [
          listed("manaflow-ai/cmuxterm-hq", [59430]),
          listed("manaflow-ai/cmux-infra", [9330]),
          tool("curl 127.0.0.1:8803/HQ#2", "execute", "completed", {
            command: "curl -s 127.0.0.1:8803/HQ#2",
            output: "served 127.0.0.1:8803/HQ#2",
            exitCode: 0,
          }),
        ],
        3,
      ),
      assistant(
        "Fixes merged:\n\n- hq#59438 fixes step 16 of the nightly build.\n- infra#9338 stops deploys from swapping tool files one at a time.",
        2,
      ),
    ],
  },
} as const;

type Props = { case: keyof typeof CASES };

function GithubRefEvidence({ case: name }: Props) {
  const { folder, rows } = CASES[name];
  return (
    <div className="acpmux-shell">
      <VirtualTranscript
        rows={rows}
        sessionId={`github-ref-evidence-${name}`}
        githubRepository={folder}
        expanded={new Set()}
        onToggleActivity={() => {}}
      />
    </div>
  );
}

export default componentEntry<Props>({
  id: "agent-pane.github-ref-evidence",
  title: "GitHub references link to the repository the chat named",
  area: "Agent pane",
  height: 420,
  pane: true,
  covers: [
    "agent-session/acpmux/chips/BareReferenceChip.tsx",
    "agent-session/acpmux/conversation/bareReferences.ts",
    "githubReferences.ts",
    "githubRefsStore.ts",
  ],
  load: async () => GithubRefEvidence,
  styles: () => Promise.all([import("../styles.css"), import("./conversation.css")]),
  variants: {
    infra: { props: { case: "infra" }, note: "#3095 after cmux-infra #3580 is cmux-infra's, not the hq folder's." },
    hq: { props: { case: "hq" }, note: "hq#52828 is cmuxterm-hq's: a short name from the repositories seen." },
    table: { props: { case: "table" }, note: "Every cell links to its own repository." },
    bare: { props: { case: "bare" }, note: "Bare numbers the chat named in hq link to hq, never cmux." },
    port: {
      props: { case: "port" },
      note: "hq#59438 is cmuxterm-hq's even after a line wrote 8803/HQ#2: text gives no short name.",
    },
  },
});
