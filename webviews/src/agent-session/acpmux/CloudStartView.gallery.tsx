// l10n-allow-file: gallery fixtures (a sample prompt, machine names and host words), not shipped UI.
//
// A chat starting in Cloud (CloudStartView.tsx): the person's message, then the start as metadata
// under it (step, folder, machine, secrets, network), never a modal. Compare arms shows the three
// layouts of the `cloud-start-look` experiment.
import type { ComponentProps } from "react";
import { componentEntry } from "../../gallery/format";
import type { Play } from "../../gallery/play";
import { cloudStartLook } from "./cloudStart.experiment";
import { CloudStartView } from "./CloudStartView";
import type { CloudStartProgress } from "./cloudStartProgress";
import { createGitHubPicker } from "./githubRepos";

const begun: CloudStartProgress = {
  key: "gallery",
  task: "Run the sidebar tests and fix what fails.",
  state: "starting",
  folder: "paint",
};
const known = { machine: "paint-dev", size: "4 CPU · 16 GB", secrets: 3, network: "limited" } as const;
const timing = { startedAt: 10_000, finishedAt: 12_400 } as const;
const copyProgress = {
  hasRepository: true,
  repository: "manaflow-ai/cmux",
  machine: known.machine,
  machineFinishedAt: 12_400,
  clone: { state: "running", phase: "copy", progress: { filesDone: 1_204, filesTotal: 3_310 } },
} satisfies Partial<CloudStartProgress>;
const setupRunning = {
  hasRepository: true,
  repository: "manaflow-ai/cmux",
  clone: { state: "done", ...timing },
  setup: { state: "running", status: "building" },
} satisfies Partial<CloudStartProgress>;

// Connect GitHub's fixture connection: the host opens GitHub, the page never becomes the key one again here, and
// no host says GitHub changed. Every hook is the fixture's own: the default ones read `window` when the module
// loads, and the gallery's bun runners (manifest.ts, touched.ts) load this file with no window.
const galleryGitHub = createGitHubPicker(
  async () => ({ opened: true }),
  () => () => undefined,
  () => false,
  () => () => undefined,
);

// The checklist folds behind its summary; open it to show the clone row's line.
const openChecklist: Play = async (ctx) => {
  await ctx.click({ selector: ".acpmux-cloud-start__summary" });
  await ctx.waitFor(() => ctx.document.querySelector(".acpmux-cloud-start__checklist"));
};

const showStart: Play = async (ctx) => {
  await ctx.waitFor(() => ctx.document.querySelector(".acpmux-cloud-start__summary"));
};

export default componentEntry<ComponentProps<typeof CloudStartView>>({
  id: "agent-pane.cloud-start",
  title: "Cloud start progress",
  area: "Agent pane",
  experimental: true,
  pane: true,
  covers: ["agent-session/acpmux/CloudStartView.tsx"],
  keywords: ["cloud", "machine", "start", "progress", "secrets", "network"],
  styles: () => Promise.all([import("./styles.css"), import("./conversation/conversation.css")]),
  load: () => import("./CloudStartView").then((module) => module.CloudStartView),
  widths: { narrow: 400, normal: 620, wide: 760 },
  height: 380,
  variants: {
    // The quiet view a person sees while a start is on its way (no showSteps): one line that names the
    // stage and counts its seconds live (then m:ss), never a guess at how long it usually takes. `inline` is the shipped look; the
    // `quiet-stacked-*`, `quiet-hint-*` and `quiet-thinking` variants show the other arms of
    // `cloud-start-quiet-look` on the same stages.
    "quiet-machine": {
      note: "Just sent: the line says the Cloud machine is starting, with its live seconds.",
      props: { start: { ...begun, step: "machine" } },
    },
    "quiet-copy": {
      note: "The machine is up and the project copies; with no progress reported, only its seconds.",
      props: { start: { ...begun, step: "folder", ...known } },
    },
    "quiet-copy-progress": {
      note: "The copy reports its files: the line shows them after its seconds.",
      props: { start: { ...begun, ...copyProgress } },
    },
    "quiet-setup": {
      note: "The environment's setup script runs for the first time, with its seconds.",
      props: { start: { ...begun, ...setupRunning } },
    },
    "quiet-agent": {
      note: "Last stage: the agent starts on the machine, with its seconds.",
      props: { start: { ...begun, step: "opening", agent: "Claude Code", ...known } },
    },
    "quiet-stacked-machine": {
      note: "Arm stacked: the stage and its seconds on the live line, the copy's progress (when it reports) under it.",
      props: { start: { ...begun, step: "machine" }, quietLook: "stacked" },
    },
    "quiet-stacked-setup": {
      note: "Arm stacked, the setup stage.",
      props: { start: { ...begun, ...setupRunning }, quietLook: "stacked" },
    },
    "quiet-hint-copy": {
      note: "Arm hint: the inline line over one thin segment per stage this start runs (2 of 4).",
      props: { start: { ...begun, ...copyProgress, setup: { state: "pending" } }, quietLook: "hint" },
    },
    "quiet-hint-setup": {
      note: "Arm hint, the setup stage (3 of 4).",
      props: { start: { ...begun, ...setupRunning }, quietLook: "hint" },
    },
    "quiet-thinking": {
      note: "Arm thinking (before this change): Thinking alone, no stage and no wait.",
      props: { start: { ...begun, step: "machine" }, quietLook: "thinking" },
    },
    sent: {
      note: "Just sent: the message is already in the chat shell with one compact Preparing machine line.",
      props: { start: begun },
    },
    preparing: {
      note: "The shell remains stable while the machine is being prepared; startup details stay behind the disclosure.",
      props: { start: { ...begun, step: "machine", machine: known.machine, size: known.size } },
    },
    machine: {
      note: "The host is getting a machine: the step and the machine with its size.",
      props: { start: { ...begun, step: "machine", machine: known.machine, size: known.size } },
    },
    copying: {
      note: "The folder is copying: every fact known (folder, machine, secrets, a limited network).",
      props: { start: { ...begun, step: "folder", ...known } },
    },
    opening: {
      note: "Last step: the chat opens on the machine, then this tab closes.",
      props: { start: { ...begun, step: "opening", ...known, network: "full" } },
    },
    failed: {
      note: "The start failed: the host's words where the spinner was; the message stays in the composer.",
      props: {
        start: {
          ...begun,
          step: "folder",
          ...known,
          state: "failed",
          message: "Couldn't copy paint to paint-dev: the machine stopped answering.",
        },
      },
    },
    "shots-before-clone": {
      note: "shots: before #63855, clone",
      props: {
        start: {
          ...begun,
          step: "folder",
          ...known,
          state: "failed",
          code: "cloud.folder_missing",
          message:
            "~/paint is not ready on the machine: its bootstrap failed (step repository, repository failed). Read ~/.cmux/bootstrap/bootstrap.log on the machine: cmux cloud file-read --target machine:paint-dev --path ~/.cmux/bootstrap/bootstrap.log",
        },
      },
    },
    "shots-after-clone": {
      note: "shots: after #63855, clone",
      props: {
        start: {
          ...begun,
          step: "folder",
          ...known,
          state: "failed",
          code: "cloud.clone_failed",
          message:
            "The repository did not clone on the Cloud machine, so ~/paint is not there: fatal: repository 'https://github.com/acme/paint.git/' not found",
          surface: { what: "repoDidNotClone", next: "repoAccess" },
        },
      },
    },
    "shots-before-machine": {
      note: "shots: before #63855, machine",
      props: {
        start: {
          ...begun,
          step: "folder",
          ...known,
          state: "failed",
          code: "cloud.start_failed",
          message: "Couldn't start paint-dev: the machine did not become ready.",
        },
      },
    },
    "shots-after-machine": {
      note: "shots: after #63855, machine",
      props: {
        start: {
          ...begun,
          step: "folder",
          ...known,
          state: "failed",
          code: "cloud.start_failed",
          message: "Couldn't start paint-dev: the machine did not become ready.",
          surface: { what: "machineDidNotStart", next: "retry" },
        },
      },
    },
    "shots-before-usage": {
      note: "shots: before #63855, usage",
      props: {
        start: {
          ...begun,
          step: "folder",
          ...known,
          state: "failed",
          code: "cloud.agent_start_failed",
          message: "Claude Code exited: You've hit your limit · resets 5pm",
        },
      },
    },
    "shots-after-usage": {
      note: "shots: after #63855, usage",
      props: {
        start: {
          ...begun,
          step: "folder",
          ...known,
          state: "failed",
          code: "cloud.agent_start_failed",
          message: "Claude Code exited: You've hit your limit · resets 5pm",
          surface: { what: "agentOutOfUsage", next: "waitForUsage" },
        },
      },
    },
    "shots-before-login": {
      note: "shots: before #63855, login",
      props: {
        start: {
          ...begun,
          step: "folder",
          ...known,
          state: "failed",
          code: "cloud.agent_start_failed",
          message: "Claude Code exited: Invalid API key · Please run /login",
        },
      },
    },
    "shots-after-login": {
      note: "shots: after #63855, login",
      props: {
        start: {
          ...begun,
          step: "folder",
          ...known,
          state: "failed",
          code: "cloud.agent_start_failed",
          message: "Claude Code exited: Invalid API key · Please run /login",
          surface: { what: "agentNotSignedIn", next: "agentSignIn" },
        },
      },
    },
    "failed-open": {
      note: "A failed step opens the startup disclosure so the failed row and host details are immediately visible.",
      props: {
        start: {
          ...begun,
          step: "folder",
          ...known,
          state: "failed",
          message: "Couldn't copy paint to paint-dev: the machine stopped answering.",
        },
      },
    },
    "failed-chat-not-shown": {
      note: "The start opened but its Cloud chat never drew here in a minute: the card names it, keeps the prompt, and offers Retry (reattach, no second start) and Not now.",
      props: {
        start: {
          ...begun,
          step: "opening",
          agent: "Claude Code",
          ...known,
          opened: true,
          state: "failed",
          code: "cloud_chat_not_shown",
          message: "The Cloud chat started but didn't open in this tab. Retry to open it again.",
          retryable: false,
        },
      },
    },
    "signed-out": {
      note: "The first Cloud send is kept in the composer while the inline sign-in action opens the browser callback.",
      props: {
        start: {
          ...begun,
          state: "failed",
          code: "not_signed_in",
          message: "Sign in to use Cloud.",
        },
        onSignIn: async () => undefined,
      },
    },
    "limit-model-usage": {
      note: "The month's included model usage is used: the limit's sheet, in the shared-data ask's format, over the chat's own line. Upgrade is filled and first, then Buy credits, the free shared-data switch with the server's multiple, the person's own account and This Mac.",
      height: 620,
      props: {
        start: {
          ...begun,
          state: "failed",
          code: "cloud_inference_limit",
          message: "This month's included model usage is used.",
          limit: {
            kind: "inference_zdr",
            scope: "person",
            plan: "next_plus",
            unit: "usd",
            used: 8,
            limit: 8,
            resetsAt: Date.UTC(2027, 0, 1),
            upgradeTo: "next_pro",
            credits: { kind: "inference", balance: 0, canBuy: true },
            switchTo: "retained",
            retainedMultiplier: 5,
          },
        },
        limitHandlers: { run: async () => ({}) },
        onRunHere: () => undefined,
        onDismiss: () => undefined,
      },
    },
    "limit-model-usage-window": {
      note: "The rolling five-hour window is used on a backend that sells no credits: the headline says for now, the numbers say which window and when it resets, and no line speaks of credits or purchases.",
      height: 560,
      props: {
        start: {
          ...begun,
          state: "failed",
          code: "cloud_inference_limit",
          message: "You've used up your included model usage for now.",
          limit: {
            kind: "inference_zdr",
            scope: "person",
            plan: "next_plus",
            unit: "usd",
            used: 0.5,
            limit: 0.5,
            windowHours: 5,
            resetsAt: Date.UTC(2026, 11, 7, 3, 33),
            upgradeTo: "next_pro",
            credits: { balance: 0, canBuy: false },
            switchTo: "retained",
            retainedMultiplier: 3,
          },
        },
        limitHandlers: { run: async () => ({}) },
        onDismiss: () => undefined,
      },
    },
    "consent-needed": {
      note: "The backend asks for the shared-data agreement before this start can run: the consent sheet opens over it; this card keeps the prompt and offers Review, which opens the sheet again.",
      props: {
        start: {
          ...begun,
          state: "failed",
          code: "cloud_inference_consent_needed",
          message: "Particle-1 runs in shared-data mode. Agree to it to use it.",
        },
        onReviewConsent: () => undefined,
        onRunHere: () => undefined,
        onDismiss: () => undefined,
      },
    },
    "limit-machine-minutes": {
      note: "The plan's machine minutes are used: the same sheet. Upgrade leads, then Buy credits, Retry and This Mac.",
      height: 560,
      props: {
        start: {
          ...begun,
          state: "failed",
          code: "cloud_hours_exhausted",
          message: "This month's machine minutes are used.",
          limit: {
            kind: "machine_minutes",
            scope: "team",
            plan: "next_plus",
            unit: "minutes",
            used: 6000,
            limit: 6000,
            resetsAt: Date.UTC(2027, 0, 1),
            upgradeTo: "next_pro",
            credits: { kind: "machine_minutes", balance: 0, canBuy: true },
          },
        },
        limitHandlers: { run: async () => ({}) },
        onRetry: () => undefined,
        onRunHere: () => undefined,
        onDismiss: () => undefined,
      },
    },
    "folder-too-big-repos": {
      note: "A parent of many repositories, too big to copy, refused before any machine: each repository inside it starts the same prompt there, or start with no folder. No Retry.",
      props: {
        start: {
          ...begun,
          folder: "Projects",
          state: "failed",
          code: "cloud_folder_too_big",
          refusedHere: true,
          message:
            "~/Projects is too big to copy (at least 20.1 GB in 323,831 files). Pick one of its repositories, or start without a folder.",
          tooBig: {
            folder: "~/Projects",
            repos: ["cmux", "cmux-platform-docs", "dotfiles", "leo-workspace", "paint", "work/api", "work/web"].map(
              (name) => ({
                name,
                path: `/Users/me/Projects/${name}`,
              }),
            ),
            more: false,
          },
        },
        onPickRepo: () => undefined,
        onPickFolder: () => undefined,
        onStartWithoutFolder: () => undefined,
      },
    },
    "folder-too-big-more": {
      note: "More repositories inside than the card lists: Pick a folder joins them.",
      props: {
        start: {
          ...begun,
          folder: "src",
          state: "failed",
          code: "cloud_folder_too_big",
          refusedHere: true,
          message:
            "~/src is too big to copy (at least 20 GB in 51,204 files). Pick one of its repositories, or start without a folder.",
          tooBig: {
            folder: "~/src",
            repos: Array.from({ length: 24 }, (_, index) => ({
              name: `service-${String(index + 1).padStart(2, "0")}`,
              path: `/Users/me/src/service-${index + 1}`,
            })),
            more: true,
          },
        },
        onPickRepo: () => undefined,
        onPickFolder: () => undefined,
        onStartWithoutFolder: () => undefined,
      },
    },
    "folder-too-big-short-pane": {
      note: "Twenty-four repositories in a short pane: the list scrolls inside four rows, so Pick a folder and Start without a folder stay in view.",
      height: 260,
      props: {
        start: {
          ...begun,
          folder: "src",
          state: "failed",
          code: "cloud_folder_too_big",
          refusedHere: true,
          message:
            "~/src is too big to copy (at least 20 GB in 51,204 files). Pick one of its repositories, or start without a folder.",
          tooBig: {
            folder: "~/src",
            repos: Array.from({ length: 24 }, (_, index) => ({
              name: `service-${String(index + 1).padStart(2, "0")}`,
              path: `/Users/me/src/service-${index + 1}`,
            })),
            more: true,
          },
        },
        onPickRepo: () => undefined,
        onPickFolder: () => undefined,
        onStartWithoutFolder: () => undefined,
      },
    },
    "folder-too-big-plain": {
      note: "A plain folder too big to copy with no repository inside: the limit, Pick a folder, Start without a folder.",
      props: {
        start: {
          ...begun,
          folder: "Downloads",
          state: "failed",
          code: "cloud_folder_too_big",
          refusedHere: true,
          message:
            "~/Downloads is too big to copy (at least 20 GB in 1,204 files; the limit is 20 GB or 500,000 files). Pick a smaller folder, or start without one.",
          tooBig: { folder: "~/Downloads", repos: [], more: false },
        },
        onPickFolder: () => undefined,
        onStartWithoutFolder: () => undefined,
      },
    },
    "spend-cap": {
      note: "The team's spending cap refused the machine: an admin can raise it; Run on This Mac sends the same prompt here.",
      props: {
        start: {
          ...begun,
          step: "machine",
          state: "failed",
          code: "cloud_spend_cap",
          message:
            "Your team reached its spending cap, so no Cloud machine can start. A team admin can raise it, or run this chat on this Mac.",
        },
        onRunHere: () => undefined,
        onDismiss: () => undefined,
      },
    },
    "member-budget": {
      note: "The member's own monthly budget refused the machine: an admin can raise it; Run on This Mac goes on here.",
      props: {
        start: {
          ...begun,
          step: "machine",
          state: "failed",
          code: "cloud_member_budget",
          message:
            "You've spent your monthly budget, so no Cloud machine can start. A team admin can raise it, or run this chat on this Mac.",
        },
        onRunHere: () => undefined,
        onDismiss: () => undefined,
      },
    },
    "agent-out-of-usage": {
      note: "The machine's agent (Claude) is out of usage: said as that, never as Cloud being unavailable; Run on This Mac goes on here.",
      props: {
        start: {
          ...begun,
          step: "opening",
          ...known,
          state: "failed",
          code: "cloud_start_failed",
          message: "The agent's account is out of usage. Try again later, switch accounts, or run on This Mac.",
        },
        onRunHere: () => undefined,
        onDismiss: () => undefined,
      },
    },
    "machine-not-started": {
      note: "A start that failed with no words of its own: the machine didn't start, with Retry.",
      props: {
        start: {
          ...begun,
          step: "machine",
          state: "failed",
          code: "cloud_start_failed",
          message: "The Cloud machine didn't start. Try again.",
          retryable: true,
        },
        onRetry: () => undefined,
        onRunHere: () => undefined,
      },
    },
    "repo-not-cloned": {
      note: "The repository didn't clone on the machine: the host's own sentence names it, with Retry.",
      props: {
        start: {
          ...begun,
          step: "folder",
          ...known,
          state: "failed",
          code: "cloud_start_failed",
          message: "Couldn't clone manaflow-ai/cmux on paint-dev. Check the repository's access and try again.",
          retryable: true,
        },
        onRetry: () => undefined,
      },
    },
    "cloud-disabled": {
      note: "Cloud is off in the app (cloud_disabled): a sentence, never the raw code; Run on This Mac sends the same prompt here, Not now leaves the draft.",
      props: {
        start: {
          ...begun,
          state: "failed",
          code: "cloud_disabled",
          message: "Cloud is off in this app right now, so this chat can't start on a Cloud machine.",
        },
        onRunHere: () => undefined,
        onDismiss: () => undefined,
      },
    },
    "folder-not-open": {
      note: "The pane refused a folder that isn't open in this tab: Pick a folder grants one and sends again, or start without a folder.",
      props: {
        start: {
          ...begun,
          state: "failed",
          code: "transport.path_outside_roots",
          refusedHere: true,
          message: "This folder isn't open in this tab; pick it to send it to Cloud.",
        },
        onPickFolder: () => undefined,
        onStartWithoutFolder: () => undefined,
      },
    },
    "start-failed-retry": {
      // retry-prompt-ok: Retry sends the start prompt again and starts a billed Cloud machine.
      note: "A start that failed on its way with no retry flag (the agent didn't start): Retry sends it again under the same key, Run on This Mac beside it.",
      props: {
        start: {
          ...begun,
          ...known,
          state: "failed",
          code: "cloud_start_failed",
          message: "Claude Code did not start on paint-dev.",
          machineStartedAt: timing.startedAt,
          machineFinishedAt: timing.finishedAt,
          harnessStartedAt: timing.finishedAt,
        },
        onRetry: () => undefined,
        onRunHere: () => undefined,
      },
    },
    "needs-github": {
      note: "Connecting GitHub would let the start go on (seed.needs_github): Connect GitHub opens the install, Retry runs the same start.",
      props: {
        start: {
          ...begun,
          state: "failed",
          code: "seed.needs_github",
          retryable: true,
          message: "Connect GitHub so the machine can clone manaflow-ai/cmux.",
        },
        onRetry: () => undefined,
        githubStore: galleryGitHub,
      },
    },
    "chat-starting-here": {
      note: "A chat is already starting in this tab (unavailable_now): Open a new Cloud chat carries the same prompt and folder there.",
      props: {
        start: {
          ...begun,
          state: "failed",
          code: "unavailable_now",
          refusedHere: true,
          message: "A chat is already starting in this tab. Open a new chat to start one in Cloud.",
        },
        onOpenNewCloudChat: () => undefined,
      },
    },
    "signing-in": {
      note: "The person clicked Sign in to continue: the card waits on the browser sign-in, not on Cloud.",
      props: { start: { ...begun, signingIn: true } },
    },
    "sign-in-timed-out": {
      note: "The browser sign-in never came back within its limit: the card offers sign in again.",
      props: {
        start: {
          ...begun,
          state: "failed",
          code: "not_signed_in",
          message: "Sign-in timed out. Sign in again to continue.",
        },
        onSignIn: async () => undefined,
      },
    },
    "checklist-machine": {
      note: "Cloud machine is being created; the machine step spins while later steps remain quiet.",
      props: { start: { ...begun, machineStartedAt: 10_000, machine: known.machine } },
    },
    "checklist-clone": {
      note: "A repository is being cloned into the chat folder.",
      props: {
        start: {
          ...begun,
          hasRepository: true,
          repository: "manaflow-ai/cmux",
          machine: known.machine,
          machineFinishedAt: 12_400,
          clone: { state: "running", ...timing },
        },
      },
    },
    "checklist-left-on-mac": {
      note: "A very large folder sent only a first pass: the copy row says how many files stayed on this Mac, so the copy does not read as complete.",
      props: {
        start: {
          ...begun,
          machine: known.machine,
          machineFinishedAt: 12_400,
          clone: { state: "done", phase: "complete", leftOnMac: 1204, ...timing },
        },
        showSteps: true,
      },
      play: openChecklist,
    },
    "checklist-setup-cached": {
      note: "The environment snapshot is ready, so setup completes from cache.",
      props: {
        start: {
          ...begun,
          hasRepository: true,
          repository: "manaflow-ai/cmux",
          clone: { state: "done", ...timing },
          setup: { state: "done", status: "ready", ...timing },
        },
      },
    },
    "checklist-setup-ran": {
      note: "The setup script ran for this environment, with its install timing shown on the row.",
      props: {
        start: {
          ...begun,
          hasRepository: true,
          repository: "manaflow-ai/cmux",
          clone: { state: "done", ...timing },
          setup: { state: "done", startedAt: 10_000, finishedAt: 12_400 },
        },
      },
    },
    "checklist-setup-running": {
      note: "The derived environment is still building its setup snapshot.",
      props: {
        start: {
          ...begun,
          hasRepository: true,
          repository: "manaflow-ai/cmux",
          clone: { state: "done", ...timing },
          setup: { state: "running", status: "building", startedAt: 10_000 },
        },
      },
    },
    "checklist-setup-failed": {
      note: "Setup failed and the card keeps the short log tail inline.",
      props: {
        start: {
          ...begun,
          hasRepository: true,
          repository: "manaflow-ai/cmux",
          clone: { state: "done", ...timing },
          setup: { state: "failed", status: "failed", logTail: "npm ERR! missing script: build", ...timing },
        },
      },
    },
    "recovery-setup-selected": {
      note: "A failed setup keeps its target and offers Edit cloud environment before Retry.",
      props: {
        start: {
          ...begun,
          state: "failed",
          environment: "env_selected",
          retryable: true,
          message: "Environment setup failed.",
          setup: { state: "failed", status: "failed", hasScript: true, logTail: "setup exited with status 1" },
        },
        onOpenEnvironment: () => undefined,
        onRetry: () => undefined,
      },
    },
    "recovery-setup-resolved": {
      note: "A failed setup keeps its target and offers Edit cloud environment before Retry.",
      props: {
        start: {
          ...begun,
          state: "failed",
          environment: "env_selected",
          environmentId: "env_resolved",
          retryable: true,
          message: "Environment setup failed.",
          setup: { state: "failed", status: "failed", hasScript: true, logTail: "setup exited with status 1" },
        },
        onOpenEnvironment: () => undefined,
        onRetry: () => undefined,
      },
    },
    "recovery-setup-status-only": {
      note: "A failed setup keeps its target and offers Edit cloud environment before Retry.",
      props: {
        start: {
          ...begun,
          state: "failed",
          environment: "env_selected",
          environmentId: "env_resolved",
          retryable: true,
          message: "Environment setup failed.",
          setup: { state: "pending", status: "failed", hasScript: true, logTail: "setup exited with status 1" },
        },
        onOpenEnvironment: () => undefined,
        onRetry: () => undefined,
      },
    },
    "checklist-setup-skipped": {
      note: "No setup script is configured; the link opens Edit cloud environment at Script.",
      props: {
        start: {
          ...begun,
          hasRepository: true,
          repository: "manaflow-ai/cmux",
          clone: { state: "done", ...timing },
          setup: { state: "skipped", hasScript: false },
        },
      },
    },
    "checklist-harness": {
      note: "Last step: the machine, repository and setup are done (checks) and the harness row spins, reading Starting Claude Code until it has (no start time in the fixture: a running row times against the page clock).",
      props: {
        start: {
          ...begun,
          step: "opening",
          agent: "Claude Code",
          hasRepository: true,
          repository: "manaflow-ai/cmux",
          machineStartedAt: 10_000,
          machineFinishedAt: 12_400,
          clone: { state: "done", ...timing },
          setup: { state: "done", ...timing },
        },
      },
    },
    "checklist-harness-failed": {
      note: "The harness failed to start: earlier steps keep their checks, the harness row shows the error mark.",
      props: {
        start: {
          ...begun,
          step: "opening",
          state: "failed",
          agent: "Claude Code",
          hasRepository: true,
          repository: "manaflow-ai/cmux",
          clone: { state: "done", ...timing },
          setup: { state: "done", ...timing },
          message: "Claude Code exited before the session opened.",
        },
      },
    },
    initialized: {
      note: "Once the harness starts, the checklist folds to one quiet line.",
      props: {
        start: {
          ...begun,
          initialized: true,
          agent: "Claude Code",
          harnessStartedAt: 12_400,
          harnessFinishedAt: 12_900,
        },
      },
    },
    ready: {
      note: "The remote harness is ready: the same shell shows a ready line before the live transcript takes over.",
      props: {
        start: {
          ...begun,
          initialized: true,
          agent: "Claude Code",
          harnessStartedAt: 12_400,
          harnessFinishedAt: 12_900,
        },
      },
    },
  },
  // The gallery loads no experiment without a step (format.ts validateEntries): the card is static,
  // so its one step waits for the card the arm draws.
  experiment: { definition: cloudStartLook, script: [{ name: "Show the start", run: showStart }] },
});
