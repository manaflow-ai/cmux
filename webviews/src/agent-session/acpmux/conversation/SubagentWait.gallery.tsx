// l10n-allow-file: gallery fixtures for the live line's subagent wait.
// Leo, 2026-12-04, on the line's old look, a sparkle, "2" and "5s" with no shimmer: "wtf is this? waiting
// on one subagent? waiting on 2 subagents? why is it displayed like this?" `before` redraws that look;
// the others are the real live line (Thinking.tsx) saying what it waits on, in the shimmer every
// status wears, then the wait's time. Hover lists the subagents by name.
import { componentEntry } from "../../../gallery/format";
import { LiveCount } from "../summary/LiveCount";
import { Thinking } from "./Thinking";

type Props = {
  before?: boolean;
  names?: string[];
  n: number;
};

function Fixture({ before = false, names, n }: Props) {
  return (
    <div style={{ position: "relative", height: 90, padding: "16px 24px", overflow: "hidden" }}>
      {before ? (
        <div className="cv-worked cv-worked--live">
          <span className="cv-shimmer__row">
            <output className="cv-thinking is-shimmer">
              <LiveCount n={n} label={`Waiting on ${n} subagents`} />
            </output>
            <span className="cv-worked__time">5s</span>
          </span>
        </div>
      ) : (
        <Thinking since={0} now={() => 5_000} liveState="subagents" liveAgents={n} liveAgentNames={names} turnTotal />
      )}
    </div>
  );
}

export default componentEntry<Props>({
  id: "agent-pane.subagent-wait",
  title: "Live line: waiting on subagents",
  area: "Agent pane",
  pane: true,
  height: 160,
  widths: { narrow: 360, normal: 560 },
  styles: () =>
    Promise.all([import("../styles.css"), import("./conversation.css"), import("../../../ui/glass/glass.css")]),
  covers: ["agent-session/acpmux/conversation/Thinking.tsx", "agent-session/acpmux/conversation/liveWait.ts"],
  keywords: ["subagent", "wait", "waiting", "helpers", "live line", "shimmer"],
  variants: {
    before: { props: { before: true, n: 2 }, note: "Before: the mark, a bare 2 and 5s, no shimmer, no words." },
    one: { props: { n: 1, names: ["lint"] }, note: "One subagent, named." },
    pair: { props: { n: 2, names: ["lint", "tests"] }, note: "Two, both named; hover lists them." },
    many: { props: { n: 10, names: ["lint", "tests", "build"] }, note: "Many: the first named, the rest counted." },
    unnamed: { props: { n: 2 }, note: "Counted by the tray, no names known." },
  },
  load: () => Promise.resolve(Fixture),
});
