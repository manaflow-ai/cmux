import { withNextEditionName } from "@/app/lib/next-edition";
import { ChromeScene } from "./scenes/scene-chrome";
import { GroupsScreensScene } from "./scenes/scene-groups-screens";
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

/**
 * Three small cards under the tour, each a close crop of a scene built from
 * the real cmux NEXT components over a one-line caption: notification rings
 * and the sidebar, Chrome extensions and passkeys, and Computer Use /
 * Browser Use.
 */
export function NextDemos({ copy }: { copy: NextDemosCopy }) {
  const { use } = copy;
  const name = withNextEditionName;

  return (
    <section className="next-card-row">
      <article className="next-card">
        <div className="next-card-media is-whole">
          <div className="next-card-crop is-groups">
            <GroupsScreensScene
              label={name(
                "cmux NEXT: a finished build rings its pane and its workspace moves to the top of the sidebar",
              )}
            />
          </div>
        </div>
        <p className="next-card-caption">
          <strong>Know which agent is done.</strong> A ring on the pane, a dot on its workspace, and
          it moves to the top.
        </p>
      </article>

      <article className="next-card">
        <div className="next-card-media is-whole">
          <div className="next-card-crop is-chrome">
            <ChromeScene
              label={name(
                "cmux NEXT browser split with Chrome extensions, signing in to GitHub with a passkey for Browser Use",
              )}
            />
          </div>
        </div>
        <p className="next-card-caption">
          <strong>Your Chrome, inside.</strong> Extensions and passkeys work in every browser tab,
          for you and your agents.
        </p>
      </article>

      <UseAgentSwitcher
        title="Agents that use your Mac."
        body="Mention @Computer Use or @Browser Use and it clicks for you, in the background."
        browserLabel={name(use.browserLabel)}
        computerLabel={name(use.computerLabel)}
      />
    </section>
  );
}
