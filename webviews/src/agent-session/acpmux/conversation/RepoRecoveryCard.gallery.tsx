// l10n-allow-file: gallery-only recovery fixtures and the rejected alternatives' copy.
import { componentEntry } from "../../../gallery/format";
import { RepoRecoveryCard, RepoRecoveryCardView } from "../../../chat/transcript/conversation/RepoRecoveryCard";
import {
  repoRecoveryView,
  type RepoRecovery,
  type RepoRecoveryPhase,
  type RepoRecoveryView,
} from "../../../chat/transcript/conversation/repoRecoveryCardModel";

/// `phase`: the card as it ships, started in that phase. `alt`: a rejected alternative, drawn with
/// the same component and classes so the comparison is fair. `outcomes`: the shipped later lines.
type Props = { recovery: RepoRecovery; phase?: RepoRecoveryPhase; alt?: RepoRecoveryView; outcomes?: boolean };

const retry = {
  action: "cloud.repo.add",
  args: { session: "cloud-demo", repo: "acme/cmux-platform" },
  wait_action: "cloud.repo.wait_github",
};
const needsGithub: RepoRecovery = {
  code: "repo.needs_github",
  installUrl: "https://github.com/apps/cmux/installations/new",
  retry,
};
const needsGithubNoUrl: RepoRecovery = { code: "repo.needs_github", retry };
/// No access carries the same add as its retry, with no GitHub wait (cloud_repos engine `add`): access is granted on
/// GitHub, never by a connect this Mac can wait for.
const noAccess: RepoRecovery = {
  code: "repo.no_access",
  org: "acme",
  installUrl: "https://github.com/apps/cmux/installations/new",
  retry: { action: "cloud.repo.add", args: { session: "cloud-demo", repo: "acme/cmux-platform" } },
};
const { installUrl: _link, ...noAccessNoLink } = noAccess;
const ambiguous: RepoRecovery = {
  code: "repo.ambiguous",
  choices: [
    { fullName: "acme/cmux-platform", private: true, source: "recent" },
    { fullName: "manaflow-ai/cmux-platform", source: "installation" },
  ],
  retry: { action: "cloud.repo.add", args: { session: "cloud-demo", repo: "cmux-platform" } },
};

/** A countdown 45 s from the capture, as a wait a quarter of the way through. */
const soon = () => Date.now() + 45_000;
const literal = (text: string) => ({ literal: text });
const reopen = { id: "reopen" as const, label: { key: "cloudRepository.openGithubAgain" as const } };
// retry-prompt-ok: the failed attach's Try again, kept: it runs cloud.repo.add again.
const tryAgain = { id: "retry" as const, label: { key: "cloudRepository.tryAgain" as const } };
const connect = { id: "connect" as const, label: { key: "cloudRepository.connect" as const } };
const installOn = { id: "connect" as const, label: literal("Install on acme") };
const requestAccess = { id: "requestAccess" as const, label: { key: "cloudRepository.requestAccess" as const } };

export default componentEntry<Props>({
  id: "agent-pane.repo-recovery",
  title: "Cloud repository recovery",
  area: "Agent pane",
  pane: true,
  height: 260,
  widths: { narrow: 360, normal: 560, wide: 720 },
  covers: ["agent-session/acpmux/conversation/RepoRecoveryCard.tsx#RepoRecoveryCard"],
  styles: () => import("../../../chat/transcript/conversation/conversation.css"),
  load: async () =>
    function RepoRecoveryGallery({ recovery, phase, alt, outcomes }: Props) {
      const lines = (phases: RepoRecoveryPhase[]) =>
        phases.map((item) => {
          const view = repoRecoveryView(recovery, item);
          return view && <RepoRecoveryCardView key={item.kind} view={view} />;
        });
      return (
        <div style={{ padding: "24px", display: "grid", gap: 8 }}>
          {alt ? <RepoRecoveryCardView view={alt} /> : <RepoRecoveryCard recovery={recovery} initialPhase={phase} />}
          {/* The card's later lines (it reaches them by clicking): the same column, the shared inks. */}
          {outcomes &&
            lines([
              { kind: "waiting", until: soon() },
              { kind: "notConnected" },
              { kind: "retrying" },
              { kind: "done", connected: true },
              { kind: "failed" },
            ])}
        </div>
      );
    },
  variants: {
    "needs-github": {
      note: "Picked: the gap in task terms (GitHub, so the cloud machine can clone the named repository) and one Connect step.",
      props: { recovery: needsGithub },
    },
    "needs-github-alt-old": {
      note: "Rejected (before): Connecting GitHub… before anything connects, which reads as already waiting.",
      props: {
        recovery: needsGithub,
        alt: { tone: "quiet", message: literal("Connecting GitHub…"), actions: [connect] },
      },
    },
    "needs-github-alt-terse": {
      note: "Rejected: GitHub access needed, which doesn't say what the access is for.",
      props: {
        recovery: needsGithub,
        alt: { tone: "plain", message: literal("GitHub access needed"), actions: [connect] },
      },
    },
    "needs-github-no-link": {
      note: "Picked: no install link in the error. Connect still shows; it asks the app for the link the repository picker uses, then opens it and waits.",
      props: { recovery: needsGithubNoUrl },
    },
    "no-link": {
      note: "Picked: the app had no link either. The card asks again on its own while it shows; past the deadline one quiet line says it is still trying, with no button. A link found later brings Connect back.",
      props: { recovery: needsGithubNoUrl, phase: { kind: "noLink" } },
    },
    // retry-prompt-ok: a rejected alternative, drawn only to show the old buttons this card no longer has.
    "no-link-alt-retry-only": {
      note: "Rejected (before): the failure in error ink with Try again and Check again, a click whose only answer is yes.",
      props: {
        recovery: needsGithubNoUrl,
        alt: {
          tone: "error",
          message: literal("Couldn’t get a GitHub connect link"),
          actions: [
            { id: "getLink", label: literal("Try again") },
            { id: "reopen", label: literal("Check again") },
          ],
        },
      },
    },
    "no-link-alt-pointer": {
      note: "Rejected: points at Session Info's Add repository… instead of acting; a trip out of the conversation.",
      props: {
        recovery: needsGithubNoUrl,
        alt: {
          tone: "error",
          message: literal("Couldn’t get a GitHub connect link. Use Add repository… in Session Info."),
          actions: [],
        },
      },
    },
    waiting: {
      note: "Picked: what it waits for and a live m:ss countdown to the host's one-minute check, with the install page one click away if it closed.",
      props: { recovery: needsGithub, phase: { kind: "waiting", until: soon() } },
    },
    "waiting-alt-ceiling": {
      note: "Rejected: a fixed up-to-1-min ceiling. True, but it doesn't move, so the wait looks stuck.",
      props: {
        recovery: needsGithub,
        alt: {
          tone: "quiet",
          message: literal("Waiting for the GitHub install to finish (up to 1 min)"),
          actions: [reopen],
        },
      },
    },
    "waiting-alt-bare": {
      note: "Rejected: reason and countdown but no way back to a closed install page.",
      props: {
        recovery: needsGithub,
        alt: { tone: "quiet", message: { key: "cloudRepository.waitingGithub" }, actions: [], until: soon() },
      },
    },
    "not-connected": {
      note: "Picked: the connect didn't take yet. The card waits for GitHub again on its own, the same quiet line with no countdown, and the install page one click away.",
      props: { recovery: needsGithub, phase: { kind: "notConnected" } },
    },
    // retry-prompt-ok: a rejected alternative, drawn only to show the old button this card no longer has.
    "not-connected-alt-check-again": {
      note: "Rejected (before): says so in the failure ink with Check again first; a click whose only answer is yes.",
      props: {
        recovery: needsGithub,
        alt: {
          tone: "error",
          message: literal("GitHub isn’t connected yet"),
          actions: [{ id: "reopen", label: literal("Check again") }, reopen],
        },
      },
    },
    failed: {
      // retry-prompt-ok: the kept Try again re-runs cloud.repo.add, a change the person chooses.
      note: "Picked: names the repository and offers Try again.",
      props: { recovery: needsGithub, phase: { kind: "failed" } },
    },
    // retry-prompt-ok: rejected alternatives of the kept failed-attach Try again.
    "failed-alt-old-copy": {
      note: "Rejected: the earlier copy with a button added; 'this repository action' doesn't say which.",
      props: {
        recovery: needsGithub,
        alt: { tone: "error", message: literal("Couldn’t recover this repository action"), actions: [tryAgain] },
      },
    },
    "failed-alt-reconnect": {
      note: "Rejected: Try again plus Connect GitHub. GitHub was already verified on the way here, so a second connect is noise.",
      props: {
        recovery: needsGithub,
        alt: {
          tone: "error",
          message: { key: "cloudRepository.attachFailedRepo", values: { target: literal("acme/cmux-platform") } },
          actions: [tryAgain, connect],
        },
      },
    },
    done: {
      note: "Picked: the verified end, a success chip with its check: GitHub connected · the repository attached.",
      props: { recovery: needsGithub, phase: { kind: "done", connected: true } },
    },
    "done-alt-plain": {
      note: "Rejected: the same words as plain success-ink text with a check; it doesn't read as the close of the request.",
      props: {
        recovery: needsGithub,
        alt: { tone: "quiet", message: literal("✓ GitHub connected · acme/cmux-platform attached"), actions: [] },
      },
    },
    "done-alt-short": {
      note: "Rejected: a bare Connected ✓ chip; it drops which repository is now on the machine.",
      props: {
        recovery: needsGithub,
        alt: { tone: "done", message: literal("Connected"), actions: [] },
      },
    },
    "no-access": {
      // retry-prompt-ok: Try again waits on access the person grants on GitHub.
      note: "Picked: the organization named, Install on acme and Request access on GitHub, and Try again, which adds the repository again here once access is granted.",
      props: { recovery: noAccess },
    },
    "no-access-grant": {
      note: "Gap 1: the chat's grant does not cover manaflow-ai (the App is not installed there): one line saying so, Install on manaflow-ai opening its installation, and Try again.",
      props: {
        recovery: {
          ...noAccess,
          org: "manaflow-ai",
          retry: { action: "cloud.repo.add", args: { session: "cloud-demo", repo: "manaflow-ai/cmux" } },
        },
      },
    },
    "no-access-no-link": {
      // retry-prompt-ok: Try again waits on access the person grants on GitHub.
      note: "Picked: no install link for the organization. Request access, then Try again here.",
      props: { recovery: noAccessNoLink },
    },
    "no-access-alt-web-only": {
      note: "Rejected (before): Install and Request access only. Both open GitHub, and coming back there is nothing to click: Add repository must be found again.",
      props: {
        recovery: noAccess,
        alt: {
          tone: "plain",
          message: literal("No access to acme repositories"),
          actions: [installOn, requestAccess],
        },
      },
    },
    "no-access-alt-wait": {
      note: "Rejected: Install waits a minute for GitHub, as Connect does. GitHub is connected already, so the wait ends at once and retries before the install is done.",
      props: {
        recovery: noAccess,
        alt: { tone: "quiet", message: { key: "cloudRepository.waitingGithub" }, actions: [reopen], until: soon() },
      },
    },
    ambiguous: { note: "Several matching repositories are one tap away.", props: { recovery: ambiguous } },
    outcomes: {
      // retry-prompt-ok: the failed line's kept Try again re-runs cloud.repo.add.
      note: "Its later lines on the tool row's text column: waiting with its countdown, not connected yet (waiting again on its own, no countdown), attaching, the connected chip, and failed with Try again.",
      height: 320,
      props: { recovery: needsGithub, outcomes: true },
    },
  },
});
