"use client";

import { useEffect, useRef, useState, type KeyboardEvent } from "react";

/** One run of text in a terminal line, with the few SGR styles the shell uses. */
type Span = { text: string; color?: string; bold?: boolean; dim?: boolean };
type Line = Span[];
type Entry = { command: string; output: Line[] };

const PROMPT = "dev@MacBook cmux % ";

// `cmux welcome` (CLI/cmux.swift printWelcome): the gradient logo, then
// shortcuts and links, in the dark-mode palette.
const C = [
  "#00d4ff",
  "#18b5fa",
  "#3096f5",
  "#4877f1",
  "#6058ef",
  "#6e49ee",
  "#7c3aed",
];
const TAGLINE = "#82828c";
const plain = (text: string): Line => [{ text }];
const shortcut = (keys: string, label: string): Line => [
  { text: "  " },
  { text: keys, bold: true },
  { text: `${" ".repeat(Math.max(1, 20 - keys.length))}${label}`, dim: true },
];
const link = (label: string, value: string): Line => [
  { text: "  " },
  { text: label, bold: true },
  { text: `${" ".repeat(Math.max(1, 20 - label.length))}${value}`, dim: true },
];
const run = (command: string, after: string): Line => [
  { text: "  Run ", dim: true },
  { text: command, bold: true },
  { text: ` ${after}`, dim: true },
];

const WELCOME: Line[] = [
  plain(""),
  [{ text: "  ::", color: C[0] }],
  [
    { text: "    ::::", color: C[1] },
    { text: "              " },
    { text: "c", color: C[0] },
    { text: "m", color: C[1] },
    { text: "u", color: C[2] },
    { text: "x", color: C[6] },
  ],
  [{ text: "      ::::::", color: C[2] }],
  [
    { text: "        ::::::", color: C[3] },
    { text: "        " },
    { text: "the open source terminal", color: TAGLINE },
  ],
  [
    { text: "      ::::::", color: C[4] },
    { text: "          " },
    { text: "built for coding agents", color: TAGLINE },
  ],
  [{ text: "    ::::", color: C[5] }],
  [{ text: "  ::", color: C[6] }],
  plain(""),
  [{ text: "  " }, { text: "Shortcuts", bold: true }],
  shortcut("⌘N", "New workspace"),
  shortcut("⌘T", "New tab"),
  shortcut("⌘P", "Go to Workspace…"),
  shortcut("⌘D", "Split Right"),
  shortcut("⌘⇧D", "Split Down"),
  shortcut("⌘⇧P", "Command Palette…"),
  shortcut("⌘⇧L", "New browser"),
  plain(""),
  link("Docs", "https://cmux.com/docs"),
  link(
    "GitHub",
    "https://github.com/manaflow-ai/cmux (please leave a star ⭐)",
  ),
  plain(""),
  run("cmux --help", "for all commands."),
  plain(""),
];

const HELP: Line[] = [
  plain("cmux - the open source terminal built for coding agents"),
  plain(""),
  [{ text: "Usage:", bold: true }, { text: " cmux <command>" }],
  plain(""),
  [
    { text: "  welcome", bold: true },
    { text: "      Show the welcome screen", dim: true },
  ],
  [
    { text: "  new-split", bold: true },
    { text: "    Split the focused pane", dim: true },
  ],
  [
    { text: "  browser", bold: true },
    { text: "      Open a browser tab", dim: true },
  ],
  [
    { text: "  notify", bold: true },
    { text: "       Ring this workspace", dim: true },
  ],
  [
    { text: "  shortcuts", bold: true },
    { text: "    Edit shortcuts", dim: true },
  ],
];

const AGENT_LINES = (cmd: string): Line[] => [
  [
    { text: `${cmd} ` },
    { text: "would start here, like in any Ghostty terminal.", dim: true },
  ],
  [{ text: "Download cmux to run it for real.", dim: true }],
];

function cmuxCommand(args: string[]): Line[] {
  const rest = args.join(" ");
  if (!rest || rest === "welcome") return WELCOME;
  if (rest === "--help" || rest === "help") return HELP;
  if (rest.startsWith("notify")) return [plain("Notified this workspace.")];
  return [plain(`cmux: unknown command '${args[0]}'. Run cmux --help.`)];
}

function gitCommand(args: string[]): Line[] {
  if (args[0] !== "status")
    return [plain(`git: '${args[0] ?? ""}' is not available in this demo.`)];
  return [
    plain("On branch main"),
    plain("Your branch is up to date with 'origin/main'."),
    plain(""),
    plain("nothing to commit, working tree clean"),
  ];
}

// The made-up commands the shell answers; anything else is not found.
const COMMANDS: Record<string, (args: string[]) => Line[]> = {
  "": () => [],
  cmux: cmuxCommand,
  git: gitCommand,
  help: () => [
    plain("Try: cmux welcome, cmux --help, ls, git status, echo, clear"),
  ],
  ls: () => [plain("CLI  README.md  Resources  Sources  web")],
  pwd: () => [plain("/Users/dev/cmux")],
  whoami: () => [plain("dev")],
  echo: (args) => [plain(args.join(" "))],
  date: () => [plain(new Date().toString())],
  claude: () => AGENT_LINES("claude"),
  codex: () => AGENT_LINES("codex"),
  opencode: () => AGENT_LINES("opencode"),
  gemini: () => AGENT_LINES("gemini"),
};

function respond(input: string): Line[] | "clear" {
  const [cmd = "", ...args] = input.trim().split(/\s+/);
  if (cmd === "clear") return "clear";
  const run = Object.hasOwn(COMMANDS, cmd) ? COMMANDS[cmd] : null;
  return run ? run(args) : [plain(`zsh: command not found: ${cmd}`)];
}

function renderLine(line: Line, key: number) {
  return (
    <div key={key} className="cm-term-line">
      {line.length === 0 || line.every((s) => !s.text)
        ? " "
        : line.map((span, i) => (
            <span
              key={i}
              style={{
                color: span.color,
                fontWeight: span.bold ? 700 : undefined,
                opacity: span.dim ? 0.62 : undefined,
              }}
            >
              {span.text}
            </span>
          ))}
    </div>
  );
}

/**
 * A Ghostty pane you can type in: it opens on `cmux welcome`, then runs a
 * few made-up commands (cmux --help, ls, git status, echo, clear). Keys stay
 * in the shell except ⌘ shortcuts, which still reach the demo window.
 */
export function FakeShell({ focused }: { focused: boolean }) {
  const [entries, setEntries] = useState<Entry[]>([
    { command: "cmux welcome", output: WELCOME },
  ]);
  const [input, setInput] = useState("");
  const [recall, setRecall] = useState<number | null>(null);
  const bodyRef = useRef<HTMLDivElement>(null);
  const inputRef = useRef<HTMLInputElement>(null);

  useEffect(() => {
    const el = bodyRef.current;
    if (el && entries.length > 1) el.scrollTop = el.scrollHeight;
  }, [entries]);

  const submit = () => {
    const result = respond(input);
    setRecall(null);
    setInput("");
    if (result === "clear") {
      setEntries([]);
      return;
    }
    setEntries((all) => [...all, { command: input, output: result }]);
  };

  const onKeyDown = (event: KeyboardEvent<HTMLInputElement>) => {
    if (event.metaKey) return;
    event.stopPropagation();
    const history = entries.map((e) => e.command).filter(Boolean);
    if (event.key === "Enter") {
      event.preventDefault();
      submit();
    } else if (event.ctrlKey && event.key.toLowerCase() === "l") {
      event.preventDefault();
      setEntries([]);
    } else if (event.ctrlKey && event.key.toLowerCase() === "c") {
      event.preventDefault();
      setEntries((all) => [...all, { command: `${input}^C`, output: [] }]);
      setInput("");
    } else if (event.key === "ArrowUp" && history.length > 0) {
      event.preventDefault();
      const next =
        recall === null ? history.length - 1 : Math.max(0, recall - 1);
      setRecall(next);
      setInput(history[next]);
    } else if (event.key === "ArrowDown" && recall !== null) {
      event.preventDefault();
      const next = recall + 1;
      setRecall(next >= history.length ? null : next);
      setInput(next >= history.length ? "" : history[next]);
    }
  };

  return (
    <div
      className="cm-term-body cm-term-shell"
      ref={bodyRef}
      data-tour="term-shell"
      onClick={() => {
        if (!window.getSelection()?.toString())
          inputRef.current?.focus({ preventScroll: true });
      }}
    >
      {entries.map((entry, i) => (
        <div key={i}>
          <div className="cm-term-line">
            <span className="cm-term-prompt-prefix">{PROMPT}</span>
            {entry.command}
          </div>
          {entry.output.map(renderLine)}
        </div>
      ))}
      <div className="cm-term-line cm-term-cmd-row">
        <span className="cm-term-prompt-prefix">{PROMPT}</span>
        <span className="cm-term-typed">{input}</span>
        <span
          className={`cm-term-block-cursor${focused ? " is-focused" : ""}`}
          aria-hidden="true"
        />
        <input
          ref={inputRef}
          className="cm-term-shell-input"
          aria-label="Terminal input"
          onFocus={() => {
            const el = bodyRef.current;
            if (el) el.scrollTop = el.scrollHeight;
          }}
          autoComplete="off"
          autoCapitalize="off"
          autoCorrect="off"
          spellCheck={false}
          value={input}
          onChange={(event) => {
            setInput(event.target.value);
            setRecall(null);
          }}
          onKeyDown={onKeyDown}
        />
      </div>
    </div>
  );
}
