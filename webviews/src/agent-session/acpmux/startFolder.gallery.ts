// l10n-allow-file: gallery fixtures (sample chats and paths), not shipped UI.
// Where a new chat starts (startFolder.tsx, cx-nn3e): picking the home folder asks once, above the
// composer in the place of the private-folder line, before any chat starts there. The host answers
// `workspace.useFolder` with the question; Send waits until the user answers.
import { agentPaneEntry } from "../../gallery/format";
import type { Play } from "../../gallery/play";
import { noChat, session } from "../../gallery/fixtures/acpmux";
import { COMPOSER_EDITOR } from "./composerSelectors";

const AGENT_HOME = "/Users/you/Library/Application Support/cmux/agent-home/6b16a112-289d-4467-9675-8e6feee99481";

const WORKTREE = "/Users/you/.cmux/worktrees/cmux/fix-sidebar";
// Pre-trusted in mock.ts (`agentTrust`), so the play exercises the clone-to-agent handoff without a trust card.
const CLONE_WORKTREE = "~/code/acpmux";

/// A GitHub repository the person added as a project (addedRepos.ts), so the folder menu lists it as a row.
const addRepo = (ctx: Parameters<Play>[0], fullName: string) =>
  ctx.document.defaultView?.localStorage.setItem(
    "cmux.acpmux.addedGitHubRepos.v1",
    JSON.stringify([{ fullName, private: true, at: Date.now() }]),
  );

/// A new chat in a project folder can create a worktree from the expanded project.
const inProject = noChat([session({ sessionId: "cmux", title: "Fix the sidebar", cwd: "/Users/you/src/cmux" })], {
  sessionId: "",
  summary: { sessionId: "", cwd: "/Users/you/src/cmux", harness: "claude", model: "claude-opus-5-5", effort: "high" },
});

const newWorktree: Play = async (ctx) => {
  await ctx.click({ selector: '[aria-label="Folder"]' });
  await ctx.waitFor(() => ctx.document.querySelector(".acpmux-location-menu"));
  await ctx.hover({ selector: ".acpmux-location-row[data-current]" });
  await ctx.click({ selector: ".acpmux-location-row[data-current] .acpmux-location-worktrees" });
  await ctx.click({ role: "option", name: "New worktree" });
};

// The home folder's row in the folder menu. Rows show the repository or folder name since #22724;
// the full path ends the row's accessible name (ComposerContext.tsx `itemLabel`) since its tooltip
// went in c0ecbb88f12 (tooltip cuts: no tooltip on an element whose text shows).
const HOME_ROW = '.acpmux-location-menu .ui-combobox-item[aria-label$="/Users/you"]';

const fresh = noChat(
  [
    session({ sessionId: "home", title: "An older chat in the home folder", cwd: "/Users/you" }),
    session({ sessionId: "cmux", title: "Fix the sidebar", cwd: "/Users/you/src/cmux" }),
  ],
  { summary: { sessionId: "", cwd: AGENT_HOME, harness: "claude", model: "claude-opus-5-5", effort: "high" } },
);

export default agentPaneEntry({
  id: "agent-pane.start-folder",
  title: "Start folder question",
  area: "Agent pane",
  height: 420,
  widths: { narrow: 400, normal: 760, wide: 760 },
  anchors: [{ selector: ".acpmux-composer-box" }],
  checks: {
    anchorMovePx: {
      value: 64,
      reason:
        "The question replaces the one-line private-folder note and may wrap, so the composer moves by its extra lines.",
    },
    layoutShiftMax: {
      value: 0.1,
      reason: "The question appears above the composer after the pick, a bounded shift by design.",
    },
  },
  covers: [
    "agent-session/acpmux/startFolder.tsx#StartFolderAsk",
    "agent-session/acpmux/startFolder.tsx#WorktreeFailure",
  ],
  variants: {
    "home-question": {
      note: "Play: pick ~ from the folder menu; the question replaces the private-folder line, with Use Home Folder and Use Private Folder.",
      ready: { newSession: true, chooseFolder: true },
      native: { "workspace.useFolder": { status: "confirm", reason: "home", cwd: "/Users/you" } },
      snapshot: fresh,
      play: async (ctx) => {
        await ctx.click({ selector: '[aria-label="Folder"]' });
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-location-menu"));
        await ctx.click({ selector: HOME_ROW });
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-start-folder-ask"));
      },
    },
    "root-refused": {
      note: "Play: a pick the host refuses (/ or a folder above home): the line says chats cannot start there and offers only the private folder.",
      ready: { newSession: true, chooseFolder: true },
      native: { "workspace.useFolder": { status: "refused", reason: "root", cwd: "/" } },
      snapshot: fresh,
      play: async (ctx) => {
        await ctx.click({ selector: '[aria-label="Folder"]' });
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-location-menu"));
        await ctx.click({ selector: HOME_ROW });
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-start-folder-ask"));
      },
    },
    "new-worktree": {
      note: "Play: New Worktree from a new chat's folder menu; the host makes the worktree on its own branch and the chat starts there (the folder chip names it).",
      ready: { newSession: true },
      native: {
        "git.worktree.create": {
          value: { root: WORKTREE, branch: "cmux/fix-sidebar", base: "main", base_commit: "4f2a9c1" },
          replayed: false,
        },
        "workspace.useFolder": { status: "ok", cwd: WORKTREE },
      },
      snapshot: inProject,
      play: async (ctx) => {
        await newWorktree(ctx);
        await ctx.waitFor(() =>
          ctx.document.querySelector('[aria-label="Folder"]')?.textContent?.includes("fix-sidebar"),
        );
      },
    },
    "worktree-creating": {
      note: "Play: New Worktree while the host is still making it: the line above the composer says Creating worktree…, then the chat starts there.",
      ready: { newSession: true },
      native: {
        "git.worktree.create": {
          value: { root: WORKTREE, branch: "cmux/fix-sidebar", base: "main", base_commit: "4f2a9c1" },
          replayed: false,
        },
        "workspace.useFolder": { status: "ok", cwd: WORKTREE },
      },
      nativeDelayMs: { "git.worktree.create": 1500 },
      snapshot: inProject,
      play: async (ctx) => {
        await newWorktree(ctx);
        await ctx.waitFor(() =>
          ctx.document.querySelector(".acpmux-worktree-creating")?.textContent?.includes("Creating worktree"),
        );
        await ctx.waitFor(() =>
          ctx.document.querySelector('[aria-label="Folder"]')?.textContent?.includes("fix-sidebar"),
        );
        if (ctx.document.querySelector(".acpmux-worktree-creating"))
          throw new Error("the creating line outlived the worktree");
      },
    },
    "github-clone-in-chat": {
      note: "Play (cmux#76281): a GitHub repository picked with This Mac, then Send while it is cloned: the prompt leaves the composer at once and the chat shows it with Preparing acme/api… as its first step; once the worktree is made the prompt goes to the agent there.",
      ready: { transport: "mock", newSession: true, cwd: "~/code/cmux" },
      native: {
        "github.status": { state: "ready", repos_scope: "all" },
        "github.repos.list": {
          repos: [{ full_name: "acme/api", private: true, default_branch: "main" }],
          truncated: false,
        },
        "github.repos.checkout": {
          value: {
            root: CLONE_WORKTREE,
            branch: "cmux/lane",
            base: "main",
            checkout: "/Users/you/cmux/repos/acme/api",
          },
          replayed: false,
        },
        "workspace.useFolder": { status: "ok", cwd: CLONE_WORKTREE },
      },
      nativeDelayMs: { "github.repos.checkout": 1500 },
      snapshot: noChat([], {
        sessionId: "",
        summary: { sessionId: "", cwd: "~/code/cmux", harness: "claude", model: "claude-opus-5-5", effort: "high" },
      }),
      checks: {
        layoutShiftMax: {
          value: 1,
          reason: "The sent prompt starts the chat in place of the empty stage and streams the mock reply.",
        },
        longFrameFailMs: {
          value: 400,
          reason: "The mock daemon starts the first session and mounts the transcript in one frame on a CI runner.",
        },
      },
      play: async (ctx) => {
        const doc = ctx.document;
        const win = doc.defaultView as
          | (Window & { cmuxGalleryLog?: { method: string; params?: Record<string, unknown> }[] })
          | null;
        await ctx.waitFor(() =>
          Boolean(doc.querySelector(".acpmux-model") && doc.querySelector('[aria-label="Folder"]')),
        );
        addRepo(ctx, "acme/api");
        try {
          await ctx.click({ selector: '[aria-label="Folder"]' });
          await ctx.waitFor(() => doc.querySelector(".acpmux-location-menu .acpmux-location-row[data-github]"));
          await ctx.click({ selector: ".acpmux-location-menu .acpmux-location-row[data-github]" });
          await ctx.waitFor(() => doc.querySelector('[aria-label="Folder"]')?.textContent?.includes("acme/api"));
          await ctx.type("1+1", { selector: COMPOSER_EDITOR });
          await ctx.press("Enter");
          const shown = () => doc.querySelector(".acpmux-local-clone-start");
          await ctx.waitFor(shown);
          if (!shown()?.querySelector(".cv-user")?.textContent?.includes("1+1"))
            throw new Error("the chat does not show the sent prompt while the repository is cloned");
          if (!shown()?.textContent?.includes("acme/api"))
            throw new Error("the clone step does not name the repository");
          // The composer is free meanwhile: the prompt left it.
          if (doc.querySelector(".acpmux-composer-box")?.textContent?.includes("1+1"))
            throw new Error("the prompt stayed in the composer");
          // Then the chat starts in the worktree and the prompt goes to the agent.
          await ctx.waitFor(() => !shown(), { capMs: 10_000 });
          await ctx.waitFor(
            () =>
              [...doc.querySelectorAll(".cv-user")].some((row) => row.textContent?.includes("1+1")) &&
              Boolean(doc.querySelector(".cv-thinking, .cv-worked, .cv-md")),
            { capMs: 10_000 },
          );
          const log = win?.cmuxGalleryLog ?? [];
          if (!log.some((entry) => entry.method === "workspace.useFolder" && entry.params?.cwd === CLONE_WORKTREE))
            throw new Error("the host did not receive workspace.useFolder for the repository's worktree");
          if (!log.some((entry) => entry.method === "acpmux session/new" && entry.params?.cwd === CLONE_WORKTREE))
            throw new Error("the chat did not start in the repository's worktree");
          if (!log.some((entry) => entry.method === "acpmux session/prompt"))
            throw new Error("the held prompt was not sent to the agent");
        } finally {
          win?.localStorage.removeItem("cmux.acpmux.addedGitHubRepos.v1");
        }
      },
    },
    "worktree-setup-runs": {
      note: "Play: New Worktree in a project whose recipe has a setup script: Creating worktree… becomes the setup line in the same row, and it stays while the setup runs.",
      ready: { newSession: true },
      native: {
        "git.worktree.create": {
          value: {
            root: WORKTREE,
            branch: "cmux/fix-sidebar",
            base: "main",
            base_commit: "4f2a9c1",
            setup: { state: "running", port: 40_010 },
          },
          replayed: false,
        },
        "git.worktree.setup": {
          root: WORKTREE,
          recipe: { setup: "bun install", run: null, teardown: null, include: [], repository: {}, files: [] },
          run: {
            state: "running",
            output: "bun install v1.3\n",
            output_start: "0",
            output_end: "17",
            setup: "bun install",
            port: 40_010,
          },
        },
        "workspace.useFolder": { status: "ok", cwd: WORKTREE },
      },
      nativeDelayMs: { "git.worktree.create": 600 },
      snapshot: inProject,
      play: async (ctx) => {
        await newWorktree(ctx);
        await ctx.waitFor(() =>
          ctx.document.querySelector('[aria-label="Folder"]')?.textContent?.includes("fix-sidebar"),
        );
        // The chat's summary still names the checkout; the line follows the worktree's setup.
        await ctx.waitFor(() =>
          ctx.document.querySelector(".acpmux-worktree-setup")?.textContent?.includes("Running setup script"),
        );
      },
    },
    "worktree-refused": {
      note: "Play: a New Worktree the host does not make: the chat keeps its folder and the line above the composer says why, with Dismiss.",
      ready: { newSession: true },
      snapshot: inProject,
      play: async (ctx) => {
        await newWorktree(ctx);
        await ctx.waitFor(() => ctx.document.querySelector('[role="alert"]'));
      },
    },
  },
});
