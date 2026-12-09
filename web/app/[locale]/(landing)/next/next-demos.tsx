import { withNextEditionName } from "@/app/lib/next-edition";
import { DesktopStage } from "./desktop-stage";
import { NextVideo } from "./next-video";

type Point = { title: string; body: string };

type DemoCopy = {
  title: string;
  body: string;
  label: string;
  points: Record<string, Point>;
};

export type NextDemosCopy = {
  split: DemoCopy;
  chief: DemoCopy;
  use: Omit<DemoCopy, "label"> & {
    browserCaption: string;
    browserLabel: string;
    computerCaption: string;
    computerLabel: string;
  };
  sessions: DemoCopy;
};

type Clip = { name: string; label: string; caption?: string };

// The painted desktop behind each recording (DesktopStage), from #78178.
const WALLPAPERS: Record<string, [string, string]> = {
  demo: ["/next/live/bierstadt-storm-rockies.avif", "center 52%"],
  chief: ["/next/live/monet-cliff-pourville.avif", "center 40%"],
  "browser-use": ["/next/live/dahl-cloud-study.avif", "center 45%"],
  "computer-use": ["/next/live/monet-impression-sunrise.avif", "center 50%"],
  sessions: ["/next/live/bierstadt-storm-rockies.avif", "center 30%"],
};

// Recordings are 3440x2160 captures: the composer demo is encoded at
// 2200x1382, the rest at 1720x1080 (see NextVideo for the files).
function clipSize(name: string) {
  return name === "demo" ? { width: 2200, height: 1382 } : { width: 1720, height: 1080 };
}

/**
 * One demo row: what the recording shows on the side (a title, one line and
 * the features it points out, in the home page's "Title: body" list style)
 * and one or more real cmux NEXT recordings beside it, each playing as the
 * window on a painted macOS desktop.
 */
function DemoRow({ copy, clips }: { copy: Omit<DemoCopy, "label">; clips: Clip[] }) {
  return (
    <section className="grid gap-5 lg:grid-cols-[18rem_minmax(0,1fr)] lg:gap-10">
      <div className="lg:sticky lg:top-24 lg:self-start lg:pt-1">
        <h3 className="text-[17px] font-semibold tracking-tight text-foreground">
          {copy.title}
        </h3>
        <p className="mt-2 text-[15px] text-muted text-pretty" style={{ lineHeight: 1.5 }}>
          {copy.body}
        </p>
        <ul className="mt-4 space-y-2 text-[14px]" style={{ lineHeight: 1.4 }}>
          {Object.entries(copy.points).map(([key, point]) => (
            <li key={key} className="flex gap-2.5">
              <span className="shrink-0 text-muted">-</span>
              <span>
                <strong className="font-medium text-foreground">{point.title}</strong>
                <span className="text-muted">{point.body}</span>
              </span>
            </li>
          ))}
        </ul>
      </div>
      <div className="min-w-0 space-y-5">
        {clips.map((clip) => (
          <figure key={clip.name}>
            <DesktopStage
              wallpaper={WALLPAPERS[clip.name][0]}
              wallpaperPos={WALLPAPERS[clip.name][1]}
              label={withNextEditionName(clip.label)}
              winClassName="sc-win-video"
            >
              <NextVideo
                name={clip.name}
                label={withNextEditionName(clip.label)}
                {...clipSize(clip.name)}
                className="block h-full w-full object-cover"
              />
            </DesktopStage>
            {clip.caption && (
              <figcaption className="mt-2 text-xs font-medium text-muted">{clip.caption}</figcaption>
            )}
          </figure>
        ))}
      </div>
    </section>
  );
}

/** The /next demos: real cmux NEXT recordings, each with the features it shows. */
export function NextDemos({ copy }: { copy: NextDemosCopy }) {
  const { use } = copy;
  return (
    <div className="space-y-16 sm:space-y-20">
      <DemoRow copy={copy.split} clips={[{ name: "demo", label: copy.split.label }]} />
      <DemoRow copy={copy.chief} clips={[{ name: "chief", label: copy.chief.label }]} />
      <DemoRow
        copy={use}
        clips={[
          { name: "browser-use", label: use.browserLabel, caption: use.browserCaption },
          { name: "computer-use", label: use.computerLabel, caption: use.computerCaption },
        ]}
      />
      <DemoRow copy={copy.sessions} clips={[{ name: "sessions", label: copy.sessions.label }]} />
    </div>
  );
}
