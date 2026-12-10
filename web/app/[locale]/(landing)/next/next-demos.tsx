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
 * 2-3. A pair of cropped cards (Tab groups, screens, and rings; See what changed)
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

  return (
    <div className="next-chapters">
      {/* Centered editorial flagship */}
      <section className="next-ch next-ch-centered">
        <div className="next-ch-centered-head">
          <h3 className="next-ch-title is-display">{chief.title}</h3>
          <p className="next-ch-body">{chief.body}</p>
        </div>
        {/* Chief built from the real cmux NEXT components: you hand it a
            task, it follows what it remembers about you, starts Claude in a
            workspace of its own and links to it. */}
        <ChiefComponent label={name(chief.label)} />
        <ChapterPoints points={Object.values(chief.points)} columns={4} />
      </section>

      {/* Opening chapter: agents that use your computer and browser */}
      <UseAgentSwitcher
        title={use.title}
        body={use.body}
        browserLabel={name(use.browserLabel)}
        computerLabel={name(use.computerLabel)}
      />

      {/* Chapters 2 and 3: a pair of cards, each a close crop of its scene
          over a one-line caption, so neither window fills the page. */}
      <section className="next-ch next-ch-divided next-card-pair">
        <article className="next-card">
          <div className="next-card-media is-whole">
            <div className="next-card-crop is-groups">
              <GroupsScreensComponent
                label={name(
                  "cmux NEXT: a finished build rings its pane and its workspace moves to the top of the sidebar",
                )}
              />
            </div>
          </div>
          <p className="next-card-caption">
            <strong>Know which agent is done.</strong> The pane that finished lights up with a ring,
            and its workspace gets a dot and moves to the top of the sidebar.
          </p>
        </article>
        <article className="next-card">
          <div className="next-card-media">
            <div className="next-card-crop is-diff">
              <DiffViewerComponent
                label={name(
                  "cmux NEXT agent chat with an Edited files card beside Changes showing the last turn's diff",
                )}
              />
            </div>
          </div>
          <p className="next-card-caption">
            <strong>See what changed.</strong> Every turn ends with the files it edited. Read the
            diff beside the chat, undo the turn or open a PR.
          </p>
        </article>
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
