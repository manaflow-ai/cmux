// l10n-allow-file: gallery fixtures name harnesses and commands as acpmux reports them.
import { useMemo, useRef, useState } from "react";
import { componentEntry } from "../../../gallery/format";
import type { Play } from "../../../gallery/play";
import type { AcpmuxSnapshot } from "../model";
import { buildPickerCatalog } from "../modelCatalogData";
import { BUNDLED_MODEL_CATALOG } from "../bundledModelCatalog";
import { HarnessesScreen } from "./HarnessesScreen";

type Props = {
  acpmux: AcpmuxSnapshot["catalog"];
  signedOut: string[];
  /// Harnesses whose sign-in acpmux found expired.
  expired?: string[];
  /// acpmux has not listed its harnesses yet.
  checking?: boolean;
  /// An install command run in place keeps running, or fails: with npm's own error, after the network
  /// dropped (curl could not resolve the host), with advice for a terminal user ("--force"), or it waits
  /// for the network to come back.
  install?: "running" | "fails" | "dropped" | "advice" | "offline";
  /// The update `harness.health` offers.
  update?: string;
  signInFails?: boolean;
  /// `harness.health` rejects.
  healthFailure?: boolean;
  /// The host rejects this launch.
  launchFailure?: "chat.new";
  /// Harnesses whose health answers with no `auth` at all: the sign-in is unknown.
  authMissing?: string[];
};

/// The page in a pane, with a host that answers `harness.health` and `shell.*` and records what the
/// page asks.
function GalleryHarnesses({
  acpmux,
  signedOut,
  expired,
  checking,
  install,
  update,
  signInFails,
  healthFailure,
  launchFailure,
  authMissing,
}: Props) {
  const [asked, setAsked] = useState<string>();
  const [closed, setClosed] = useState(false);
  const reads = useRef(0);
  const native = useMemo(
    () =>
      (method: string, params: Record<string, unknown> = {}) => {
        if (method === "harness.health" && healthFailure) return Promise.reject(new Error("Health check unavailable"));
        if (method === launchFailure) return Promise.reject(new Error("Host could not open the tab"));
        if (method === "harness.health")
          return Promise.resolve({
            health: {
              id: params.id,
              ...(authMissing?.includes(String(params.id))
                ? {}
                : {
                    auth: signedOut.includes(String(params.id))
                      ? "signedOut"
                      : expired?.includes(String(params.id))
                        ? "expired"
                        : "signedIn",
                  }),
              ...(update ? { update: { command: update, elevated: false } } : {}),
            },
          });
        if (method === "shell.run") return Promise.resolve({ id: "install" });
        if (method === "shell.read") {
          reads.current += 1;
          if (reads.current === 1) return Promise.resolve({ output: "added 12 packages in 4s\n", next: 1 });
          if (install === "fails")
            return Promise.resolve({
              output: "npm error code EACCES\nnpm error permission denied, mkdir '/usr/local/lib/node_modules'\n",
              next: 2,
              exit: { code: 243 },
            });
          if (install === "dropped")
            return Promise.resolve({
              output: "curl: (6) Could not resolve host: opencode.ai\n",
              next: 2,
              exit: { code: 6 },
            });
          if (install === "advice")
            return Promise.resolve({
              output: "Installation failed. Try running with --force to override checks\n",
              next: 2,
              exit: { code: 1 },
            });
          if (install === "offline" && reads.current === 2)
            return Promise.resolve({
              output: "curl: (6) Could not resolve host: opencode.ai\ncmux-install: waiting for the network\n",
              next: 2,
            });
          return new Promise<never>(() => {});
        }
        // Record the request before simulating a rejected terminal launch so the play can
        // observe the attempted login even though the page handles the failure asynchronously.
        setAsked(`${method} ${JSON.stringify(params)}`);
        if (method === "tab.open" && params.kind === "terminal" && signInFails)
          return Promise.resolve().then(() => {
            throw new Error("Terminal could not open");
          });
        return Promise.resolve({});
      },
    [signedOut, expired, install, update, signInFails, healthFailure, launchFailure, authMissing],
  );
  return (
    <div
      className="acpmux-shell acpmux-harnesses-gallery flex h-full"
      data-asked={asked}
      data-closed={closed ? "true" : "false"}
    >
      {/* Stays drawn after it closes, so the play can read what it asked. */}
      <HarnessesScreen
        catalog={buildPickerCatalog({ catalog: BUNDLED_MODEL_CATALOG, acpmux })}
        acpmux={acpmux}
        cwd="/Users/you/src/cmux"
        callNative={native}
        onClose={() => setClosed(true)}
        {...(checking ? { checking } : {})}
      />
    </div>
  );
}

const thisMac: AcpmuxSnapshot["catalog"] = [
  { id: "claude", name: "Claude Code", family: "claude", models: [] },
  { id: "codex", name: "Codex", family: "codex", models: [], auth: { login: "codex login" } },
  { id: "grok", name: "Grok", family: "grok", models: [] },
];

const asked = (ctx: Parameters<Play>[0], prefix: string) =>
  ctx.waitFor(
    () =>
      ctx.document.querySelector(".acpmux-harnesses-gallery")?.getAttribute("data-asked")?.startsWith(prefix) === true,
  );

const signIn: Play = async (ctx) => {
  await ctx.waitFor(() => ctx.document.querySelector('[data-harness-status="signIn"] button') !== null);
  await ctx.click({ selector: '[data-harness-status="signIn"] button' });
  await asked(ctx, 'tab.open {"kind":"terminal","text":"codex login"');
};

const failedLaunch =
  (harness: string): Play =>
  async (ctx) => {
    const selector = `[data-harness-row="${harness}"]`;
    await ctx.waitFor(() => ctx.document.querySelector(`${selector} button`) !== null);
    await ctx.click({ selector: `${selector} button` });
    await ctx.waitFor(() => ctx.document.querySelector(`${selector}[data-harness-status="failed"]`) !== null);
  };

const installOpenCode: Play = async (ctx) => {
  await ctx.click({ selector: '[data-harness-row="opencode"] button' });
  await ctx.waitFor(
    () =>
      ctx.document.querySelector('[data-harness-row="opencode"][data-harness-status="installing"]') !== null ||
      ctx.document.querySelector('[data-harness-row="opencode"][data-harness-status="failed"]') !== null,
  );
};

const custom: Play = async (ctx) => {
  await ctx.click({ selector: "[data-harness-custom]" });
  await asked(ctx, "chat.send");
  await ctx.waitFor(() => ctx.document.querySelector('.acpmux-harnesses-gallery[data-closed="true"]') !== null);
};

export default componentEntry<Props>({
  id: "agent-pane.harnesses",
  title: "Harnesses page",
  area: "Agent pane",
  pane: true,
  height: 420,
  widths: { narrow: 360, normal: 560, wide: 760 },
  anchors: [{ selector: ".acpmux-harnesses-head" }],
  covers: ["agent-session/acpmux/harnesses/HarnessesScreen.tsx#HarnessesScreen"],
  // The agent pane's cascade: App.tsx loads the Session status card's sheet beside this page's
  // (HarnessStatusCard.tsx), so the stage does too, and a class the two share shows here as in the app.
  styles: () => Promise.all([import("../styles.css"), import("../harnessStatus.css")]),
  checks: {
    layoutShiftMax: {
      value: 0,
      reason: "Each harness's state arrives after the page draws; the rows keep their places.",
    },
  },
  load: async () => GalleryHarnesses,
  variants: {
    "this-mac": {
      note: "Claude Code and Grok ready, Codex signed out, the catalog's other harnesses not installed.",
      props: { acpmux: thisMac, signedOut: ["codex"] },
      play: signIn,
    },
    "sign-in-expired": {
      note: "Claude Code's sign-in expired: Sign In, never Ready. Codex signed out, Grok ready.",
      props: { acpmux: thisMac, signedOut: ["codex"], expired: ["claude"] },
    },
    hover: {
      note: "Harness action hover states without an automatic play.",
      props: { acpmux: thisMac, signedOut: ["codex"] },
    },
    "sign-in-launch-failed": {
      // retry-prompt-ok: a sign-in.
      note: "Opening the sign-in terminal fails; the row keeps the failure and a Sign In retry.",
      props: { acpmux: thisMac, signedOut: ["codex"], signInFails: true },
      play: signIn,
    },
    "signed-out-no-login": {
      note: "Claude is installed but signed out with no login command: setup recovery, never Start Chat.",
      props: { acpmux: thisMac, signedOut: ["claude"] },
    },
    "health-failed": {
      note: "A failed health read is unavailable with a recovery action, never Ready or an endless spinner.",
      props: { acpmux: thisMac, signedOut: [], healthFailure: true },
    },
    "auth-unknown": {
      note: "Grok's health answers with no sign-in at all: unknown is not ready, so Check Again, never Start Chat.",
      props: { acpmux: thisMac, signedOut: ["codex"], authMissing: ["grok"] },
    },
    "chat-launch-failed": {
      // retry-prompt-ok: Start Chat starts a chat.
      note: "A rejected Start Chat keeps the setup page open with the error and a retry.",
      props: { acpmux: thisMac, signedOut: [], launchFailure: "chat.new" },
      play: failedLaunch("grok"),
    },
    "custom-harness": {
      note: "Custom harness… starts the harness guide chat in this tab.",
      props: { acpmux: thisMac, signedOut: [] },
      play: custom,
    },
    "nothing-installed": {
      note: "No agent CLI on this Mac: every harness offers Install…, and Custom harness… stays.",
      props: { acpmux: [], signedOut: [] },
    },
    checking: {
      note: "The first open after a launch, before acpmux lists its harnesses: Checking…, never Not installed.",
      props: { acpmux: [], signedOut: [], checking: true },
    },
    installing: {
      note: "Install runs OpenCode's install command in place; the row shows its last output line.",
      props: { acpmux: thisMac, signedOut: [], install: "running" },
      play: installOpenCode,
    },
    "install-failed": {
      // retry-prompt-ok: Retry runs the install again.
      note: "The install failed: the row says why and offers Retry, then the setup guide.",
      props: { acpmux: thisMac, signedOut: [], install: "fails" },
      play: installOpenCode,
    },
    "install-waiting-network": {
      note: "The network dropped during the install: the row waits for it in plain words and installs again by itself.",
      props: { acpmux: thisMac, signedOut: [], install: "offline" },
      play: installOpenCode,
    },
    "install-network-dropped": {
      // retry-prompt-ok: Retry runs the install again.
      note: "The install failed on a dropped network: plain words, Retry first, the raw line only in the tooltip.",
      props: { acpmux: thisMac, signedOut: [], install: "dropped" },
      play: installOpenCode,
    },
    "install-terminal-advice": {
      // retry-prompt-ok: Retry runs the install again.
      note: 'The installer failed with advice for a terminal ("--force"): the row never shows it, it offers Retry.',
      props: { acpmux: thisMac, signedOut: [], install: "advice" },
      play: installOpenCode,
    },
    "update-offered": {
      note: "acpmux cannot run OpenCode: the row shows the first line of why and one fix, Update.",
      props: {
        acpmux: [
          ...thisMac,
          {
            id: "opencode",
            name: "OpenCode",
            family: "opencode",
            models: [],
            unavailable: "opencode 0.3.1 is too old: acpmux needs 0.4 or later\nrun opencode upgrade",
          },
        ],
        signedOut: [],
        update: "npm install -g opencode-ai@latest",
      },
    },
  },
});
