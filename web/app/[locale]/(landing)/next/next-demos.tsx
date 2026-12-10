import { withNextEditionName } from "@/app/lib/next-edition";
import type { ReactNode } from "react";
import { ChiefMock } from "./chief-mock";
import { DemoChapters, type Keycap } from "./demo-chapters";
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

// When each feature of the first demo is on screen in demo.mp4 (31 s): the
// New Tab composer, the ⌘D / ⇧⌘D splits, Codex in a terminal, the model
// picker, the Chrome extensions page, then browsing while the agent answers.
const CMD: Keycap = { symbol: "⌘", name: "command" };
const SHIFT: Keycap = { symbol: "⇧", name: "shift" };
const SPLIT_CHAPTERS: { key: string; at: number; shortcuts?: Keycap[][] }[] = [
  { key: "ask", at: 0, shortcuts: [[CMD, { symbol: "T" }]] },
  {
    key: "split",
    at: 2.5,
    shortcuts: [
      [CMD, { symbol: "D" }],
      [SHIFT, CMD, { symbol: "D" }],
    ],
  },
  { key: "terminal", at: 6 },
  { key: "models", at: 10 },
  { key: "extensions", at: 16 },
  { key: "keepGoing", at: 24 },
];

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
  windows = [],
  stage,
}: {
  copy: Omit<DemoCopy, "label">;
  wallpaper: readonly [string, string];
  label: string;
  /** Recordings as windows; or `stage`, the stage's own window. */
  windows?: StageWindow[];
  stage?: ReactNode;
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
          {stage ?? <StageWindows windows={windows} />}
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
      <DemoChapters
        title={split.title}
        body={split.body}
        chapters={SPLIT_CHAPTERS.map((chapter) => ({ ...chapter, ...split.points[chapter.key] }))}
      >
        <DesktopStage
          wallpaper={WALLPAPERS.split[0]}
          wallpaperPos={WALLPAPERS.split[1]}
          label={name(split.label)}
          windows
        >
          <StageWindows windows={single("demo", name(split.label))} />
        </DesktopStage>
      </DemoChapters>
      <DemoRow
        copy={chief}
        wallpaper={WALLPAPERS.chief}
        label={name(chief.label)}
        stage={<ChiefMock label={name(chief.label)} />}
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
