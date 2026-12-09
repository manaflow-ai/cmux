import { withNextEditionName } from "@/app/lib/next-edition";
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

const DIFF_VIEWER_POINTS: Point[] = [
  {
    title: "Last-turn diffs",
    body: ": switch between changes from the latest turn or the full branch",
  },
  {
    title: "Inline file cards",
    body: ": jump to any edit, preview it, or undo right from the chat turn",
  },
  {
    title: "Collapsed context",
    body: ": unmodified lines fold away so you only scan what changed",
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
 * 1. Centered flagship (Chief)
 * 2. Asymmetric copy-left split (Tab groups, screens, and rings)
 * 3. Reversed asymmetric visual-left split (Built-in diff viewer)
 * 4. Interactive full-width switcher stage (Browser Use / Computer Use)
 * 5. Split-header wide closer (Linked chats)
 */
export function NextDemos({ copy }: { copy: NextDemosCopy }) {
  const { split, chief, use, sessions } = copy;
  const name = withNextEditionName;
  const ChiefComponent = CMUX_SCENES.chief.Component;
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
      {/* Chapter 1: Centered editorial flagship */}
      <section className="next-ch next-ch-centered">
        <div className="next-ch-centered-head">
          <h3 className="next-ch-title is-display">{chief.title}</h3>
          <p className="next-ch-body">{chief.body}</p>
        </div>
        <ChiefComponent label={name(chief.label)} />
        <ChapterPoints points={Object.values(chief.points)} columns={4} />
      </section>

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
              "cmux NEXT built-in diff viewer beside an agent chat with inline edited file cards",
            )}
          />
        </div>
        <div className="next-ch-split-copy">
          <h3 className="next-ch-title">Built-in diff viewer</h3>
          <p className="next-ch-body">
            Review every agent edit per turn beside your chat with inline undo, folded unmodified
            lines, and syntax-highlighted hunks.
          </p>
          <ChapterPoints points={DIFF_VIEWER_POINTS} columns={1} />
        </div>
      </section>

      {/* Chapter 4: Interactive full-width switcher stage */}
      <div className="next-ch-divided">
        <UseAgentSwitcher
          title={use.title}
          body={use.body}
          browserLabel={name(use.browserLabel)}
          computerLabel={name(use.computerLabel)}
          points={Object.values(use.points)}
        />
      </div>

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
