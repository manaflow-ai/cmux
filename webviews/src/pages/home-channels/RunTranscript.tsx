// Full run details above the reply. Virtualized rows can mount outside the viewport: only read
// their bounded, paginated steps when actually visible. Run events update just this entry.
import { hasIntersectionObserver, observeElementIntersection } from "../../ui/sharedIntersectionObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { memo, useEffect, useRef, useState } from "react";
import type { ChatDetail } from "../../agent-session/acpmux/chatDetail";
import type { Strings } from "../shared/i18n";
import type { RunEntry } from "./runs";
import type { HomeRun } from "./types";
import { RunSteps } from "./RunSteps";

export const RunTranscript = memo(function RunTranscript({
  entry,
  strings,
  onLoad,
  agentNames,
  detail,
}: {
  entry: RunEntry;
  strings: Strings;
  onLoad(run: HomeRun): void;
  agentNames: ReadonlyMap<string, string>;
  /** The ladder level: what opens (chatDetail.ts detailParts). */
  detail?: ChatDetail;
}) {
  const element = useRef<HTMLElement>(null);
  const [visible, setVisible] = useState(false);
  useEffect(() => {
    const target = element.current;
    if (!target) return;
    const doc = target.ownerDocument;
    let inView = false;
    const sync = () => setVisible(inView && !isPageHidden(doc));
    const stopVisibility = onPageVisibilityChange(sync, doc);
    // Older web engines still show the run; the timeline bounds mounted rows.
    if (!hasIntersectionObserver(target)) {
      inView = true;
      sync();
      return stopVisibility;
    }
    const stopIntersection = observeElementIntersection(target, (record) => {
      inView = record.isIntersecting;
      sync();
    });
    return () => {
      stopVisibility();
      stopIntersection();
    };
  }, []);
  useEffect(() => {
    if (visible && !entry.complete) onLoad(entry.run);
  }, [visible, entry, onLoad]);
  const { run, steps } = entry;
  return (
    <section ref={element} className="lg-run-transcript" aria-label={run.title || strings.t("run.title")}>
      {steps.length === 0 && <p className="lg-run-empty">{strings.t(entry.complete ? "run.empty" : "run.starting")}</p>}
      <RunSteps run={run} steps={steps} agentNames={agentNames} detail={detail} />
      {run.status === "failed" && run.error && (
        <p className="lg-run-error" role="alert">
          {run.error}
        </p>
      )}
    </section>
  );
});
