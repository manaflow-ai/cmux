// The mock's state: one cmux window with a sidebar of workspaces, each a strip
// of columns (panes), each pane a row of pill tabs over a terminal or a browser.

/** A run of terminal text in one color. */
export type Seg = { t: string; c?: string; b?: boolean; bg?: string };
/** A terminal line: plain text or colored runs. */
export type Line = string | Seg[];

export type TerminalTab = {
  kind: "terminal";
  id: string;
  title: string;
  group?: string;
  lines: Line[];
  /** What the user is typing at the prompt (shown after `prompt`). */
  input: string;
  prompt: string;
  /** Hide the prompt row while a program owns the screen. */
  busy?: boolean;
  /** Unread notification dot in the tab pill (`TabUnreadMark`). */
  unread?: boolean;
};

export type BrowserTab = {
  kind: "browser";
  id: string;
  title: string;
  group?: string;
  url: string;
  /** Text typed into the address bar while it has focus. */
  typing: string | null;
  page: "loading" | "app";
};

/** cmux's New Tab: one box for a question, a command or a URL, over the wallpaper. */
export type NewTab = {
  kind: "newtab";
  id: string;
  title: string;
  group?: string;
  /** Text typed into the box. */
  typing: string;
  /** What is typed is a question: the agent chat it starts loads behind the box while it is typed. */
  chat?: boolean;
};

/**
 * An agent chat: cmux NEXT's own agent pane (feat-cmux-next's React pane, built into
 * public/next/live/chat by scripts/next-live-chat), running one scripted turn.
 */
export type AgentTab = {
  kind: "agent";
  id: string;
  title: string;
  group?: string;
};

export type Tab = TerminalTab | BrowserTab | NewTab | AgentTab;

/** A plain sidebar row (the New Tab capture's sidebar has no groups). */
export type ListRow = {
  name: string;
  pin?: boolean;
  busy?: boolean;
  alert?: boolean;
  dot?: boolean;
};

/** The window's logical size when it is not the stage's 1100x720 (it is scaled to fit). */
export type Frame = { w: number; h: number; sidebarW: number };

export type TabGroupColor = "green" | "blue" | "orange" | "purple" | "red" | "yellow" | "cyan" | "pink" | "grey";

export type TabGroup = {
  id: string;
  name: string;
  color: TabGroupColor;
  collapsed?: boolean;
};

export type Pane = {
  id: string;
  tabs: Tab[];
  groups?: TabGroup[];
  active: number;
  /** Column width in stage px. */
  width: number;
  /** Unread notification attention ring around the pane content (`PaneOverlayView`). */
  ring?: boolean;
};

export type Workspace = {
  id: string;
  name: string;
  group?: "launch" | "product";
  panes: Pane[];
  /** Strip scroll, in stage px (cmux NEXT scrolls columns, it never squeezes them). */
  scroll: number;
  focusPane: string;
  ring?: boolean;
};

export type Cursor = { x: number; y: number; dur: number; down: boolean; shown: boolean };

export type State = {
  ws: string;
  workspaces: Record<string, Workspace>;
  wallpaper: number;
  /** Logical window size, scaled to the stage; default 1100x720 with a 227 px sidebar. */
  frame?: Frame;
  /** A flat list of workspaces instead of the grouped sidebar. */
  listRows?: ListRow[];
  /** Selected row of listRows. */
  listSel?: number;
  /** The command palette (⌘⇧P): what is typed and the selected result, or null when closed. */
  palette: { query: string; sel: number } | null;
  /** Keys just pressed, shown as key caps under the window (⌘⇧P, ↓, ↩), or null. */
  keys: string[] | null;
  /** Settings › Appearance: what the palette's Appearance commands set. */
  appearance: "system" | "light" | "dark";
  /** The shown space (an index into SPACES): the sidebar's page and the dot its chip is on. */
  space: number;
  focused: boolean;
  cursor: Cursor;
  /** Bumps on every loop so keyed enter animations replay. */
  run: number;
  leaving: boolean;
};

export const STAGE_W = 1100;
export const STAGE_H = 720;
export const SIDEBAR_W = 227;
export const DIVIDER = 2;
export const CONTENT_W = STAGE_W - SIDEBAR_W - DIVIDER;
/** How far the web app strip starts scrolled (cmux NEXT scrolls columns, it never squeezes them). */
export const LEFT_SCROLL = 290;

export const SIDEBAR_ORDER: { id: string; group?: "launch" | "product"; header?: string }[] = [
  { id: "launch", header: "Launch" },
  { id: "release", group: "launch" },
  { id: "docs", group: "launch" },
  { id: "product", header: "Product" },
  { id: "web", group: "product" },
  { id: "api", group: "product" },
];

const G = "#7ee787"; // GitHub Dark green
const B = "#79c0ff"; // blue
const M = "#8b949e"; // muted
const O = "#d97757"; // agent orange
const P = "#d2a8ff"; // purple

export const colors = { G, B, M, O, P };

/** A rounded box of `w` columns around rows of colored runs. */
function box(c: string, rows: Seg[][], w = 44): Line[] {
  const len = (r: Seg[]) => r.reduce((n, s) => n + Array.from(s.t).length, 0);
  return [
    [{ t: "╭" + "─".repeat(w - 2) + "╮", c }],
    ...rows.map((r): Line => [
      { t: "│ ", c },
      ...r,
      { t: " ".repeat(Math.max(0, w - 4 - len(r))) + " │", c },
    ]),
    [{ t: "╰" + "─".repeat(w - 2) + "╯", c }],
  ];
}

const MONTHS = [
  "January",
  "February",
  "March",
  "April",
  "May",
  "June",
  "July",
  "August",
  "September",
  "October",
  "November",
  "December",
];

/**
 * `cal -y YEAR` as macOS prints it: the year, then four rows of three months,
 * each month 20 columns wide with 2 between, 6 week rows and a blank line.
 * `today` (month 0-11, day) is drawn in reverse video.
 */
export function calYear(year: number, today: [number, number]): Line[] {
  const center = (t: string, w: number) => {
    const l = Math.floor((w - t.length) / 2);
    return " ".repeat(l) + t + " ".repeat(w - l - t.length);
  };
  // One month as 8 rows of 20 cells; each cell is [text, isToday].
  const month = (m: number): [string, boolean][][] => {
    const first = new Date(year, m, 1).getDay();
    const days = new Date(year, m + 1, 0).getDate();
    const rows: [string, boolean][][] = [
      [[center(MONTHS[m], 20), false]],
      [["Su Mo Tu We Th Fr Sa", false]],
    ];
    for (let w = 0; w < 6; w++) {
      const row: [string, boolean][] = [];
      for (let d = 0; d < 7; d++) {
        const n = w * 7 + d - first + 1;
        const txt = n >= 1 && n <= days ? String(n).padStart(2) : "  ";
        if (d) row.push([" ", false]);
        row.push([txt, m === today[0] && n === today[1]]);
      }
      rows.push(row);
    }
    return rows;
  };
  const out: Line[] = [center(String(year), 64).trimEnd()];
  for (let q = 0; q < 4; q++) {
    const ms = [0, 1, 2].map((i) => month(q * 3 + i));
    for (let r = 0; r < 8; r++) {
      const segs: Seg[] = [];
      let plain = "";
      ms.forEach((mm, i) => {
        if (i) plain += "  ";
        for (const [t, hi] of mm[r]) {
          if (hi) {
            segs.push({ t: plain }, { t, c: "#0d1116", bg: "#eef2f7" });
            plain = "";
          } else plain += t;
        }
      });
      segs.push({ t: plain.trimEnd() });
      out.push(segs);
    }
    out.push("");
  }
  return out;
}

export const GIT_HELP: Line[] = [
  "     After you mastered the basic concepts, you can come back to this",
  "     page to learn what commands Git offers. You can learn more about",
  '     individual Git commands with "git help command". gitcli(7)',
  "     manual page gives you an overview of the command-line command",
  "     syntax.",
  "",
  "     A formatted and hyperlinked copy of the latest Git documentation",
  "     can be viewed at https://git.github.io/htmldocs/git.html or",
  "     https://git-scm.com/docs.",
  "",
  "OPTIONS",
  "     -v, --version",
  "         Prints the Git suite version that the git program came from.",
  "",
  "         This option is internally converted to git version ... and",
  "         accepts the same options as the git-version(1) command. If",
  "         --help is also given, it takes precedence over --version.",
  "",
  "     -h, --help",
  "         Prints the synopsis and a list of the most commonly used",
  "         commands. If the option --all or -a is given then all",
  "         available commands are printed. If a Git command is named",
  "         this option will bring up the manual page for that command.",
  "",
  "         Other options are available to control how the manual page",
  "         is displayed. See git-help(1) for more information, because",
  "         git --help ... is converted internally into git help ....",
  "",
  "     -C <path>",
  "         Run as if git was started in <path> instead of the current",
  "         working directory. When multiple -C options are given, each",
  "         subsequent non-absolute -C <path> is interpreted relative to",
  "         the preceding -C <path>. If <path> is present but empty,",
  '         e.g.  -C "", then the current working directory is left',
  "         unchanged.",
  "",
  "         This option affects options that expect path name like",
  "         --git-dir and --work-tree in that their interpretations of",
];

export const DEV_OUTPUT: Line[] = [
  "",
  [
    { t: "  VITE ", c: G, b: true },
    { t: "v8.0.0", c: G },
    { t: "  ready in ", c: M },
    { t: "212 ms", b: true },
  ],
  "",
  [
    { t: "  ➜  ", c: G },
    { t: "Local", b: true },
    { t: ":   " },
    { t: "http://localhost:", c: B },
    { t: "3000", c: B, b: true },
    { t: "/", c: B },
  ],
  [
    { t: "  ➜  ", c: M },
    { t: "Network", c: M },
    { t: ": use ", c: M },
    { t: "--host", b: true },
    { t: " to expose", c: M },
  ],
  [
    { t: "  ➜  ", c: M },
    { t: "press ", c: M },
    { t: "h + enter", b: true },
    { t: " to show help", c: M },
  ],
];

export const AGENT_LINES: Line[] = [
  ...box(O, [
    [
      { t: "✻ ", c: O },
      { t: "Welcome to Claude Code", b: true },
    ],
    [{ t: "  ~/acme/api-server", c: M }],
  ]),
  "",
  [{ t: "> ", c: M }, { t: "add rate limits to the public routes" }],
  "",
  [{ t: "● ", c: "#e6edf3" }, { t: "I'll add a token bucket to the router." }],
  "",
  [{ t: "● ", c: G }, { t: "Read", b: true }, { t: "(server/routes.ts)" }],
  [
    { t: "  ⎿  ", c: M },
    { t: "Read 184 lines", c: M },
  ],
  "",
  [{ t: "● ", c: G }, { t: "Update", b: true }, { t: "(server/routes.ts)" }],
  [
    { t: "  ⎿  ", c: M },
    { t: "Updated server/routes.ts with ", c: M },
    { t: "18", b: true },
    { t: " additions", c: M },
  ],
  [
    { t: "     ", c: M },
    { t: " 41 ", c: M },
    { t: '+import { limit } from "./limit";', c: G, bg: "#12261e" },
  ],
  [
    { t: "     ", c: M },
    { t: " 42 ", c: M },
    { t: '+app.use("/v1", limit({ rps: 20 }));', c: G, bg: "#12261e" },
  ],
  "",
];

export const AGENT_ASK: Line[] = box(B, [
  [{ t: "Bash command", b: true }],
  [{ t: "  bun test server/limit.test.ts", c: P }],
  [{ t: "Do you want to proceed?" }],
  [{ t: "❯ 1. Yes", c: B }],
  [{ t: "  2. No, tell Claude what to do", c: M }],
]);

/**
 * The question typed into the New Tab, and the chat's title. The chat page sends the same prompt
 * (scripts/next-live-chat/trajectory.ts PROMPT and TITLE).
 */
export const CHAT_PROMPT = "Add retries with backoff to the fetch helper";
export const CHAT_TITLE = "Add retries to the fetch helper";

export const AGENT_DONE: Line[] = [
  [{ t: "● ", c: G }, { t: "Bash", b: true }, { t: "(bun test server/limit.test.ts)" }],
  [
    { t: "  ⎿  ", c: M },
    { t: "✓ ", c: G },
    { t: "6 pass", c: G },
    { t: "  0 fail", c: M },
  ],
  "",
  [{ t: "● ", c: "#e6edf3" }, { t: "Done. The public routes allow 20 requests a second." }],
];

export function initialState(run = 0): State {
  const web: Workspace = {
    id: "web",
    name: "web app",
    group: "product",
    scroll: LEFT_SCROLL,
    focusPane: "w2",
    panes: [
      {
        id: "w1",
        // Wider than its slot: the strip is scrolled LEFT_SCROLL px, so the
        // column shows the last month of each row, as in the hero capture.
        width: 287 + LEFT_SCROLL,
        active: 0,
        tabs: [
          {
            kind: "terminal",
            id: "t-cal",
            title: "cal",
            lines: calYear(2026, [11, 6]),
            input: "",
            prompt: "$ ",
          },
        ],
      },
      {
        id: "w2",
        width: CONTENT_W - 287 - DIVIDER,
        active: 0,
        tabs: [{ kind: "terminal", id: "t-git", title: "git", lines: [], input: "", prompt: "$ " }],
      },
    ],
  };
  const api: Workspace = {
    id: "api",
    name: "api server",
    group: "product",
    scroll: 0,
    focusPane: "a1",
    panes: [
      {
        id: "a1",
        width: CONTENT_W,
        active: 0,
        tabs: [
          {
            kind: "terminal",
            id: "t-agent",
            title: "claude",
            lines: [[{ t: "$ ", c: M }, { t: "claude" }], "", ...AGENT_LINES],
            input: "",
            prompt: "$ ",
            busy: true,
          },
        ],
      },
    ],
  };
  const simple = (
    id: string,
    name: string,
    group: "launch" | "product" | undefined,
    text: string,
  ): Workspace => ({
    id,
    name,
    group,
    scroll: 0,
    focusPane: id + "1",
    panes: [
      {
        id: id + "1",
        width: CONTENT_W,
        active: 0,
        tabs: [
          {
            kind: "terminal",
            id: "t-" + id,
            title: "zsh",
            lines: [[{ t: "$ ", c: M }, { t: text }]],
            input: "",
            prompt: "$ ",
          },
        ],
      },
    ],
  });
  return {
    ws: "web",
    workspaces: {
      web,
      api,
      release: simple("release", "release notes", "launch", "git log --oneline v1.0..HEAD"),
      docs: simple("docs", "docs", "launch", "bun run docs:dev"),
      dotfiles: simple("dotfiles", "dotfiles", undefined, "git status"),
      blog: {
        id: "blog",
        name: "blog",
        scroll: 0,
        focusPane: "b1",
        panes: [
          {
            id: "b1",
            width: CONTENT_W,
            active: 0,
            tabs: [
              {
                kind: "terminal",
                id: "t-blog",
                title: "calendar",
                lines: [...trimBlankTail(calYear(2026, [11, 6])), "", ...LS_MAN],
                input: "",
                prompt: "$ ",
              },
            ],
          },
        ],
      },
    },
    wallpaper: 0,
    palette: null,
    keys: null,
    appearance: "system",
    space: 0,
    focused: false,
    cursor: { x: 640, y: 780, dur: 0, down: false, shown: false },
    run,
    leaving: false,
  };
}

/**
 * The spaces (feat-cmux-next design/spaces.md): each is a page of the sidebar with its own workspaces, side
 * by side in dot order; the footer's strip shows a dot per space in its color (the spaces capture's blue and
 * green) and slides its chip to the shown one.
 */
export const SPACES = [
  { id: "work", color: "#61a8fe", rows: SIDEBAR_ORDER, home: "web" },
  {
    id: "home",
    color: "#1fc461",
    rows: [{ id: "dotfiles" }, { id: "blog" }] as typeof SIDEBAR_ORDER,
    home: "blog",
  },
];

/** `man ls` below the calendar, as the spaces capture's terminal shows it. */
/** `lines` without the blank lines at its end. */
function trimBlankTail(lines: Line[]): Line[] {
  let end = lines.length;
  while (end > 0 && lines[end - 1] === "") end--;
  return lines.slice(0, end);
}

/** `man ls`'s head as a 105-column terminal shows it (the spaces capture). */
const LS_MAN: Line[] = [
  "",
  "LS(1)                                    General Commands Manual                                    LS(1)",
  "",
  "NAME",
  "     ls – list directory contents",
  "",
  "SYNOPSIS",
  "     ls [-@ABCFGHILOPRSTUWabcdefghiklmnopqrstuvwxy1%,] [--color=when] [-D format] [file ...]",
  "",
  "DESCRIPTION",
  "     For each operand that names a file of a type other than directory, ls displays its name as well as",
  "     any requested, associated information.  For each operand that names a file of type directory, ls",
  "     displays the names of files contained within that directory, as well as any requested, associated",
  "     information.",
  "",
];

/** Window backgrounds; index 0 is none (the opaque theme). */
export const WALLPAPERS = [
  { name: "None", css: "#0d1116" },
  {
    name: "Starry Night",
    css: 'center / cover no-repeat url("/next/live/starry-night.webp")',
    // Fitted to the New Tab capture: capture = 0.199 x painting + 30 per channel.
    tint: "rgba(38, 37, 39, 0.8)",
  },
  {
    name: "Dusk",
    css: "radial-gradient(120% 90% at 85% 10%, #f6a35c 0%, rgba(246,163,92,0) 45%), radial-gradient(90% 80% at 10% 90%, #6d3fd1 0%, rgba(109,63,209,0) 55%), radial-gradient(80% 70% at 60% 70%, #d1477a 0%, rgba(209,71,122,0) 60%), linear-gradient(160deg, #2a1650, #120b2a)",
  },
  {
    name: "Ocean",
    css: "radial-gradient(100% 80% at 20% 15%, #3fb7e8 0%, rgba(63,183,232,0) 50%), radial-gradient(90% 90% at 90% 80%, #1f4fd1 0%, rgba(31,79,209,0) 55%), radial-gradient(60% 60% at 55% 45%, #19c2a3 0%, rgba(25,194,163,0) 60%), linear-gradient(180deg, #08223f, #04101f)",
  },
  {
    name: "Aurora",
    css: "radial-gradient(70% 60% at 30% 25%, #2ee6a6 0%, rgba(46,230,166,0) 60%), radial-gradient(60% 70% at 75% 35%, #8f5cff 0%, rgba(143,92,255,0) 60%), radial-gradient(100% 60% at 50% 110%, #0b5d6b 0%, rgba(11,93,107,0) 70%), linear-gradient(180deg, #050b16, #071a22)",
  },
];
