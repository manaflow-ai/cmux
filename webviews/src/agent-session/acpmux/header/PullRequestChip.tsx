// The chat branch's pull request in the header (cx-tcwj, Codex desktop's PR chip): its number, a
// dot for its checks, and a name that says both. A click opens its status (cx-ncc.77.1): the title,
// linking the pull request, its state and review, and each check, failing first, linking its run.
// The App pushes it with the header state, again while checks run and when a turn ends. A green
// one offers Merge (PullRequestMerge.tsx, cx-ncc.77.4).
import { useRef, useState } from "react";
import { useT, type StringKey } from "../i18n";
import { Icon } from "../icons/Icon";
import { Popover } from "../../../ui/Popover";
import { usePopoverTrigger } from "../../../ui/popoverTrigger";
import type { HeaderPullRequest } from "./headerState";
import { PullRequestMerge, type MergeResult } from "./PullRequestMerge";
import { pullRequestStatus, usePullRequestOps, type PullRequestOps } from "./pullRequestOps";
import { FinishBurst } from "../finish/FinishBurst";
import { usePullRequestFinish } from "../finish/finishMoments";
import { PullRequestActions } from "./PullRequestActions";
import { nativeRowPopupAnchor, useNativeRowPopupClose } from "./useNativeRowPopup";
import type { NativeRowPopupRequest } from "./nativeRowPopup";

const BADGES: Record<string, StringKey> = {
  open: "header.prBadge.open",
  draft: "header.prBadge.draft",
  merged: "header.prBadge.merged",
  closed: "header.prBadge.closed",
};
const REVIEWS: Record<string, StringKey> = {
  approved: "header.prReview.approved",
  changes_requested: "header.prReview.changesRequested",
  review_required: "header.prReview.required",
};

export function PullRequestChip({
  pullRequest: initialPullRequest,
  onMerge,
  ops,
  anchored,
}: {
  pullRequest: HeaderPullRequest;
  /// Opened by the native row's pull request button (nativeRowPopup.ts): the same popover at its frame, no chip.
  anchored?: NativeRowPopupRequest;
  /// Merge (PullRequestMerge.tsx); absent where the chat can't merge from here.
  onMerge?: (pullRequest: { number: number; url: string }) => Promise<MergeResult>;
  ops?: PullRequestOps;
}) {
  const t = useT();
  const [open, setOpen] = useState(false);
  const fallbackOps = usePullRequestOps(ops ? undefined : initialPullRequest, onMerge);
  const mergedOps = ops ?? fallbackOps;
  const pullRequest = mergedOps.displayed ?? initialPullRequest;
  const [button, setButton] = useState<HTMLButtonElement | null>(null);
  const buttonRef = useRef<HTMLButtonElement | null>(null);
  const trigger = usePopoverTrigger(open, setOpen);
  const { number, checks } = pullRequest;
  const { label } = pullRequestStatus(pullRequest, t);
  const review = REVIEWS[pullRequest.review];
  // Green checks or a merge that just happened (finish/finishMoments.ts).
  const finish = usePullRequestFinish(pullRequest.url);
  const closeAnchored = useNativeRowPopupClose(anchored);
  const popoverOpen = anchored ? true : open;
  return (
    <>
      {!anchored && (
        <button
          ref={(element) => {
            buttonRef.current = element;
            setButton(element);
          }}
          type="button"
          className="acpmux-header-tool acpmux-header-pr"
          data-state={pullRequest.state}
          data-checks={checks.state}
          data-finish={finish}
          aria-label={label}
          {...trigger}
        >
          <Icon name="git.pullrequest" size={14} />#{number}
          {finish === "merged" && <FinishBurst />}
        </button>
      )}
      <Popover
        key={anchored?.seq}
        id={trigger["aria-controls"]}
        fade
        open={popoverOpen}
        // The chip owns opening; Base UI only reports dismissals (Escape and outside press).
        onOpenChange={(next) => {
          if (next) return;
          setOpen(false);
          if (anchored) closeAnchored();
        }}
        anchor={anchored ? nativeRowPopupAnchor(anchored.rect) : button}
        label={label}
        className="acpmux-pr-status"
        side="bottom"
        finalFocus={anchored ? false : buttonRef}
      >
        <a className="acpmux-pr-title" href={pullRequest.url}>
          {pullRequest.title || `#${number}`}
        </a>
        <div className="acpmux-pr-facts">
          <span className="acpmux-pr-state" data-state={pullRequest.state}>
            {BADGES[pullRequest.state] ? t(BADGES[pullRequest.state]!) : pullRequest.state} #{number}
          </span>
          {review && (
            <span className="acpmux-pr-review" data-review={pullRequest.review}>
              {t(review)}
            </span>
          )}
          {pullRequest.mergeable === "conflicting" && (
            <span className="acpmux-pr-conflicts">{t("header.prConflicts")}</span>
          )}
        </div>
        {pullRequest.checkList.length === 0 ? (
          <div className="acpmux-pr-none">{t("header.prNoChecks")}</div>
        ) : (
          <ul className="acpmux-pr-checks" aria-label={t("header.prChecks")}>
            {pullRequest.checkList.map((check, index) => (
              <li
                key={`${check.name}\u0000${index}`}
                className="acpmux-pr-check"
                data-state={check.state}
                // A failure the base branch's tip has too is nobody's to fix here, so its dot is a
                // warning rather than a danger and the row says why.
                data-on-base={check.onBase === true ? "" : undefined}
              >
                {check.url ? <a href={check.url}>{check.name}</a> : <span>{check.name}</span>}
                {check.onBase === true && <span className="acpmux-pr-check__onBase">{t("header.prCheckOnBase")}</span>}
              </li>
            ))}
          </ul>
        )}
        <PullRequestMerge ops={mergedOps} />
        <PullRequestActions ops={mergedOps} />
      </Popover>
    </>
  );
}
