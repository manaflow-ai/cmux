import { useCallback, useEffect, useRef, useState } from "react";
import { type AcpmuxSnapshot } from "../model";
import { newTabChipSnapshot } from "../newtab/chipDefaults";
import { useHarnessesPage } from "../harnesses/harnessesPage";
import { holdCloudModePick } from "../cloudModePick";
import { rememberNewChatMode } from "../newChatMode";
import { modeBucket } from "./modeBucket";
import {
  cloudPickShown,
  holdCloudAgentEffort,
  holdCloudAgentPick,
  isCloudPickerActive,
  localPickForCloud,
  publishCloudAgentShown,
  resolveCloudPick,
  useCloudAgentPicked,
} from "../cloudAgentPick";
import { HELD_EFFORT_ID, HELD_FAST_ID, isEffortOption, isFastModeOption } from "../heldOptions";
import { isDefaultChoice } from "../defaultChoice";
import { useDraftActionsVersion } from "../composerDraft";
import { useHarnessesListed } from "../catalog";
import { usePickerCatalog } from "../modelCatalogHost";
import { ComposerPickers } from "../ComposerPickers";
import { switchForks } from "../conversation/messageMenu";
import { useSignIn } from "../signIn";
import { callNative } from "../callNative";
import { holdModePick } from "../heldModePick";
import { TerminalPickersNote } from "../TerminalPickersNote";
import { openCodePolicy } from "../openCodePolicy";

/// New Tab composer chips (cx-e2aa): no chat exists yet, so a pick starts a deferred switch to the shown
/// agent in the page's project (`chat.new {deferred}`). acpmux starts the session behind the page, which
/// stays; harnessSwitch keeps picks made mid-switch. Enter asks the same agent and folder.
export function NewTabComposerChips({
  snapshot,
  cwd,
  onAddAgent,
}: {
  snapshot: AcpmuxSnapshot;
  cwd?: string;
  onAddAgent?(): void;
}) {
  return <DefaultComposerChips snapshot={snapshot} cwd={cwd} onAddAgent={onAddAgent} startsChat />;
}

/// The chat's own composer chips as drawn under a chat (tests drive them directly).
export function ChatComposerChips({ snapshot }: { snapshot: AcpmuxSnapshot }) {
  return <DefaultComposerChips snapshot={snapshot} />;
}

/// The composer row's chips. A chat run by a cmux terminal (Toggle Terminal and Chat, `terminal`) keeps
/// Send, Stop and attachments, which go into that terminal's harness (acpmux `hub/bridge.rs`,
/// `hub/terminal_input.rs`). Model, effort and mode chips cannot apply: the terminal's Claude Code or
/// Codex owns them, and a pick would start this chat's own harness (acpmux refuses while the terminal
/// runs it). The row says where they are set instead.
export function DefaultComposerChips(props: {
  snapshot: AcpmuxSnapshot;
  cwd?: string;
  onAddAgent?(): void;
  startsChat?: boolean;
}) {
  if (!props.startsChat && props.snapshot.summary?.terminal === true) return <TerminalPickersNote />;
  return <PickerChips {...props} />;
}

function PickerChips({
  snapshot,
  cwd,
  onAddAgent,
  startsChat = false,
}: {
  snapshot: AcpmuxSnapshot;
  /// The folder a chat the chips start opens in (the New Tab page's project).
  cwd?: string;
  onAddAgent?(): void;
  /// The page has no chat yet: a model, mode or effort pick starts one first.
  startsChat?: boolean;
}) {
  const inFolder: Record<string, unknown> = startsChat ? (cwd ? { cwd, deferred: true } : { deferred: true }) : {};
  const harnessesPage = useHarnessesPage();
  const addAgent = onAddAgent ?? harnessesPage;
  const signIn = useSignIn();
  // Only after acpmux answers with its harnesses can the chip say none is installed.
  const harnessesListed = useHarnessesListed();
  // Cloud (or Auto, which may start the chat there) picked: the chips draw Cloud's own pick
  // (cloudAgentPick.ts), never This Mac's, and this Mac starts no chat (cmux#51731). A session this Mac
  // opened for the page is not the one that runs: until the first message the chips keep the Cloud pick
  // (cmux#59716: the chip read just "Codex" from a local session naming no model or level).
  const picked = useCloudAgentPicked();
  const onCloud = isCloudPickerActive(snapshot);
  const thisMac = localPickForCloud(snapshot);
  const cloudAgent = onCloud ? cloudPickShown(thisMac, undefined, picked ?? null).harness : undefined;
  const picker = usePickerCatalog(
    snapshot.catalog,
    onCloud
      ? { harness: cloudAgent }
      : {
          harness: snapshot.summary?.harness,
          model: snapshot.summary?.model,
          configOptions: snapshot.summary?.configOptions,
        },
    snapshot.sessions,
  );
  // The pick drawn and sent. A pick naming no model or level starts on the catalog's default for the
  // agent and that model's default level, so the start runs what the chip says, never the machine's
  // saved defaults.
  const cloud = onCloud ? resolveCloudPick(thisMac, picker.catalog.harnesses, picked) : undefined;
  // Chips and Cloud send share one source (cloudStartPick).
  publishCloudAgentShown(cloud);
  const localSession = cloud !== undefined && !!snapshot.summary?.sessionId;
  const shown: AcpmuxSnapshot = cloud
    ? {
        // The Cloud start has no session yet: a local session's id, options and modes are this Mac's.
        ...(localSession ? withoutSession(snapshot) : snapshot),
        summary: {
          ...snapshot.summary,
          ...(localSession ? { sessionId: "", configOptions: undefined, modes: undefined } : {}),
          harness: cloud.harness,
          model: cloud.model,
        } as AcpmuxSnapshot["summary"],
      }
    : snapshot;
  // The page's action map (chat.new, chat.mode) is installed after the chips first draw; redraw when it
  // is installed or dropped.
  useDraftActionsVersion();
  // The agent the last pick started (`onHarness`): a level, mode or model picked before the snapshot
  // names it goes to that agent's chat, not the page's previous one (cmux#59716: Opus 5.5, then Medium,
  // switched back to Codex).
  const pickedHarness = useRef<string | undefined>(undefined);
  // Dropped once the page names that agent or has a session (an effect, so render reads no ref; `start`
  // applies the same test before the effect runs).
  const summarySession = snapshot.summary?.sessionId;
  const summaryHarness = snapshot.summary?.harness;
  useEffect(() => {
    if (summarySession || summaryHarness === pickedHarness.current) pickedHarness.current = undefined;
  }, [summarySession, summaryHarness]);
  // `chat.new` for the same agent and folder is the switch already running; a second pick never restarts it.
  // `faceHarness`: the agent the chips name when the snapshot names none (ComposerPickers' chip harness),
  // which a New Tab mode pick starts.
  const start = (faceHarness?: string, model?: string) => {
    const picked = summarySession || summaryHarness === pickedHarness.current ? undefined : pickedHarness.current;
    const harness = picked ?? summaryHarness ?? faceHarness;
    if (!startsChat || !harness || snapshot.summary?.sessionId) return;
    void callNative("chat.new", { harness, ...(model ? { model } : {}), ...inFolder }).catch(() => undefined);
  };
  // A New Tab permission chip is a live menu from its first frame, not an inert placeholder (Leo,
  // 2026-11-07: "I can't click to adjust the bypass
  // permissions button there in that new tab screen"; test/newtab-machine-menu.test.ts). A pick before
  // the connect installs `chat.mode` is held, then runs through chat.new and chat.mode; a later pick
  // replaces it. The chip shows it meanwhile (AccessMenu's optimistic mode).
  const pickMode = (modeId: string, faceHarness?: string) => {
    start(faceHarness);
    return callNative("chat.mode", { modeId });
  };
  // A pre-connect pick belongs to the page (heldModePick.ts), so a first send unmounting these chips
  // never loses it; the connect flushes it, reading the page's actions then.
  const onMode = (modeId: string, faceHarness?: string): Promise<unknown> => {
    // A permission pick belongs only to this chat, never a held start or a remembered default.
    if (openCodePolicy(modeId))
      return callNative("chat.mode", { modeId, expectedSessionId: snapshot.summary?.sessionId });
    // Cloud picked: the pick waits for the Cloud send; this Mac starts nothing.
    if (snapshot.startsOnCloud) {
      holdCloudModePick(shown.summary?.harness ?? faceHarness, modeId);
      return Promise.resolve();
    }
    // The pick is also its bucket's last one (newChatMode.ts, cmux#57157), the mode the next new chat
    // starts in: Auto and Cloud chats use Cloud's bucket, This Mac's chats its own.
    const bucket = modeBucket(snapshot);
    const pendingHarness =
      summarySession || summaryHarness === pickedHarness.current ? undefined : pickedHarness.current;
    if (bucket) rememberNewChatMode(bucket, pendingHarness ?? shown.summary?.harness ?? faceHarness, modeId);
    if (!startsChat || window.cmuxAcpmuxActions?.["chat.mode"] !== undefined) return pickMode(modeId, faceHarness);
    return holdModePick(modeId, (held) => pickMode(held, faceHarness));
  };
  const [refreshStatus, setRefreshStatus] = useState<"idle" | "fetching" | "updated" | "error">("idle");
  const refreshCatalog = useCallback(async () => {
    setRefreshStatus("fetching");
    try {
      await picker.refresh();
      setRefreshStatus("updated");
    } catch {
      setRefreshStatus("error");
      // l10n-allow: developer error for the refresh caller; the picker shows refreshStatus.
      throw new Error("models.catalog refresh failed");
    }
  }, [picker]);
  return (
    <ComposerPickers
      snapshot={startsChat ? newTabChipSnapshot(shown, picker.catalog) : shown}
      startsChat={startsChat}
      startLevel={cloud?.effort ? { harness: cloud.harness, value: cloud.effort } : undefined}
      // A New Tab pick is held when the chat has a harness to start (start() sends chat.new first);
      // before the page's actions connect, `onMode` holds it.
      holdsModePick={snapshot.switching !== undefined || (startsChat && !!snapshot.summary?.harness)}
      // A Cloud or remote chat starts with its first send: until then its mode pick is held for that start
      // (Leo 2026-11-01: "i couldn't even pick a mode for this kind aqua
      // sandpaper one"); once its agent reports modes, their menu replaces this one.
      holdsStartMode={
        (!startsChat && snapshot.origin === "remote" && !snapshot.summary?.sessionId) || snapshot.startsOnCloud === true
      }
      onModel={(modelId) => {
        const cloudHarness = onCloud ? shown.summary?.harness : undefined;
        if (cloudHarness) {
          holdCloudAgentPick({ harness: cloudHarness, model: modelId });
          return;
        }
        // A New Tab model pick belongs in the deferred start. Sending chat.new and chat.model as
        // separate actions lets the second action race the switch intent, which can unload the page
        // and start the harness on its default model instead of the chosen family.
        if (startsChat && snapshot.summary?.harness && !snapshot.summary?.sessionId) {
          start(undefined, modelId);
          return;
        }
        // This Mac's pick; Cloud's own pick is kept separately and shown again when Cloud is picked.
        start();
        void callNative("chat.model", { modelId });
      }}
      onMode={onMode}
      onEffort={(configId, value) => {
        // Cloud picked: a level is held for the Cloud send with the shown agent, like its model, and never
        // starts this Mac's agent (cmux#59716: a level after Opus 5.5 started a Codex chat). No Fast pick.
        if (onCloud) {
          // A level is any reasoning pick: the held id before a session, or an option that is the session's
          // effort (a profile's own id, e.g. `reasoning_effort`); never Fast or another option.
          const option = snapshot.summary?.configOptions?.find((candidate) => candidate.id === configId);
          const level = option
            ? isEffortOption(option)
            : !isFastModeOption({ id: configId }) && configId !== HELD_FAST_ID;
          const model = shown.summary?.model;
          if (level)
            holdCloudAgentEffort(
              shown.summary?.harness,
              value,
              model && !isDefaultChoice({ id: model }) ? model : undefined,
            );
          return;
        }
        start();
        void callNative("chat.effort", { configId, value });
      }}
      // A started chat whose host serves Continue In… but no in-place fork carries its conversation there
      // (Continue In…'s review) instead of starting blank (cmux#55750).
      onHarness={(harness, model, options) => {
        // Cloud picked: held for the Cloud send, which starts the chat on the machine.
        if (onCloud) {
          // A combo's or carried level rides the pick (heldOptions.ts HELD_EFFORT_ID).
          const effort = options?.[HELD_EFFORT_ID];
          const cloudPick: { harness: string; model?: string; effort?: string } = { harness };
          if (model) cloudPick.model = model;
          if (effort) cloudPick.effort = effort;
          holdCloudAgentPick(cloudPick);
          return;
        }
        if (startsChat) pickedHarness.current = harness;
        if (!startsChat && snapshot.sessionId && snapshot.canHandoff && !switchForks(snapshot)) {
          void callNative("chat.handoff.prepare", { harness }).catch(() => undefined);
          return;
        }
        const params: Record<string, unknown> = { harness };
        if (model) params.model = model;
        if (options) params.options = options;
        if (startsChat) {
          if (cwd) params.cwd = cwd;
          params.deferred = true;
        }
        void callNative("chat.new", params).catch(() => undefined);
      }}
      // A started chat switches to any other harness's model (Leo 2026-10-22: "need to be able to
      // switch to different harnesses, can expose as fork"). A pick only holds it (forkHold.ts); the
      // next message forks (Leo 2026-11-06: "it should only need to necessarily fork when you enter
      // a message on that new model"), in this pane with no review or question (Leo
      // 2026-11-11: "it should just be able to seamlesly within the same pane do stuff and stop
      // asking so much nonsense"), App.tsx `chat.switchModel`.
      fork={!startsChat && switchForks(snapshot) ? true : undefined}
      folder={cwd || undefined}
      // Sent from the pick's own handler: the host's Enable confirmation needs the gesture.
      onHarnessEnable={(folder, id) => void callNative("chat.harness.enable", { folder, id }).catch(() => undefined)}
      // Add harness… (picker's last row; the chip itself with no harness): opens the Harnesses page in
      // place, from this click's gesture.
      onAddAgent={addAgent}
      signIn={signIn}
      harnessesListed={harnessesListed}
      showPlan={false}
      pickerCatalog={picker.catalog}
      catalogRefresh={{ status: refreshStatus, date: picker.date, refresh: refreshCatalog }}
      // Prewarm hint for the direct client only; the native host has no daemon to warm.
      onHarnessHint={(harness) => void window.cmuxAcpmuxActions?.["chat.harness.hint"]?.({ harness })}
    />
  );
}

/// `snapshot` without the id of the chat the pane shows.
function withoutSession(snapshot: AcpmuxSnapshot): AcpmuxSnapshot {
  const { sessionId: _sessionId, ...rest } = snapshot;
  return rest as AcpmuxSnapshot;
}
