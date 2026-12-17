import { expect, test } from "bun:test";
import { runTryCommand, tryRequest, type TryDeps, type TryRun } from "./tryCommand";

// Leo, 2026-12-01: "what is the / command in the composer in the app for stuff like that". `/try` is
// `cmux try` with no terminal: each form becomes one typed request acpmux checks again (app_try_run.rs).
test("/try's words become one typed cmux try request", () => {
  expect(tryRequest("")).toEqual({ try: "list" });
  expect(tryRequest("list")).toEqual({ try: "list" });
  expect(tryRequest("71655")).toEqual({ try: "run", target: "71655" });
  expect(tryRequest("#71655")).toEqual({ try: "run", target: "#71655" });
  expect(tryRequest("https://github.com/manaflow-ai/cmux/pull/71655")).toEqual({
    try: "run",
    target: "https://github.com/manaflow-ai/cmux/pull/71655",
  });
  expect(tryRequest("lane/app-try")).toEqual({ try: "run", target: "lane/app-try" });
  expect(tryRequest("dfacd06e6751")).toEqual({ try: "run", target: "dfacd06e6751" });
  // Against another cmux on this Mac, running or not; a path with spaces as typed.
  expect(tryRequest("71655 --app /Applications/cmux DEV my tag.app")).toEqual({
    try: "run",
    target: "71655",
    app: "/Applications/cmux DEV my tag.app",
  });
  expect(tryRequest(`71655 --app="/Applications/cmux NIGHTLY.app"`)).toEqual({
    try: "run",
    target: "71655",
    app: "/Applications/cmux NIGHTLY.app",
  });
  expect(tryRequest("stop")).toEqual({ try: "stop" });
  expect(tryRequest("stop all")).toEqual({ try: "stop", which: "all" });
  expect(tryRequest("stop 71655")).toEqual({ try: "stop", which: "71655" });
  expect(tryRequest("open pr-71655")).toEqual({ try: "open", which: "pr-71655" });
  expect(tryRequest("undo")).toEqual({ try: "undo" });
  expect(tryRequest("status")).toEqual({ try: "status" });
  expect(tryRequest("share 71655")).toEqual({ try: "share", target: "71655" });
  expect(tryRequest("71655 --share")).toEqual({ try: "share", target: "71655" });
});

test("/try refuses words that are not one request, never passing a flag on", () => {
  for (const words of [
    "--help",
    "71655 72000",
    "71655 --app relative.app",
    "71655 --app /Applications/cmux",
    "undo now",
    "stop --all",
    "../etc",
    "a..b",
    "71655; rm -rf ~",
    "undo --app /Applications/cmux NIGHTLY.app",
  ])
    expect(tryRequest(words)).toBeUndefined();
});

function deps(result: Promise<{ ok: boolean; output: string; line?: string }>, serves = true) {
  const toasts: [string, string][] = [];
  const notes: string[] = [];
  const sent: TryRun[] = [];
  const d: TryDeps = {
    client: {
      servesAppTryRun: serves,
      appTryRun: (run) => {
        sent.push(run);
        return result;
      },
    },
    toast: (text, tone) => toasts.push([text, tone]),
    note: (text) => notes.push(text),
    t: (key, values) => `${key}${values ? ` ${JSON.stringify(values)}` : ""}`,
  };
  return { d, toasts, notes, sent };
}

test("/try starts at once and says what opened, and how to get back, when it ends", async () => {
  const words =
    "Opened cmux PR #71655 beside your cmux. Your own cmux was not touched.\n  get rid of it: cmux try stop 71655";
  const { d, toasts, notes, sent } = deps(Promise.resolve({ ok: true, output: words }));
  expect(runTryCommand("71655", d)).toBe(true);
  expect(sent).toEqual([{ try: "run", target: "71655" }]);
  expect(toasts[0]).toEqual(['tryCommand.running {"target":"71655"}', "neutral"]);
  await Promise.resolve();
  await Promise.resolve();
  expect(toasts[1]).toEqual(["Opened cmux PR #71655 beside your cmux. Your own cmux was not touched.", "neutral"]);
  expect(notes).toEqual([words]);
});

test("/try says why it failed, in cmux try's own words", async () => {
  const why = "No cmux checkout here, and `cmux try` could not get its own: offline. Set CMUX_APP_TRY_REPO.";
  const { d, toasts, notes } = deps(Promise.resolve({ ok: false, output: why }));
  expect(runTryCommand("stop all", d)).toBe(true);
  await Promise.resolve();
  await Promise.resolve();
  expect(toasts).toEqual([[`tryCommand.failed ${JSON.stringify({ why })}`, "error"]]);
  expect(notes).toHaveLength(1);
});

test("/try share gives the line; an old daemon or bad words keep the draft with why", async () => {
  const { d, notes } = deps(Promise.resolve({ ok: true, output: "", line: "cmux try 71655" }));
  expect(runTryCommand("share 71655", d)).toBe(true);
  await Promise.resolve();
  await Promise.resolve();
  expect(notes).toEqual([`tryCommand.shareLine ${JSON.stringify({ line: "cmux try 71655" })}`]);
  expect(runTryCommand("--help", deps(Promise.resolve({ ok: true, output: "" })).d)).toBe("composer.cmuxTryUsage");
  expect(runTryCommand("71655", deps(Promise.resolve({ ok: true, output: "" }), false).d)).toBe(
    "composer.cmuxTryUnavailable",
  );
});
