import { useAtomValue } from "@effect/atom-react";
import { scopedProjectKey, scopeProjectRef } from "@t3tools/client-runtime/environment";
import {
  findProjectByPath,
  inferProjectTitleFromPath,
} from "@t3tools/client-runtime/state/projects";
import { squashAtomCommandFailure } from "@t3tools/client-runtime/state/runtime";
import {
  DEFAULT_SERVER_SETTINGS,
  type EnvironmentId,
  type ProjectId,
  type ThreadId,
} from "@t3tools/contracts";
import { useEffect, useRef, useState } from "react";

import { getCmuxEmbedParams } from "../cmuxEmbed";
import { type DraftId, useComposerDraftStore } from "../composerDraftStore";
import { newDraftId, newProjectId, newThreadId } from "../lib/utils";
import { readProjects, useQuietThreadShell, waitForProject } from "../state/entities";
import { useEnvironment } from "../state/environments";
import { localEnvironmentIdAtom } from "../state/primaryEnvironment";
import { projectEnvironment } from "../state/projects";
import { useEnvironmentShellHasSnapshot } from "../state/shell";
import { useAtomCommand } from "../state/use-atom-command";
import ChatView from "./ChatView";

type ActiveTrajectoryTarget =
  | { kind: "server"; environmentId: EnvironmentId; threadId: ThreadId }
  | { kind: "draft"; environmentId: EnvironmentId; draftId: DraftId; threadId: ThreadId };

/**
 * Minimal trajectory-only host mounted when agent-engine web runs embedded
 * inside a cmux Agent Chat pane (`?cmuxEmbed=1`).
 *
 * Mounts ONLY the extracted chat trajectory + composer (`ChatView` with
 * `cmuxTrajectoryOnly`) — zero T3 sidebar, zero T3 header, zero T3 onboarding,
 * zero T3 drawers, zero T3 right panel, and zero T3 command palette.
 */
export function CmuxTrajectoryPane() {
  const localEnvironmentId = useAtomValue(localEnvironmentIdAtom);
  const localEnvironment = useEnvironment(localEnvironmentId);
  const shellHasSnapshot = useEnvironmentShellHasSnapshot(localEnvironment?.environmentId ?? null);
  const createProject = useAtomCommand(projectEnvironment.create, { reportFailure: false });

  const [embedParams] = useState(getCmuxEmbedParams);
  const [target, setTarget] = useState<ActiveTrajectoryTarget | null>(null);
  const [initError, setInitError] = useState<string | null>(null);
  const bootstrapStartedRef = useRef(false);

  const requestedServerThreadRef =
    localEnvironment && embedParams.threadId
      ? {
          environmentId: localEnvironment.environmentId,
          threadId: embedParams.threadId as ThreadId,
        }
      : null;
  const requestedServerShell = useQuietThreadShell(requestedServerThreadRef);

  const draftId = target?.kind === "draft" ? target.draftId : null;
  const draftSession = useComposerDraftStore((store) =>
    draftId === null ? null : store.getDraftSession(draftId),
  );
  const draftRedirect = useComposerDraftStore((store) =>
    draftId === null ? null : store.getPromotedDraftRedirect(draftId),
  );

  const environmentReady =
    localEnvironment?.connection.phase === "connected" &&
    localEnvironment.serverConfig !== null &&
    shellHasSnapshot;

  useEffect(() => {
    if (!environmentReady || !localEnvironment || !localEnvironment.serverConfig) {
      return;
    }
    if (bootstrapStartedRef.current || target !== null) {
      return;
    }

    const environmentId = localEnvironment.environmentId;
    const serverConfig = localEnvironment.serverConfig;

    // If cmux asked for an existing thread ID that is present in the snapshot, open it directly.
    if (embedParams.threadId && requestedServerShell !== null) {
      bootstrapStartedRef.current = true;
      setTarget({
        kind: "server",
        environmentId,
        threadId: embedParams.threadId as ThreadId,
      });
      return;
    }

    bootstrapStartedRef.current = true;
    let cancelled = false;

    const openDraftForCwd = async () => {
      try {
        const workspaceRoot = embedParams.cwd || serverConfig.cwd;
        let projectId: ProjectId | null =
          findProjectByPath(
            readProjects().filter((project) => project.environmentId === environmentId),
            workspaceRoot,
          )?.id ?? null;

        if (projectId === null) {
          const nextProjectId = newProjectId();
          const result = await createProject({
            environmentId,
            input: {
              projectId: nextProjectId,
              title: inferProjectTitleFromPath(workspaceRoot),
              workspaceRoot,
              createWorkspaceRootIfMissing: false,
              defaultModelSelection: null,
            },
          });
          if (result._tag === "Failure") {
            const error = squashAtomCommandFailure(result);
            throw error instanceof Error ? error : new Error("Could not open workspace folder.");
          }
          await waitForProject(scopeProjectRef(environmentId, nextProjectId));
          projectId = nextProjectId;
        }

        if (cancelled || projectId === null) return;

        const projectRef = scopeProjectRef(environmentId, projectId);
        const logicalProjectKey = scopedProjectKey(projectRef);
        const nextDraftId = newDraftId();
        const nextThreadId = newThreadId();
        const { setLogicalProjectDraftThreadId, applyStickyState } =
          useComposerDraftStore.getState();

        setLogicalProjectDraftThreadId(logicalProjectKey, projectRef, nextDraftId, {
          threadId: nextThreadId,
          createdAt: new Date().toISOString(),
          branch: null,
          worktreePath: null,
          envMode: "local",
          startFromOrigin: false,
          runtimeMode:
            serverConfig.settings?.defaultRuntimeMode ?? DEFAULT_SERVER_SETTINGS.defaultRuntimeMode,
        });
        applyStickyState(nextDraftId);

        setTarget({
          kind: "draft",
          environmentId,
          draftId: nextDraftId,
          threadId: nextThreadId,
        });
      } catch (error) {
        if (!cancelled) {
          bootstrapStartedRef.current = false;
          setInitError(error instanceof Error ? error.message : String(error));
        }
      }
    };

    void openDraftForCwd();
    return () => {
      cancelled = true;
    };
  }, [
    createProject,
    embedParams.cwd,
    embedParams.threadId,
    environmentReady,
    localEnvironment,
    requestedServerShell,
    target,
  ]);

  let content: React.ReactNode = null;
  if (initError !== null) {
    content = (
      <div className="flex flex-1 items-center justify-center p-6 text-sm text-muted-foreground">
        {initError}
      </div>
    );
  } else if (target === null) {
    content = (
      <div
        aria-busy="true"
        className="flex flex-1 items-center justify-center bg-background text-xs text-muted-foreground"
      />
    );
  } else if (target.kind === "server") {
    content = (
      <ChatView
        cmuxTrajectoryOnly
        environmentId={target.environmentId}
        threadId={target.threadId}
        routeKind="server"
      />
    );
  } else if (draftRedirect) {
    // Keep the same key across draft -> server promotion so ChatView does not remount.
    content = (
      <ChatView
        key={target.draftId}
        cmuxTrajectoryOnly
        environmentId={draftRedirect.environmentId}
        threadId={draftRedirect.threadId}
        routeKind="server"
      />
    );
  } else if (draftSession) {
    content = (
      <ChatView
        key={target.draftId}
        cmuxTrajectoryOnly
        draftId={target.draftId}
        environmentId={draftSession.environmentId}
        threadId={draftSession.threadId}
        routeKind="draft"
      />
    );
  } else {
    content = (
      <div
        aria-busy="true"
        className="flex flex-1 items-center justify-center bg-background text-xs text-muted-foreground"
      />
    );
  }

  return (
    <div
      data-cmux-trajectory-pane="true"
      className="flex h-dvh w-full min-h-0 min-w-0 flex-col overflow-hidden bg-background"
    >
      {content}
    </div>
  );
}
