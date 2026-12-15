// `/try` in the composer: `cmux try` without a terminal (acpmux app_try_run.rs runs the same Rust path as
// the terminal command, cmux-tui cli/app/try_cmd.rs). Leo, 2026-12-01: "but how does it even work/where do
// i run it from? do i have to run it from teh app? can't i test it against another build/copy on my
// computer that may or may not already be running? what is the / command in the composer in the app for
// stuff like that".
//
//   /try 71655                      the PR in a copy beside this cmux (a PR link, branch, sha or share link too)
//   /try 71655 --app /Applications/cmux DEV x.app   against another cmux on this Mac, running or not
//   /try                            the copies there are     /try open 71655   one in front
//   /try stop 71655 | all           quit and delete          /try undo         put back an in-place try
//   /try share 71655                the line a teammate pastes
//
// The page parses the words into one typed request; acpmux checks it again against its own allowlist and
// runs it with no shell. A try runs for minutes (a copy, or a build CI makes on request), so the composer
// is free at once: the progress and the result come back as the pane's toasts and a line in the chat.

/** One typed request `_acpmux/app_try_run` takes (app_try_run.rs `argv`). */
export type TryRun =
  | { try: "run"; target: string; app?: string }
  | { try: "list" }
  | { try: "stop"; which?: string }
  | { try: "open"; which?: string }
  | { try: "undo" }
  | { try: "status" }
  | { try: "share"; target: string };

// The daemon's own checks (app_try_run.rs `valid_target`, `valid_copy`, `valid_app`).
const TARGET = /^(?:https:\/\/\S+|#?\d{1,9}|(?![./])(?!.*\.\.)[A-Za-z0-9._/+-]+)$/;
const COPY = /^#?[a-z0-9-]{1,40}$/;

function target(word: string | undefined): string | undefined {
  return word && !word.startsWith("-") && word.length <= 400 && TARGET.test(word) ? word : undefined;
}

function copyName(word: string | undefined): string | undefined {
  return word && !word.startsWith("-") && COPY.test(word) ? word : undefined;
}

function appPath(text: string): string | undefined {
  let path = text.trim();
  if (path.length >= 2 && (path[0] === '"' || path[0] === "'") && path.at(-1) === path[0]) path = path.slice(1, -1);
  path = path.replace(/\/+$/, "");
  return path.startsWith("/") && path.endsWith(".app") && !path.includes("/../") ? path : undefined;
}

/** The request `/try ARGS` stands for, or undefined when the words are not one. */
export function tryRequest(args: string | undefined): TryRun | undefined {
  const text = (args ?? "").trim();
  if (!text || text === "list") return { try: "list" };
  // `--app PATH` (or `--app=PATH`): the rest of the line, as a path with spaces in it is typed.
  const app = /\s--app(?:=|\s+)(.+)$/s.exec(` ${text}`);
  const words = (app ? ` ${text}`.slice(0, app.index) : text).trim().split(/\s+/).filter(Boolean);
  const [verb, second, ...rest] = words;
  const only = (request: TryRun, extra: string[]) => (extra.length || app ? undefined : request);
  switch (verb) {
    case "undo":
    case "status":
      return only({ try: verb }, words.slice(1));
    case "stop":
    case "open": {
      if (second === undefined) return only({ try: verb }, rest);
      const which = copyName(second);
      return which ? only({ try: verb, which }, rest) : undefined;
    }
    case "share": {
      const shared = target(second);
      return shared ? only({ try: "share", target: shared }, rest) : undefined;
    }
  }
  const named = target(verb);
  if (!named) return undefined;
  if (second === "--share") return only({ try: "share", target: named }, rest);
  if (second !== undefined) return undefined;
  if (!app) return { try: "run", target: named };
  const path = appPath(app[1] ?? "");
  return path ? { try: "run", target: named, app: path } : undefined;
}

/** What the pane needs to run `/try` and say how it went. */
export type TryDeps = {
  client:
    | { servesAppTryRun: boolean; appTryRun(run: TryRun): Promise<{ ok: boolean; output: string; line?: string }> }
    | undefined;
  /** A toast by the composer: neutral news, or an error drawn as one. */
  toast(text: string, tone: "neutral" | "error"): void;
  /** A line in the shown chat, when there is one: the whole result, which outlives a toast. */
  note?(text: string): void;
  t(key: TryStringKey, values?: Record<string, string>): string;
};

export type TryStringKey =
  | "composer.cmuxTryUsage"
  | "composer.cmuxTryUnavailable"
  | "tryCommand.running"
  | "tryCommand.failed"
  | "tryCommand.shareLine";

/**
 * Runs `/try ARGS`: a string is the composer's refusal (the draft stays); `true` means it started, and
 * its words come back through `deps` when it ends.
 */
export function runTryCommand(args: string | undefined, deps: TryDeps): string | true {
  const request = tryRequest(args);
  if (!request) return deps.t("composer.cmuxTryUsage");
  const client = deps.client;
  if (!client?.servesAppTryRun) return deps.t("composer.cmuxTryUnavailable");
  if (request.try === "run") deps.toast(deps.t("tryCommand.running", { target: request.target }), "neutral");
  void client.appTryRun(request).then(
    (result) => report(request, result, deps),
    (error: unknown) => report(request, { ok: false, output: error instanceof Error ? error.message : "" }, deps),
  );
  return true;
}

function report(request: TryRun, result: { ok: boolean; output: string; line?: string }, deps: TryDeps): void {
  if (request.try === "share" && result.ok && result.line) {
    const text = deps.t("tryCommand.shareLine", { line: result.line });
    deps.toast(text, "neutral");
    deps.note?.(text);
    return;
  }
  const words = result.output.trim();
  if (!result.ok) {
    const text = deps.t("tryCommand.failed", { why: words || "?" });
    deps.toast(text, "error");
    deps.note?.(text);
    return;
  }
  if (!words) return;
  // The CLI's own words (plain, localized in Rust): what opened, that this cmux was not touched, and
  // how to switch to it or get rid of it. The toast shows the first line; the chat keeps the whole.
  deps.toast(words.split("\n")[0] ?? words, "neutral");
  deps.note?.(words);
}
