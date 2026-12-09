import { withNextEditionName } from "@/app/lib/next-edition";
import { DesktopStage } from "./desktop-stage";
import { StageWindows, type StageWindow } from "./stage-windows";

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
    browserLabel: string;
    computerLabel: string;
  };
  sessions: DemoCopy;
};

// The painted desktop behind each demo (DesktopStage), from #78178.
const WALLPAPERS = {
  split: ["/next/live/bierstadt-storm-rockies.avif", "center 52%"],
  chief: ["/next/live/monet-cliff-pourville.avif", "center 40%"],
  use: ["/next/live/dahl-cloud-study.avif", "center 45%"],
  sessions: ["/next/live/bierstadt-storm-rockies.avif", "center 30%"],
} as const;

// One recording fills the 920x540 window space; two share it, Computer Use
// in the top-left corner and Browser Use in the bottom-right.
const single = (name: string, label: string): StageWindow[] => [
  { name, label, x: 30, y: 0, width: 860, height: 540 },
];

/**
 * One demo row: what the recording shows on the side (a title, one line and
 * the features it points out, in the home page's "Title: body" list style)
 * beside a painted macOS desktop whose windows are real cmux NEXT recordings
 * you can drag around and bring to the front.
 */
function DemoRow({
  copy,
  wallpaper,
  label,
  windows,
}: {
  copy: Omit<DemoCopy, "label">;
  wallpaper: readonly [string, string];
  label: string;
  windows: StageWindow[];
}) {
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
      <div className="min-w-0">
        <DesktopStage wallpaper={wallpaper[0]} wallpaperPos={wallpaper[1]} label={label} windows>
          <StageWindows windows={windows} />
        </DesktopStage>
      </div>
    </section>
  );
}

/** The /next demos: real cmux NEXT recordings, each with the features it shows. */
export function NextDemos({ copy }: { copy: NextDemosCopy }) {
  const { split, chief, use, sessions } = copy;
  const name = withNextEditionName;
  return (
    <div className="space-y-16 sm:space-y-20">
      <DemoRow
        copy={split}
        wallpaper={WALLPAPERS.split}
        label={name(split.label)}
        windows={single("demo", name(split.label))}
      />
      <DemoRow
        copy={chief}
        wallpaper={WALLPAPERS.chief}
        label={name(chief.label)}
        windows={single("chief", name(chief.label))}
      />
      <DemoRow
        copy={use}
        wallpaper={WALLPAPERS.use}
        label={`${name(use.browserLabel)}; ${name(use.computerLabel)}`}
        windows={[
          // Back to front: Computer Use sits on top.
          { name: "browser-use", label: name(use.browserLabel), x: 280, y: 138, width: 640, height: 402 },
          { name: "computer-use", label: name(use.computerLabel), x: 0, y: 0, width: 640, height: 402 },
        ]}
      />
      <DemoRow
        copy={sessions}
        wallpaper={WALLPAPERS.sessions}
        label={name(sessions.label)}
        windows={single("sessions", name(sessions.label))}
      />
    </div>
  );
}
