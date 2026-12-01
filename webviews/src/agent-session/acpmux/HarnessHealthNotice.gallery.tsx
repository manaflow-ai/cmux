// l10n-allow-file: gallery fixtures exercise the notice's shipped labels and state transitions.
import { useState } from "react";
import { componentEntry } from "../../gallery/format";
import type { Play } from "../../gallery/play";
import { assistant, chat, user } from "../../gallery/fixtures/acpmux";
import { Composer } from "./Composer";
import type { CloudSignIn as CloudSignInActions } from "../../chat/transcript/cloudAgentLogin";
import { HarnessHealthNotice } from "./HarnessHealthNotice";
import { type HarnessHealth, type UpdateOffer } from "../../chat/transcript/harnessHealthNoticeModel";
import { NoticeSlot } from "./NoticeSlot";

/// The started Codex chat the notice sits in.
const codexChat = chat(
  [
    user("Add retries with backoff to the fetch helper", 6),
    assistant("Done: GETs retry, POSTs only with a policy.", 5),
  ],
  { title: "Codex chat", harness: "codex", model: "gpt-5-codex" },
);
const NoChips = () => null;

type Props = {
  health: HarnessHealth;
  /// How the host's updater answers `harness.update`: it finishes, fails, or is still running.
  updater?: "ok" | "fails" | "pending";
  /// A turn is running, so `harness.restart` holds the restart until it ends.
  midTurn?: boolean;
  /// This Mac's daemon runs the agent's own login: Log In is the in-place sign-in card (logins done
  /// right), its code held on screen.
  inPlace?: boolean;
};

/// The agent's own login as this Mac's daemon answers it: Codex's device code, the approval held.
const heldSignIn: CloudSignInActions = {
  agent: "codex",
  start: async () => ({
    loginId: "gallery-login",
    url: "https://auth.openai.com/codex/device",
    userCode: "K7QX-29PF",
    needsCode: false,
  }),
  open: () => undefined,
  openOnMachine: async () => false,
  finish: () => new Promise<boolean>(() => {}),
  apiKey: async () => true,
  gateway: async () => true,
  cancel: () => undefined,
  reserve: async () => undefined,
  resend: async () => {},
};

function GalleryHarnessHealthNotice({ health, updater = "ok", midTurn = false, inPlace = false }: Props) {
  const [opened, setOpened] = useState<string>();
  const [calls, setCalls] = useState<string[]>([]);
  const [offer, setOffer] = useState<UpdateOffer>();
  const native = (method: string) => {
    setCalls((list) => [...list, method]);
    if (method === "harness.restart")
      return Promise.resolve(midTurn ? { restarted: 0, after_turn: 1 } : { restarted: 1, after_turn: 0 });
    if (updater === "pending") return new Promise<never>(() => undefined);
    return Promise.resolve(
      updater === "fails"
        ? {
            ok: false,
            error:
              "npm error code EACCES\nnpm error syscall rename\nnpm error path /usr/local/lib/node_modules/@openai/codex\nnpm error errno -13",
          }
        : { ok: true, version: health.latest },
    );
  };
  return (
    // The pane's own frame (App.tsx): the stage, then the bottom stack in the pane's flow with the
    // notice slot over the real composer, so a notice that draws nothing still shows the composer
    // it leaves. The stage gives up the notice's height; the composer keeps its place.
    <section
      className="acpmux-shell harness-health-gallery"
      aria-label={codexChat.summary?.title}
      data-harness-opened={opened ? "true" : "false"}
      data-harness-command={opened}
      data-harness-calls={calls.join(" ")}
    >
      <div className="acpmux-main">
        <div className="acpmux-stage">
          {/* The model chip's update row stands in here: the offer is never a line over the chat,
            so it sits in the stage, out of the bottom stack. */}
          {offer && (
            <div className="harness-health-gallery-offer" data-harness-offer={offer.latest}>
              <button type="button" data-notice-action="update" onClick={offer.update}>
                Update
              </button>
              <button type="button" data-notice-action="skip" onClick={offer.skip}>
                Skip This Version
              </button>
            </div>
          )}
        </div>
        <div className="acpmux-dock">
          <NoticeSlot>
            <HarnessHealthNotice
              health={health}
              harness={health.id}
              name="Codex"
              cwd="/Users/you/src/cmux"
              open={({ text }) => setOpened(text)}
              native={native}
              {...(inPlace && { signIn: heldSignIn })}
              turnRunning={midTurn}
              onOffer={setOffer}
            />
          </NoticeSlot>
          <Composer snapshot={codexChat} chips={NoChips} onSend={() => true} onStop={() => undefined} />
        </div>
      </div>
    </section>
  );
}

const phase = (ctx: Parameters<Play>[0], name: string) =>
  ctx.document.querySelector(`[data-harness-phase="${name}"]`) !== null;

const runLogin: Play = async (ctx) => {
  await ctx.click({ selector: '[data-notice-action="login"]' });
  await ctx.waitFor(
    () =>
      ctx.document.querySelector('[data-harness-opened="true"]')?.getAttribute("data-harness-command") ===
      "codex login",
  );
};

const signInInPlace: Play = async (ctx) => {
  await ctx.click({ role: "button", name: "Sign in to Codex" });
  await ctx.waitFor(() => ctx.document.querySelector("[data-harness-notice]")?.textContent?.includes("K7QX-29PF"));
};

const runUpdate: Play = async (ctx) => {
  await ctx.click({ selector: '[data-notice-action="update"]' });
  await ctx.waitFor(() => phase(ctx, "updated"));
};

const runUpdating: Play = async (ctx) => {
  await ctx.click({ selector: '[data-notice-action="update"]' });
  await ctx.waitFor(() => phase(ctx, "updating"));
};

const runFailed: Play = async (ctx) => {
  await ctx.click({ selector: '[data-notice-action="update"]' });
  await ctx.waitFor(() => phase(ctx, "failed"));
};

const runRestartAfterTurn: Play = async (ctx) => {
  await runUpdate(ctx);
  await ctx.click({ selector: '[data-notice-action="restart"]' });
  await ctx.waitFor(() => phase(ctx, "waiting"));
};

const dismiss: Play = async (ctx) => {
  await runUpdate(ctx);
  await ctx.click({ selector: '[data-notice-action="dismiss"]' });
  await ctx.waitFor(() => ctx.document.querySelector("[data-harness-notice]") === null);
  if (!ctx.document.querySelector(".acpmux-composer")) throw new Error("dismissing the notice removed the composer");
};

const signedOut: HarnessHealth = { id: "codex", auth: "signedOut", login: "codex login" };
/// acpmux found the sign-in expired (#26658): the same Log In line as signed out.
const expired: HarnessHealth = { id: "codex", auth: "expired", login: "codex login" };
const outdated: HarnessHealth = {
  id: "codex",
  auth: "signedIn",
  version: "0.3.1",
  latest: "0.4.0",
  outdated: true,
  update: { command: "npm install -g @openai/codex@latest", elevated: false },
};

export default componentEntry<Props>({
  id: "agent-pane.harness-health-notice",
  title: "Agent CLI health notice",
  area: "Agent pane",
  pane: true,
  height: 280,
  widths: { narrow: 360, normal: 560, wide: 760 },
  // The composer, not the notice: Not Now removes the notice, and the composer under it must stay put.
  anchors: [{ selector: ".acpmux-composer" }],
  covers: ["agent-session/acpmux/HarnessHealthNotice.tsx#HarnessHealthNotice"],
  styles: () => import("./styles.css"),
  checks: {
    anchorMovePx: {
      value: 0,
      reason:
        "Running an agent login, an in-place update or Not Now must leave the composer under the notice in place.",
    },
    layoutShiftMax: {
      value: 0,
      reason: "Dismissal and command handoff change notice state without adding document flow around the composer.",
    },
    longFrameFailMs: {
      value: 33,
      reason: "The notice actions are local state changes and should remain responsive on the gallery host.",
    },
    settleMaxMs: {
      value: 250,
      reason: "Login, update, and dismissal feedback should settle within a quarter second.",
    },
  },
  load: async () => GalleryHarnessHealthNotice,
  variants: {
    "signed-out-in-place": {
      note: "Logins done right: where this Mac's daemon runs Codex's login, Log In is the sign-in card, the code in place, no terminal tab.",
      props: { health: signedOut, inPlace: true },
      play: signInInPlace,
    },
    "signed-out": {
      note: "A signed-out Codex CLI says so inline and offers Log In in the chat's folder.",
      props: { health: signedOut },
      play: runLogin,
    },
    "sign-in-expired": {
      note: "An expired Codex sign-in says so inline and offers Log In, as signed out does.",
      props: { health: expired },
    },
    outdated: {
      note: "An outdated Codex CLI draws no line here; the model chip offers Update and Skip This Version (stand-in below).",
      props: { health: outdated },
    },
    updating: {
      note: "Update runs the host's updater in place; the line says so quietly while it works.",
      props: { health: outdated, updater: "pending" },
      play: runUpdating,
    },
    updated: {
      note: "A finished update says the new version is installed and offers Restart Chat.",
      props: { health: outdated },
      play: runUpdate,
    },
    "restart-after-turn": {
      note: "A chat mid-turn restarts on the new version when the turn ends; the card says so.",
      props: { health: outdated, midTurn: true },
      play: runRestartAfterTurn,
    },
    "update-failed": {
      // retry-prompt-ok: Try Again runs the agent's updater again (an install).
      note: "A failed update says so in one plain line, with Update in Terminal and Try Again; npm's own words wait under Details with Copy error.",
      props: { health: outdated, updater: "fails" },
      play: runFailed,
    },
    dismissed: {
      note: "Not Now hides the finished update's line for this chat while leaving the composer in place.",
      props: { health: outdated },
      play: dismiss,
    },
    "sudo-update": {
      note: "Updates that require elevation stay out of the pane; Settings owns that action.",
      props: {
        health: {
          ...outdated,
          update: { command: "sudo npm install -g @openai/codex@latest", elevated: true },
        },
      },
    },
  },
});
