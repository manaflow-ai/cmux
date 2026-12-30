import type { ComposerStatus, FooterFact } from "./composerStatusModel";
import { useT } from "./i18n";
import "./hostFoot.css";

/// The session's live counters in the composer's quiet row (RFD 0130 "the pulse"; Leo, 2026-11-22:
/// "what else could we add that fits? metadata about stuff is one. because who wants to open up
/// session info these days!?"). acpmux decides the facts and which are live (composer_status.rs
/// `composer_status`: subagents running, messages queued, each only when above zero); the pane only
/// draws them. Nothing shows at zero, so an idle chat's row is unchanged.
///
/// Each counter is a glyph and a number (tabular, "9+" past nine). Hover gives its words and the
/// session's rundown acpmux sent with it (machine, folder, branch, harness, model), so where a chat
/// runs and what it is doing is one hover away instead of in Session Info.
const COUNTED = new Set<FooterFact["kind"]>(["subagents", "queued"]);
const RUNDOWN = new Set<FooterFact["kind"]>(["machine", "folder", "branch", "harness", "model"]);

export function SessionPulse({ status }: { status: ComposerStatus | undefined }) {
  const t = useT();
  const live = (status?.facts ?? []).filter((fact) => fact.live && COUNTED.has(fact.kind) && (fact.count ?? 0) > 0);
  if (live.length === 0) return null;
  const rundown = (status?.facts ?? [])
    .flatMap((fact) => (RUNDOWN.has(fact.kind) && fact.text ? [fact.text] : []))
    .join(" · ");
  return (
    <span className="acpmux-session-pulse" data-session-pulse>
      {live.map((fact) => {
        const count = fact.count ?? 0;
        const words = t(fact.kind === "subagents" ? "composer.fact.subagents" : "composer.fact.queued", { n: count });
        return (
          <output
            key={fact.kind}
            className="acpmux-session-pulse-count"
            data-fact={fact.kind}
            title={rundown ? `${words}\n${rundown}` : words}
            aria-label={words}
          >
            {fact.kind === "subagents" ? <SubagentsGlyph /> : <QueuedGlyph />}
            <span className="acpmux-session-pulse-number">{count > 9 ? "9+" : count}</span>
          </output>
        );
      })}
    </span>
  );
}

const SubagentsGlyph = () => (
  <svg
    viewBox="0 0 16 16"
    width="12"
    height="12"
    aria-hidden="true"
    fill="none"
    stroke="currentColor"
    strokeWidth="1.3"
  >
    <circle cx="8" cy="4" r="1.8" />
    <circle cx="3.8" cy="12" r="1.8" />
    <circle cx="12.2" cy="12" r="1.8" />
    <path d="M8 5.8v2.4M8 8.2 4.8 10.4M8 8.2l3.2 2.2" />
  </svg>
);

const QueuedGlyph = () => (
  <svg
    viewBox="0 0 16 16"
    width="12"
    height="12"
    aria-hidden="true"
    fill="none"
    stroke="currentColor"
    strokeWidth="1.3"
  >
    <path d="M3 4.5h10M3 8h10M3 11.5h6" />
  </svg>
);
