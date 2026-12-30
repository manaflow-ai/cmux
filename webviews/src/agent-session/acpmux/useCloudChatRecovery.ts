import { useEffect, useRef, useState, useLayoutEffect } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { cloudChatState, type CloudChatIdentity, type CloudChatState } from "./cloudChatRecovery";
import { postNative } from "./native";
import { NativeError } from "./nativeError";
import { useT } from "./i18n";

type Props = {
  cloud?: CloudChatIdentity;
  /// The machine a Resume wakes when the chat has no handshake identity yet (a chat opened while its
  /// machine already slept): the app's paused link names it (cloudSleep.ts `cloudSleepingMachine`).
  wakeMachine?: string;
  session?: string;
  active: boolean;
  recheck(): Promise<void>;
  /// Each read's deadline (RECOVERY_READ_MS); tests shorten it.
  readMs?: number;
};

/// How long a resume runs before the card says it is taking longer than usual and Resume machine is
/// clickable again (`slow`). The reads go on past it: a machine that is still starting keeps
/// reading until it answers (cmux#35206 removed the hard deadline on purpose).
function cloudIdentityKey(cloud: CloudChatIdentity): string {
  let out = `${cloud.id.length}:${cloud.id}|${cloud.account.length}:`;
  for (let i = 0; i < cloud.account.length; i += 1) {
    const part = cloud.account[i];
    out += part == null ? "-|" : `s${part.length}:${part}|`;
  }
  return out;
}

const NOOP = () => {};
const RETURN_UNDEF = () => undefined;
const LATE_RESULT = { kind: "late" as const };

export const RESUME_SLOW_MS = 60_000;

/// One read of the loop (the account's machine list, then the chat's recheck) shares this one
/// deadline. A read that has not answered by then is let go and the next read starts a second
/// later: the card never stops reading because one native call never came back (a starved Mac, a
/// bridge that lost the answer). It is not a failure and ends nothing; the whole resume still has no
/// deadline (cmux#35206), and a late answer of a read let go changes nothing.
export const RECOVERY_READ_MS = 20_000;

/// `work`'s answer, or `late` once `deadline` (a `performance.now()` time) passes. `work` is not
/// cancelled: a native call has no cancel, and its late answer or refusal is dropped here. `signal`
/// (the chat was left) ends the wait at once, so no deadline timer outlives the card.
export async function beforeDeadline<T>(
  work: Promise<T>,
  deadline: number,
  signal?: AbortSignal,
): Promise<{ kind: "done"; value: T } | { kind: "late" }> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  let onAbort: (() => void) | undefined;
  const late = new Promise<{ kind: "late" }>((resolve) => {
    const finishLate = () => resolve(LATE_RESULT);
    timer = setTimeout(finishLate, Math.max(0, deadline - performance.now()));
    onAbort = finishLate;
    if (signal?.aborted) finishLate();
    else signal?.addEventListener("abort", finishLate, { once: true });
  });
  // A refusal that comes after the deadline belongs to no one.
  work.catch(NOOP);
  try {
    return await Promise.race([work.then((value) => ({ kind: "done" as const, value })), late]);
  } finally {
    clearTimeout(timer);
    if (onAbort) signal?.removeEventListener("abort", onAbort);
  }
}

// One read when the unavailable card appears. A resume reads the machine every second until the
// chat opens, the machine is deleted, a read fails for good, or the chat/account changes or
// unmounts; the resume has no deadline, each read has RECOVERY_READ_MS. Past RESUME_SLOW_MS it is
// `slow`, and Resume machine asks the machine to wake again while the reads continue.
export function useCloudChatRecovery({
  cloud,
  wakeMachine,
  session,
  active,
  recheck,
  readMs = RECOVERY_READ_MS,
}: Props) {
  const t = useT();
  const [state, setState] = useState<CloudChatState>();
  const [resuming, setResuming] = useState(false);
  const [error, setError] = useState(false);
  const [readRevision, setReadRevision] = useState(0);
  // Each click of Resume machine (the first, or one past the slow bound) starts its own slow clock.
  const [resumeRound, setResumeRound] = useState(0);
  const [slow, setSlow] = useState(false);
  const resumeAttempt = useRef(0);
  const resumeInFlight = useRef(false);
  const cloudRef = useRef(cloud);
  useLayoutEffect(() => {
    cloudRef.current = cloud;
  }, [cloud]);
  const identity = cloud ? cloudIdentityKey(cloud) : undefined;
  const [trackedIdentity, setTrackedIdentity] = useState(() => ({ identity, session }));
  if (trackedIdentity.identity !== identity || trackedIdentity.session !== session) {
    setTrackedIdentity({ identity, session });
    if (state !== undefined) setState(undefined);
    if (resuming) setResuming(false);
    if (error) setError(false);
  }
  if (!active) {
    if (resuming) setResuming(false);
    if (state !== undefined) setState(undefined);
  }
  const [trackedSlowRound, setTrackedSlowRound] = useState(() => ({ resuming, resumeRound }));
  if (trackedSlowRound.resuming !== resuming || trackedSlowRound.resumeRound !== resumeRound) {
    setTrackedSlowRound({ resuming, resumeRound });
    if (slow) setSlow(false);
  }
  useLayoutEffect(() => {
    resumeAttempt.current += 1;
    resumeInFlight.current = false;
    return () => {
      resumeAttempt.current += 1;
    };
  }, [identity, session]);
  useLayoutEffect(() => {
    if (!active) {
      resumeAttempt.current += 1;
      resumeInFlight.current = false;
    }
  }, [active]);
  useLayoutEffect(() => {
    if (!resuming) resumeInFlight.current = false;
  }, [resuming]);
  useEffect(() => {
    if (!resuming) return;
    const start = Date.now();
    const dueAt = start + RESUME_SLOW_MS;
    let done = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let unsubscribe: () => void = NOOP;
    const finish = () => {
      if (done) return;
      done = true;
      timer = undefined;
      unsubscribe();
      setSlow(true);
    };
    const arm = (now = Date.now()) => {
      if (done || timer !== undefined || isPageHidden()) return;
      const remaining = Math.max(0, dueAt - now);
      if (remaining === 0) {
        finish();
        return;
      }
      // timeout: mark cloud resume slow after RESUME_SLOW_MS (hibernates while hidden)
      timer = setTimeout(finish, remaining);
    };
    arm(start);
    if (!done) {
      unsubscribe = onPageVisibilityChange((hidden) => {
        if (hidden) {
          if (timer !== undefined) {
            clearTimeout(timer);
            timer = undefined;
          }
          return;
        }
        arm();
      });
    }
    return () => {
      done = true;
      unsubscribe();
      if (timer !== undefined) clearTimeout(timer);
    };
  }, [resuming, resumeRound]);
  useEffect(() => {
    let disposed = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let nextRetryAt: number | undefined;
    let unsubscribe: () => void = NOOP;
    const left = new AbortController();
    if (!resuming) setState(undefined);
    const stopPolling = () => {
      nextRetryAt = undefined;
      unsubscribe();
      unsubscribe = NOOP;
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    };
    const finishResume = (failed = false) => {
      stopPolling();
      // Late attach failures no longer own the card after recovery stops.
      resumeAttempt.current += 1;
      resumeInFlight.current = false;
      setResuming(false);
      if (failed) setError(true);
    };
    const armRetry = (now = Date.now()) => {
      if (disposed || !resuming || timer !== undefined || nextRetryAt === undefined || isPageHidden()) return;
      const remaining = Math.max(0, nextRetryAt - now);
      // timeout: poll cloud machine state during active resume (hibernates while hidden)
      timer = setTimeout(() => {
        timer = undefined;
        nextRetryAt = undefined;
        void read();
      }, remaining);
    };
    if (resuming) {
      unsubscribe = onPageVisibilityChange((hidden) => {
        if (hidden) {
          if (timer !== undefined) {
            clearTimeout(timer);
            timer = undefined;
          }
          return;
        }
        armRetry();
      });
    }
    // A failed or superseded inventory read says nothing about the accepted wake.
    // Keep the paused card while the machine reconnects.
    const retry = () => {
      if (disposed || !resuming) return;
      const now = Date.now();
      // timeout: 1s retry spacing between cloud recovery reads (hibernates while hidden)
      nextRetryAt = now + 1_000;
      armRetry(now);
    };
    // One deadline per read, shared by its list and its recheck. A read past it is let go and the
    // next one starts (`retry`): a slow machine is never a terminal resume failure, and a call that
    // never answers no longer stops the reads for good. The card reads again only while resuming.
    const read = async () => {
      if (disposed || !active) return;
      // A chat with no handshake identity yet (opened while its machine slept) woken by its paused
      // link's machine (`wakeMachine`): no list read can name its machine, so the resume asks the pane
      // to connect each second; the handshake then gives the identity and the reads above take over.
      if (!identity) {
        if (!resuming) return;
        await beforeDeadline(recheck(), performance.now() + readMs, left.signal).catch(RETURN_UNDEF);
        retry();
        return;
      }
      const deadline = performance.now() + readMs;
      await runRecoveryRead(
        async () => {
          const replyResult = await beforeDeadline(
            postNative(resuming ? "cloudMachine.list" : "cloudMachine.recoveryList"),
            deadline,
            left.signal,
          );
          if (disposed) return;
          if (replyResult.kind === "late") {
            retry();
            return;
          }
          const reply = replyResult.value;
          const next = cloudChatState(cloudRef.current!, reply);
          if (next !== undefined || !resuming) setState(next);
          if (resuming && next !== "deleted" && next !== undefined) {
            const rechecked = await beforeDeadline(recheck(), deadline, left.signal);
            if (disposed) return;
            if (rechecked.kind === "late") {
              retry();
              return;
            }
          }
          if (disposed) return;
          if (next === "deleted") {
            finishResume();
            return;
          }
          retry();
        },
        (cause) => {
          if (disposed) return;
          if (resuming && cause instanceof NativeError && cause.retryable === false) {
            finishResume(true);
            return;
          }
          retry();
        },
      );
    };
    void read();
    return () => {
      disposed = true;
      stopPolling();
      left.abort();
    };
  }, [identity, session, active, resuming, recheck, readRevision, readMs]);

  const resume = () => {
    // Past the slow bound a click wakes the machine again; the reads already running go on.
    const again = resuming && slow;
    const machine = cloud?.id ?? wakeMachine;
    if (!machine || (resuming && !again) || (resumeInFlight.current && !again)) return;
    resumeInFlight.current = true;
    setError(false);
    setResumeRound((round) => round + 1);
    // Send the native call synchronously from the click: it consumes this gesture. The existing
    // attach path resumes this machine for either Cloud backend without opening another workspace.
    const attempt = ++resumeAttempt.current;
    const action = postNative("cloudMachine.attach", { id: machine });
    setResuming(true);
    void action.catch(() => {
      if (resumeAttempt.current === attempt) {
        resumeAttempt.current += 1;
        resumeInFlight.current = false;
        setResuming(false);
        setError(true);
      }
    });
  };
  return {
    state: active ? state : undefined,
    resume,
    refresh: () => setReadRevision((value) => value + 1),
    resuming,
    /// The resume has run past RESUME_SLOW_MS: the card says so and Resume machine works again.
    slow: resuming && slow,
    error: error ? t("unavailable.resumeFailed") : undefined,
  };
}

async function runRecoveryRead(work: () => Promise<void>, onError: (cause: unknown) => void): Promise<void> {
  try {
    await work();
  } catch (cause) {
    onError(cause);
  }
}
