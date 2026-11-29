// l10n-allow-file: gallery fixtures, public-safe sample spaces, agents and Slack ids.
// People's Customize and Open in cmux cards (TeamSettingsPanel.tsx, behind the `team-directory`
// experiment), inside People as History shows them. The fixtures answer in the shape acpmux's
// `_acpmux/team/customization`, `customize` and `handoff` send (server/team_settings.rs); they stand
// in for the Rust and do no resolving: a write answers the same page.
import type { ComponentProps } from "react";
import { componentEntry } from "../../../../gallery/format";
import type { TeamDirectoryScreen } from "../TeamDirectoryScreen";

type Props = ComponentProps<typeof TeamDirectoryScreen>;

const ref = (kind: string, source: string, id: string) => ({ kind, source, id });
const slack = ref("slackThread", "slack", "T024BE7LD/C0RELEASE/1764300000.000100");

const settings = {
  teamId: "core",
  effective: {
    spacesFirst: ["s-release"],
    sections: ["team", "people", "agents", "threads", "rfds", "ask", "feedback", "actions"],
    notify: "digest",
    composeMode: "ask",
    agentLabels: { "a-ci": "CI watcher" },
    templates: [],
  },
  team: { spacesFirst: ["s-release"], agentLabels: { "a-ci": "CI watcher" } },
  person: { notify: "digest" },
  spaces: [
    { id: "s-release", title: "Release train", pinned: true, notify: "digest" },
    { id: "s-design", title: "Design reviews", pinned: false, notify: "inbox" },
    { id: "s-archive", title: "Archive", pinned: false, notify: "muted" },
  ],
  agents: [
    { id: "a-ci", handle: "ci-watch", shownAs: "CI watcher (@ci-watch)", label: "CI watcher", composeMode: "ask" },
    { id: "a-review", handle: "reviewer", shownAs: "@reviewer", composeMode: "wake" },
    { id: "a-notes", handle: "notes", shownAs: "@notes", composeMode: "fyi" },
  ],
  canEditPerson: true,
  canEditTeam: true,
  truncated: false,
  generation: 7,
};
const navigator = {
  teams: [{ id: "core", name: "Core", current: true, unread: 0 }],
  spaces: [
    { id: "s-release", title: "Release train", kind: "project", unread: 0, open: 2, people: [], agents: [] },
    { id: "s-design", title: "Design reviews", kind: "project", unread: 1, open: 3, people: [], agents: [] },
  ],
  hits: [],
};

const answer =
  (handoff: unknown, page: unknown = settings): Props["load"] =>
  async (method) =>
    method === "navigator"
      ? navigator
      : method === "pick"
        ? { resolved: [], candidates: [] }
        : method === "customization" || method === "customize"
          ? page
          : method === "handoff"
            ? handoff
            : Promise.reject({ code: -32602, message: "x", data: { reason: "team_directory_not_visible" } });

const message = {
  workspace: "T024BE7LD",
  channel: "C0RELEASE",
  ts: "1764300042.000200",
  threadTs: "1764300000.000100",
};
const opened = { handoff: "open", slack, thread: ref("thread", "cmux", "t-release-41"), readable: true };
const base: Props = { load: answer(opened), openRef: () => undefined, initialCustomize: true };

export default componentEntry<Props>({
  id: "agent-pane.team-settings",
  title: "People: Customize and Open in cmux",
  area: "Agent pane",
  experimental: true,
  covers: [
    "agent-session/acpmux/teamDirectory/teamSettings/TeamSettingsPanel.tsx#TeamSettingsPanel",
    "agent-session/acpmux/teamDirectory/teamSettings/TeamSettingsPanel.tsx#SlackHandoffCard",
  ],
  styles: () =>
    Promise.all([
      import("../../../shared/styles.css"),
      import("../../styles.css"),
      import("../teamDirectory.css"),
      import("./teamSettings.css"),
    ]),
  load: () => import("../TeamDirectoryScreen").then((module) => module.TeamDirectoryScreen),
  widths: { narrow: 380, normal: 720, wide: 960 },
  height: 640,
  anchors: [{ selector: ".tset" }],
  variants: {
    customize: {
      note: "Customize as a team admin: For me and For the team, notification and composer defaults, the readable spaces with Pin, and each agent's label beside its @handle; wake shows only where granted.",
      props: base,
    },
    "open-in-cmux": {
      note: "A Slack reply handed over with Open in cmux: it names the one cmux thread its Slack thread opens, with Open thread.",
      props: { ...base, initialCustomize: false, handoff: message },
    },
    "handoff-unbound": {
      note: "A Slack thread with no cmux thread yet: the bridge starts one with the next message.",
      props: { ...base, initialCustomize: false, handoff: message, load: answer({ handoff: "unbound", slack }) },
    },
    "handoff-echo": {
      note: "cmux's own reply coming back from Slack (origin cmux): not imported again, the loop stop.",
      props: {
        ...base,
        initialCustomize: false,
        handoff: { ...message, origin: "cmux" },
        load: answer({ handoff: "echo" }),
      },
    },
    "handoff-unreadable": {
      note: "The Slack thread opens a cmux thread this person can't read: no Open thread; the handoff grants nothing.",
      props: { ...base, initialCustomize: false, handoff: message, load: answer({ ...opened, readable: false }) },
    },
    "person-only": {
      note: "A member who isn't an admin: For me only, no team scope.",
      props: { ...base, load: answer(opened, { ...settings, canEditTeam: false }) },
    },
    "agent-reads": {
      note: "An agent's connection: it reads the choices in force and changes nothing.",
      props: {
        ...base,
        load: answer(opened, { ...settings, person: undefined, canEditPerson: false, canEditTeam: false }),
      },
    },
  },
});
