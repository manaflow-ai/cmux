// The new tab screen's actions as host requests (plans/cmux-next/new-tab.md section 5). An agent
// row starts the chat in this page; everything else asks the host to replace the tab.
import type { AllChatsPage } from "./allChatsListModel";
import type { NewTabOpenHow, NewTabScreenActions } from "./NewTabScreen";
import { savedEnvironmentHost } from "../environments";
import { cloudMachineForRegistry } from "../cloudMachines";
import { rememberStartedProject } from "./startedProject";
import { rememberPick } from "../lastPick";
import { translate } from "../i18n";
import { isStartCancelled, startCancelled } from "../transportErrors";

type Native = (method: string, params?: Record<string, unknown>) => Promise<unknown>;

/// Where a pick opens: in this page's tab (`inPlace`: never the pane on the right or a new split,
/// Lucas 2026-11-18), or where links go for a browser pick the person asked to open as a new tab
/// (Option-Return, `beside`).
const placeParam = (how?: NewTabOpenHow) => (how?.beside ? { beside: true } : { inPlace: true });

export function newTabScreenActions(deps: {
  callNative: Native;
  /// The tab's inherited folder: where a terminal opened from the page starts.
  cwd?: string;
  /// The folder a chat from the page starts in: the chat's start folder (startFolder.tsx), which
  /// the host named. Never the inherited folder: a fresh workspace's page sits at `~` (cx-nn3e).
  chatCwd?: string;
  /// The page leaves the new tab screen (it becomes a chat).
  leave(): void;
  selectSession(sessionId: string): void;
  showAllChats(): void;
  /// Runs a shell mode command in the chat the page becomes, in `cwd` (shell/shellRuns.ts).
  runShell(command: string, cwd?: string): void;
  inputReady?(token: string): void;
  /// A folder the user picked on the page goes through the host first (startFolder.tsx): `start`
  /// runs only with a folder it took; the home folder is asked about once.
  /// `cancel` ends the send: with the host's refusal of the path, else as cancelled (a newer request,
  /// another chat, Use Private Folder).
  requestFolder?(cwd: string, start: (folder: string) => void, cancel?: (refusal?: unknown) => void): void;
  /// false: the page's chats run on another machine, whose folders are never this Mac's default.
  startsHere?(): boolean;
  /// true: the chat may not take `text` now (`@computer-use` while Computer Use is not ready on this
  /// Mac, toolMentions.ts, or for a chat on another machine, `here` false, which has no Computer Use
  /// tools, #48541); the pane opened its setup or said why, and the page keeps the prompt.
  holdsSend?(text: string, here: boolean): boolean;
  /// Captures the page/selection owning this attempt, before any asynchronous work.
  startScope?(allowReconnect: boolean): () => boolean;
  peerCloudRegistry?(peer: string): string | undefined;
  clearError?(): void;
  showError?(error: unknown): void;
}): NewTabScreenActions {
  const { callNative, cwd } = deps;
  const ignore = (result: Promise<unknown>) => void result.catch(() => undefined);
  // The agent a chat starts on is the pick the next New Tab starts on (lastPick.ts): the app's copy
  // and this page's, so an older harness and model picked elsewhere no longer win over it.
  const remember = (agent: string, model: string | undefined, folder: string | undefined) =>
    rememberPick({ harness: agent, ...(model ? { model } : {}) }, folder, callNative);
  return {
    async onAsk(harness, text, picked, model, noProject, attachments, saved) {
      const peer = saved?.peer;
      // A newer folder pick made while this chat starts stays the next New Tab's default.
      const sentAt = Date.now();
      // Held for Computer Use (decided at once): the page keeps the prompt, nothing starts.
      if (deps.holdsSend?.(text, !peer && deps.startsHere?.() !== false)) return Promise.reject(startCancelled());
      const queuedStart = !!harness && !peer && !noProject;
      const current = deps.startScope?.(queuedStart) ?? (() => true);
      const cloudRegistryId = peer ? deps.peerCloudRegistry?.(peer) : undefined;
      if (peer && saved?.cloudEnvironment) {
        const machine = cloudMachineForRegistry(cloudRegistryId);
        const readiness =
          machine &&
          (await callNative("cloud.setup.state", {
            machine: machine.id,
            environment: saved.cloudEnvironment,
          }).catch(() => undefined));
        if (!current()) throw startCancelled();
        if (
          (readiness as { environmentMatches?: boolean } | undefined)?.environmentMatches !== true ||
          deps.peerCloudRegistry?.(peer) !== cloudRegistryId
        ) {
          throw new Error(translate("composer.envNotConnected"));
        }
      }
      // The prompt goes in the same turn as the switch: the switch queues it, and a folder trust
      // refusal then holds it with the send's gesture (holdPrompt), so Trust sends it. Sending
      // after `chat.new` settled lost it: the switch had stopped on the refusal with nothing
      // queued ("Not sent").
      return new Promise<void>((resolve, settleFailed) => {
        // A start this visit no longer owns (another chat, another start, the client gone) was
        // cancelled, whatever its request then said: the page says nothing about it.
        const reject = (error: unknown) =>
          settleFailed(isStartCancelled(error) || !current() ? startCancelled() : error);
        const start = (folder?: string) => {
          if (!current()) return reject(startCancelled());
          // Asked again when the chat starts: a folder question or a new worktree can take long enough for
          // Computer Use to change, so the page keeps the prompt and says why (CMUX-682).
          if (text && deps.holdsSend?.(text, !peer && deps.startsHere?.() !== false)) return reject(startCancelled());
          // In the folder the chat starts in, which the next New Tab there reads; a chat on another
          // machine names that machine's agents, so this Mac's new chats keep theirs.
          if (!peer) remember(harness, model, folder);
          // The screen owns its draft and machine pick until the start succeeds. A rejected start
          // must not unmount it; its caller displays the refusal beside the unchanged field.
          const opened = callNative("chat.new", {
            harness,
            ...(folder ? { cwd: folder } : noProject ? { noProject: true } : {}),
            ...(model ? { model } : {}),
            ...(peer ? { peer } : {}),
            ...(cloudRegistryId ? { cloudRegistryId } : {}),
          });
          const message = { text, ...(attachments?.length ? { attachments } : {}) };
          const asks = !!text || !!attachments?.length;
          if (!queuedStart) {
            opened
              .then(async (started) => {
                if (!current()) throw startCancelled();
                if (!started) throw new Error(translate("switch.noSession"));
                if (!peer && asks && deps.startsHere?.() !== false) rememberStartedProject(folder, callNative, sentAt);
                // The send names this start's session; a later selected chat cannot take it.
                if (asks) {
                  let taken = false;
                  const accepted = () => {
                    if (taken || !current()) return;
                    taken = true;
                    deps.leave();
                  };
                  // Until acpmux takes it, a failed send preflight still belongs to this field.
                  await callNative("chat.send", { ...message, expectedSessionId: started, accepted });
                  accepted();
                } else deps.leave();
              })
              .then(resolve, reject);
            return;
          }
          // Keep the local send in the same turn as the harness switch: its queue owns the prompt
          // while Trust is pending. Awaiting the start before sending would lose that queue.
          const sent = asks ? callNative("chat.send", message) : Promise.resolve();
          // The switch's queue holds the prompt as the chat's first row, "Starting Claude Code…"
          // (harnessSwitch.ts), and hands it back to the chat's composer if the start fails. So the
          // page becomes that chat at once, never after the start: a busy daemon can take a minute
          // and a half to give a harness session (Leo 2026-10-30: "I tshouldn't matter if
          // my computer is loaded" / "I should be always able to satrt new chats").
          if (asks) deps.leave();
          const accepted = opened.then((started) => {
            if (!current()) throw startCancelled();
            if (started) {
              if (asks && deps.startsHere?.() !== false) rememberStartedProject(folder, callNative, sentAt);
              if (!asks) deps.leave();
            } else if (!asks) throw new Error(translate("switch.noSession"));
          });
          Promise.all([accepted, sent]).then(() => resolve(), reject);
        };
        // The page seeds its project with the inherited folder (`~` in a fresh workspace): that is no
        // pick, so the chat starts in its start folder (the host named it). A real pick goes through
        // the host first (cx-nn3e).
        // Do not work in a project: no folder at all, so the host starts it in its private folder.
        // A saved SSH environment's folder is the machine's own: this Mac's folder checks don't apply.
        // A saved local one's folder is checked even when it is the tab's own.
        if (noProject) start();
        else if (peer) start(picked);
        else if (picked && (picked !== cwd || saved)) {
          if (deps.requestFolder) deps.requestFolder(picked, start, (refusal) => reject(refusal ?? startCancelled()));
          else start(picked);
        } else start(deps.chatCwd);
      });
    },
    onFixFromLink: (url, selectedCwd, harness, model) => {
      const current = deps.startScope?.(false) ?? (() => true);
      deps.clearError?.();
      return callNative("chat.fix_from_link", {
        url,
        ...(selectedCwd ? { cwd: selectedCwd } : {}),
        ...(harness ? { harness } : {}),
        ...(model ? { model } : {}),
      })
        .then((result) => {
          if (!current()) throw startCancelled();
          const sessionId =
            result && typeof result === "object" && typeof (result as { sessionId?: unknown }).sessionId === "string"
              ? (result as { sessionId: string }).sessionId
              : undefined;
          // l10n-allow: internal transport shape failure; the user sees the host error surface.
          if (!sessionId) throw new Error("fix-from-link did not return a session");
          deps.selectSession(sessionId);
        })
        .catch((error) => {
          if (!isStartCancelled(error)) deps.showError?.(error);
        });
    },
    savedEnvironments: savedEnvironmentHost(callNative),
    onOpen: (url, how) => {
      if (url.startsWith("file://"))
        return ignore(callNative("file.open", { path: decodeURIComponent(new URL(url).pathname), where: "tab" }));
      // `inPlace`: the host navigates this page's tab (NewTabPage.replace); `beside` opens where links go; `pick`: from a Cloud tab, binds to its machine.
      ignore(callNative("tab.open", { kind: "browser", text: url, pick: true, ...placeParam(how) }));
    },
    // Open in Profile… and Open in New Profile: the same browser open, in the profile the row names.
    onOpenInProfile: (url, id, how) =>
      ignore(callNative("tab.open", { kind: "browser", text: url, profile: id, ...placeParam(how) })),
    onOpenInNewProfile: (url, name) =>
      ignore(
        callNative("tab.open", {
          kind: "browser",
          text: url,
          newProfile: true,
          inPlace: true,
          ...(name ? { profileName: name } : {}),
        }),
      ),
    onSearch: (text, how) =>
      ignore(callNative("tab.open", { kind: "browser", text, search: true, pick: true, ...placeParam(how) })),
    // A typed command (the Run row): a terminal in the tab's folder runs it, in this page's tab. The
    // page stays until the host closes it under the terminal, so a refused open keeps the typed text.
    // `pick`: the page's own pick, so a page opened from a Cloud chat runs it on the chat's machine (cmux#57249).
    onShell(command) {
      ignore(
        callNative("tab.open", {
          kind: "terminal",
          text: command,
          run: true,
          inPlace: true,
          pick: true,
          ...(cwd ? { cwd } : {}),
        }),
      );
    },
    onJump: (target, id) => ignore(callNative("tab.jump", { target, id })),
    onAction: (id) => ignore(callNative("app.action", { id })),
    onOpenSession(sessionId) {
      deps.selectSession(sessionId);
    },
    // A chat opens in a new workspace (the host's Open Chat path), so this page stays the New
    // Tab page instead of turning into an empty chat.
    onOpenChat: (key) => callNative("chats.open", { key }).then(() => undefined),
    onOpenChatInTerminal: (key) => ignore(callNative("chats.openInTerminal", { key })),
    onViewChat: (key) => ignore(callNative("chats.watch", { key })),
    loadChatsPage: (params) => callNative("chats.page", params) as Promise<AllChatsPage | undefined>,
    // A typed path's subfolders (launchRows.ts): names only; the host refuses protected folders.
    completeFolder: (path) =>
      callNative("folder.complete", { path }).then((reply) => {
        const folders = (reply as { folders?: unknown } | undefined)?.folders;
        return Array.isArray(folders) ? folders.filter((name): name is string => typeof name === "string") : undefined;
      }),
    onShowAll: deps.showAllChats,
    onTouched: () => ignore(callNative("newTab.touched")),
    onNowPlaying: (command) => ignore(callNative("nowPlaying.command", { command })),
    // A blank terminal in the tab's folder (nothing typed), or a browser tab on the new tab page.
    // `inPlace`: it takes this page's tab, never a split, as every pick does; `pick`: from a Cloud chat, on its machine.
    onCreate: (kind) =>
      ignore(
        callNative(
          "tab.open",
          kind === "terminal"
            ? { kind, text: "", run: false, inPlace: true, pick: true, ...(cwd ? { cwd } : {}) }
            : { kind, text: "", inPlace: true, pick: true },
        ),
      ),
    onOpenSurface: (surface) =>
      ignore(
        callNative("tab.open", {
          kind: "browser",
          surface,
          text: "",
          inPlace: true,
          pick: true,
          ...(cwd ? { cwd } : {}),
        }),
      ),
    onInputReady: (token) => ignore(callNative("newTab.inputReady", { token })),
  };
}
