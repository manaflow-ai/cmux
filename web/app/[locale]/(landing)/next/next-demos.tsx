import { withNextEditionName } from "@/app/lib/next-edition";
import { NextVideo } from "./next-video";
import { CMUX_SCENES } from "./scenes/scene-registry";
import { UseAgentSwitcher } from "./scenes/use-agent-switcher";
import "./scenes/scenes.css";

type Point = { title: string; body: string };

type DemoCopy = {
  title: string;
  body: string;
  label: string;
  points: Record<string, Point>;
};

export type NextDemosCopy = {
  split?: DemoCopy;
  chief: DemoCopy;
  use: Omit<DemoCopy, "label"> & {
    browserLabel: string;
    computerLabel: string;
  };
  sessions: DemoCopy;
};

// Only what the agent chat and its Changes view do in cmux NEXT
// (feat-cmux-next webviews/src/agent-session/acpmux: changes/, conversation/).
const DIFF_VIEWER_POINTS: Point[] = [
  {
    title: "Last turn",
    body: ": just what the latest turn changed, or switch to uncommitted, staged or the whole branch",
  },
  {
    title: "Undo",
    body: ": put back everything a turn edited, right from its card in the chat",
  },
  {
    title: "Folded context",
    body: ": unmodified lines fold away so you read only the change",
  },
  {
    title: "Create PR",
    body: ": open a pull request from the same view",
  },
];

function ChapterPoints({
  points,
  columns = 1,
}: {
  points: Point[];
  columns?: 1 | 2 | 3 | 4;
}) {
  if (points.length === 0) return null;
  return (
    <ul className={`next-ch-points is-cols-${columns}`}>
      {points.map((point) => (
        <li key={point.title}>
          <strong>{point.title}</strong>
          <span>{point.body}</span>
        </li>
      ))}
    </ul>
  );
}

/**
 * Five spaced, varied architectural chapters built from real cmux NEXT UI components:
 * 1. Centered flagship (Chief), first
 * 2. Asymmetric copy-left split (Tab groups, screens, and rings)
 * 3. Reversed asymmetric visual-left split (See what changed: the Changes view)
 * 4. Interactive full-width switcher stage (Browser Use / Computer Use)
 * 5. Split-header wide closer (Linked chats)
 */
export function NextDemos({ copy }: { copy: NextDemosCopy }) {
  const { split, chief, use, sessions } = copy;
  const name = withNextEditionName;
  const GroupsScreensComponent = CMUX_SCENES["groups-screens"].Component;
  const DiffViewerComponent = CMUX_SCENES["diff-viewer"].Component;
  const LinkedChatsComponent = CMUX_SCENES["linked-chats"].Component;

  const groupPoints = split
    ? [split.points.splits, split.points.columns, split.points.rings, split.points.terminals].filter(
        Boolean,
      )
    : [];

  return (
    <div className="next-chapters">
      {/* Centered editorial flagship */}
      <section className="next-ch next-ch-centered">
        <div className="next-ch-centered-head">
          <h3 className="next-ch-title is-display">{chief.title}</h3>
          <p className="next-ch-body">{chief.body}</p>
        </div>
        {/* The real Chief recording (iMessage-style chat, a task handed to
            Claude, the link to its workspace), not a rebuilt scene. */}
        <div className="macro-viewport is-dark next-ch-real-video">
          <NextVideo
            name="chief"
            label={name(chief.label)}
            width={1720}
            height={1080}
            className="block h-auto w-full"
          />
        </div>
        <ChapterPoints points={Object.values(chief.points)} columns={4} />
      </section>

      {/* Opening chapter: agents that use your computer and browser */}
      <UseAgentSwitcher
        title={use.title}
        body={use.body}
        browserLabel={name(use.browserLabel)}
        computerLabel={name(use.computerLabel)}
      />

      {/* Chapter 2: Asymmetric split (copy left, oversized 3D macro right) */}
      <section className="next-ch next-ch-split next-ch-divided">
        <div className="next-ch-split-copy">
          <h3 className="next-ch-title">{split ? "Tab groups, screens, and rings" : "Tab groups"}</h3>
          <p className="next-ch-body">
            Cluster tabs and workspaces by color, switch horizontal screens, and spot finished runs
            with notification rings.
          </p>
          <ChapterPoints points={groupPoints} columns={1} />
        </div>
        <div className="next-ch-split-media">
          <GroupsScreensComponent
            label={name(
              "cmux NEXT colored tab groups, workspace groups, horizontal screens, and notification rings",
            )}
          />
        </div>
      </section>

      {/* Chapter 3: Reversed asymmetric split (oversized 3D macro left, copy right) */}
      <section className="next-ch next-ch-split is-reverse">
        <div className="next-ch-split-media">
          <DiffViewerComponent
            label={name(
              "cmux NEXT agent chat with an Edited files card beside Changes showing the last turn's diff",
            )}
          />
        </div>
        <div className="next-ch-split-copy">
          <h3 className="next-ch-title">See what changed</h3>
          <p className="next-ch-body">
            Every turn ends with the files it edited. Open them in Changes beside the chat to read
            the diff, undo the turn or open a PR.
          </p>
          <ChapterPoints points={DIFF_VIEWER_POINTS} columns={1} />
        </div>
      </section>

      {/* Chapter 5: Split-header wide closer */}
      <section className="next-ch next-ch-bookend next-ch-divided">
        <div className="next-ch-bookend-head">
          <h3 className="next-ch-title is-display">{sessions.title}</h3>
          <div className="next-ch-bookend-right">
            <p className="next-ch-body">{sessions.body}</p>
          </div>
        </div>
        <LinkedChatsComponent label={name(sessions.label)} />
        <ChapterPoints points={Object.values(sessions.points)} columns={3} />
      </section>
    </div>
  );
}
