import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { translate, useT, type StringKey, type Translate } from "../i18n";
import type { HeaderCheck, HeaderPullRequest } from "./headerState";
import { readyToMerge } from "./pullRequestMergeModel";
import type { Merging, MergeResult } from "./PullRequestMerge";
import { usePullRequestActions, type PullRequestAction } from "./usePullRequestActions";

export function checkPresentation(check: HeaderCheck, t: Translate = translate): string {
  const marker = check.state === "failed" ? "✕" : check.state === "pending" ? "…" : "✓";
  const base = check.onBase === true ? ` ${t("header.prCheckOnBase")}` : "";
  return `${marker} ${check.name}${base}`;
}

const PR_STATE_KEYS: Record<string, StringKey> = {
  open: "header.prState.open",
  draft: "header.prState.draft",
  merged: "header.prState.merged",
  closed: "header.prState.closed",
};

/// The status text and compact badge shared by the DOM chip and native row. Aggregate state
/// remains authoritative when individual check rows are missing or incomplete.
export function pullRequestStatus(pr: HeaderPullRequest, t: Translate): { label: string; badge: string } {
  const stateKey = Object.hasOwn(PR_STATE_KEYS, pr.state) ? PR_STATE_KEYS[pr.state] : undefined;
  const state = stateKey ? t(stateKey) : pr.state;
  let failedRows = 0;
  let pendingRows = 0;
  let failedOnBaseRows = 0;
  const checkList = pr.checkList;
  for (let i = 0; i < checkList.length; i += 1) {
    const check = checkList[i]!;
    if (check.state === "failed") {
      failedRows += 1;
      if (check.onBase === true) failedOnBaseRows += 1;
    } else if (check.state === "pending") {
      pendingRows += 1;
    }
  }
  const { passed, total } = pr.checks;
  const hasFailed = pr.checks.state === "failing" || failedRows > 0;
  const hasPending = pr.checks.state === "pending" || pendingRows > 0;
  const onBase = Math.max(pr.checks.failingOnBase ?? 0, failedOnBaseRows);
  const label =
    total === 0
      ? t("header.pullRequestLabel", { number: pr.number, state })
      : failedRows > 0
        ? t("header.pullRequestLabelFailing", { number: pr.number, state, passed, total, failed: failedRows })
        : t("header.pullRequestLabelChecks", { number: pr.number, state, passed, total });
  const number = `#${pr.number}${pr.state === "open" ? "" : ` ${state}`}`;
  const badge = hasFailed
    ? `${number} ✕${failedRows || ""} · ${passed}/${total}`
    : hasPending
      ? `${number} …${pendingRows || ""} · ${passed}/${total}`
      : total > 0
        ? `${number} ✓${passed}/${total}`
        : number;
  const checkState = hasFailed
    ? failedRows === 0 || total === 0
      ? t("rail.checksFailing")
      : undefined
    : hasPending
      ? t("rail.checksPending")
      : undefined;
  return {
    label: checkState ? `${label} · ${checkState}` : label,
    badge: onBase > 0 ? `${badge} · ${onBase} ${t("header.prCheckOnBase")}` : badge,
  };
}
export interface HeaderOperationAction {
  label: string;
  enabled: boolean;
  run(): void;
}
export interface PullRequestOps {
  actions?: (HeaderOperationAction & { id: string })[];
  displayed?: HeaderPullRequest;
  headSha?: string;
  actionMessages?: string[];
  identity: string;
  merging: Merging;
  start?: HeaderOperationAction;
  confirm?: HeaderOperationAction;
  cancel?: HeaderOperationAction;
  messages: string[];
  question?: string;
}
export function mergeView(pr: HeaderPullRequest, state: Merging, t: Translate) {
  return {
    visible: state.step !== "idle" || readyToMerge(pr),
    confirming: state.step === "confirm" || state.step === "merging",
    question: t("header.prMergeQuestion", { number: pr.number }),
    start: t("header.prMerge"),
    confirm: t(state.step === "merging" ? "header.prMerging" : "header.prMergeConfirm"),
    cancel: t("header.prMergeCancel"),
    message:
      state.step === "failed"
        ? state.message
        : state.step === "merged" || state.step === "queued"
          ? t(state.step === "merged" ? "header.prMerged" : "header.prMergeQueued")
          : undefined,
  };
}
export function runPullRequestMerge(
  pr: HeaderPullRequest,
  set: (state: Merging) => void,
  merge: (pr: { number: number; url: string }) => Promise<MergeResult>,
  t: Translate,
) {
  set({ step: "merging" });
  void (async () => {
    try {
      const result = await merge({ number: pr.number, url: pr.url });
      set({ step: result.queued ? "queued" : "merged" });
    } catch (error) {
      set({
        step: "failed",
        message: error instanceof Error && error.message ? error.message : t("header.prMergeFailed"),
      });
    }
  })();
}
const prIdentityPart = (value: string | undefined) => (value === undefined ? "-" : `s${value.length}:${value}`);

/// Injective scalar identity key for a PR target (zero array/JSON allocation per render).
export function prIdentityKey(
  scope: string | undefined,
  url: string,
  number: number,
  headSha: string | undefined,
): string {
  return `${prIdentityPart(scope)}|${prIdentityPart(url)}|${number}|${prIdentityPart(headSha)}`;
}

const IDLE_MERGING: Merging = { step: "idle" };

type PullRequestTarget = { identity: string; state: Merging };

function createPullRequestTargetTracker() {
  let current: PullRequestTarget | undefined;
  return {
    forIdentity(identity: string): PullRequestTarget {
      if (!current || current.identity !== identity) {
        current = { identity, state: IDLE_MERGING };
      }
      return current;
    },
    setState(target: PullRequestTarget, next: Merging) {
      target.state = next;
    },
  };
}

/// Each target generation owns its completions, including A → B → A. Synchronous clicks see
/// pending immediately. DOM/native switches share this operation instead of mounting a new one.
export function usePullRequestOps(
  pr: HeaderPullRequest | undefined,
  merge?: (pr: { number: number; url: string }) => Promise<MergeResult>,
  action?: PullRequestAction,
  scope?: string,
): PullRequestOps {
  const actions = usePullRequestActions(pr, action, scope);
  const t = useT();
  const [record, setRecord] = useState<{ target: PullRequestTarget; state: Merging } | undefined>(undefined);
  const alive = useRef(true);
  const identity = pr ? prIdentityKey(scope, pr.url, pr.number, actions.headSha ?? pr.headSha) : "";
  const [targets] = useState(createPullRequestTargetTracker);
  const target = targets.forIdentity(identity);
  const live = useRef(target);
  useLayoutEffect(() => {
    live.current = target;
  }, [target]);
  useEffect(() => {
    alive.current = true;
    return () => {
      alive.current = false;
    };
  }, []);
  const set = (next: Merging) => {
    if (!alive.current || live.current !== target) return;
    targets.setState(target, next);
    setRecord({ target, state: next });
  };
  const state = record?.target === target ? record.state : IDLE_MERGING;
  if (!pr || !merge) return { identity, merging: state, messages: [], ...actions };
  const displayed = actions.displayed ?? pr;
  const view = mergeView(displayed, state, t);
  const current = () => alive.current && live.current === target;
  return {
    identity,
    merging: state,
    ...actions,
    messages: view.message ? [view.message] : [],
    ...(view.confirming
      ? {
          question: view.question,
          confirm: {
            label: view.confirm,
            enabled: state.step === "confirm",
            run: () => {
              if (current() && target.state.step === "confirm") runPullRequestMerge(displayed, set, merge, t);
            },
          },
          cancel: {
            label: view.cancel,
            enabled: state.step === "confirm",
            run: () => {
              if (current() && target.state.step === "confirm") set({ step: "idle" });
            },
          },
        }
      : view.visible && state.step !== "merged" && state.step !== "queued"
        ? {
            start: {
              label: view.start,
              enabled: true,
              run: () => {
                if (current() && (target.state.step === "idle" || target.state.step === "failed"))
                  set({ step: "confirm" });
              },
            },
          }
        : {}),
  };
}
