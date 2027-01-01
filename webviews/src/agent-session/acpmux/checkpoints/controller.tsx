import { useCallback, useEffect, useMemo, useRef, useState, useSyncExternalStore, useLayoutEffect } from "react";
import { CheckpointClient, type CheckpointClientOptions, type CheckpointClientState, type Request } from "./client";
import type { CheckpointTarget } from "./protocol";
import { CheckpointReview } from "./Review";
import type { CheckpointStrings } from "./strings";
import { useSessionScopedState } from "../useSessionScopedState";

/** The client state's fields the pane reads (the rest, `target` and `capabilities`, only the client does). */
const REVIEW_FIELDS = ["supported", "error", "record", "list", "busy", "pending"] as const;

/** One intent path for the palette, pane header and Changes toolbar. No snapshot work runs in the page. */
export function useCheckpoints({
  request,
  target,
  online,
  strings,
  options,
  variant = "compact",
}: {
  request: Request;
  target?: CheckpointTarget;
  online: boolean;
  strings: CheckpointStrings;
  options?: CheckpointClientOptions;
  variant?: "compact" | "expanded";
}) {
  const [client] = useState(
    () =>
      new CheckpointClient(request, {
        ...options,
        capabilities:
          options?.capabilities ?? (() => request("git.capabilities", {}) as Promise<{ checkpoints: boolean }>),
      }),
  );
  const subscribe = useCallback((listener: () => void) => client.subscribe(listener), [client]);
  // The pane draws only what the review reads, so the snapshot holds those fields: a change to the target or the
  // capability list (every attach's select and capability read) hands back the same object and redraws nothing.
  const shown = useRef<{ client: CheckpointClient; state: CheckpointClientState } | undefined>(undefined);
  const read = useCallback(() => {
    const now = client.getSnapshot();
    const was = shown.current?.client === client ? shown.current.state : undefined;
    if (was && REVIEW_FIELDS.every((field) => Object.is(was[field], now[field]))) return was;
    const kept = { ...now };
    delete kept.target;
    delete kept.capabilities;
    shown.current = { client, state: kept };
    return kept;
  }, [client]);
  const state = useSyncExternalStore(subscribe, read);
  const cwd = target?.cwd;
  const sessionId = target?.sessionId;
  const hostKind = target?.hostKind;
  const currentTarget = useMemo(() => (cwd ? { cwd, sessionId, hostKind } : undefined), [cwd, sessionId, hostKind]);
  const targetKey = currentTarget
    ? `${currentTarget.cwd}\0${currentTarget.sessionId ?? ""}\0${currentTarget.hostKind ?? ""}`
    : "";
  const [open, setOpen] = useSessionScopedState(targetKey, false);
  const [copyError, setCopyError] = useSessionScopedState(targetKey, false);
  const mountedRef = useRef(true);
  const copySeqRef = useRef(0);
  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
      copySeqRef.current += 1;
    };
  }, []);
  useLayoutEffect(() => {
    client.select(currentTarget);
    copySeqRef.current += 1;
  }, [client, currentTarget]);
  // Mount and reconnect are the only capability reads. There is no catalog fetch or polling.
  useEffect(() => {
    client.setOnline(online);
    if (online) void client.refreshCapabilities();
  }, [client, online]);
  const supported = state.supported && online && !!currentTarget?.cwd && currentTarget.hostKind !== "cloud";
  const valid = useRef(supported);
  useLayoutEffect(() => {
    valid.current = supported;
  }, [supported]);
  const ignore = (promise: Promise<unknown>) => void promise.catch(() => undefined);
  const show = useCallback(() => {
    if (!valid.current || !client.beginReview()) return;
    copySeqRef.current += 1;
    setOpen(true);
    setCopyError(false);
    ignore(
      (async () => {
        await client.recoverPending();
        if (!client.getSnapshot().pending && !client.getSnapshot().record)
          await client.list({ include_candidates: true });
      })(),
    );
  }, [client, setCopyError, setOpen]);
  const error = state.error;
  const message = copyError
    ? strings.failed
    : !online
      ? strings.offline
      : error?.reason === "repository_changed"
        ? strings.changed
        : error?.code === "operation.unsupported"
          ? strings.unsupported
          : error
            ? (error.origin === "session_host" || error.origin === "native") && error.message !== error.code
              ? error.message
              : strings.failed
            : undefined;
  const review =
    open && (supported || !online) ? (
      <CheckpointReview
        key={`${currentTarget?.sessionId ?? ""}:${currentTarget?.cwd ?? ""}:${state.record?.checkpoint_id ?? "draft"}`}
        list={state.list}
        record={state.record}
        busy={!online ? "offline" : state.busy}
        pending={!!state.pending}
        error={message}
        strings={strings}
        variant={variant}
        onCancel={() => {
          copySeqRef.current += 1;
          setOpen(false);
          setCopyError(false);
        }}
        onRefresh={() => ignore(client.list({ include_candidates: true }))}
        onRetry={() => ignore(client.retry())}
        onCreate={(paths) => {
          if (!state.list) return;
          ignore(
            client.create({
              include_untracked: paths,
              expected_repository_id: state.list.repository_id,
              expected_worktree_id: state.list.worktree_id,
              reason: "manual",
            }),
          );
        }}
        onKeep={(record) =>
          ignore(
            client.pin({
              checkpoint_id: record.checkpoint_id,
              pin_id: `user:${crypto.randomUUID()}`,
              reason: "manual",
            }),
          )
        }
        onRelease={(record, pinId) => ignore(client.unpin({ checkpoint_id: record.checkpoint_id, pin_id: pinId }))}
        onCopy={(record) => {
          const seq = ++copySeqRef.current;
          setCopyError(false);
          const clipboard = navigator.clipboard;
          if (!clipboard?.writeText) {
            if (mountedRef.current && copySeqRef.current === seq) setCopyError(true);
            return Promise.reject(new Error("Clipboard unavailable"));
          }
          return clipboard.writeText(record.ref).catch((error) => {
            if (mountedRef.current && copySeqRef.current === seq) setCopyError(true);
            throw error;
          });
        }}
      />
    ) : null;
  return { supported, show, review, open: !!review };
}
