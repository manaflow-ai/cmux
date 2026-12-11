// l10n-allow-file: gallery fixture (sample reply), not shipped UI.
// The reply Leo showed on 2026-12-10 ("went to helper e1719a86"), with each agent chip look.
import { AgentIdChip, type AgentIdLook } from "./TextIdChip";
import { UrlChip } from "./LinkChips";
import { GitHubMark } from "../conversation/icons";

export function AgentIdChipPreview({ look }: { look: AgentIdLook | "before" }) {
  const helper =
    look === "before" ? (
      <UrlChip
        href="https://github.com/manaflow-ai/cmux/commit/e1719a86"
        icon={<GitHubMark size={14} className="cv-link__icon cv-link__icon--gh" />}
      >
        e1719a86
      </UrlChip>
    ) : (
      <AgentIdChip id="e1719a86f3b24c0d" label="e1719a86" look={look} />
    );
  const session =
    look === "before" ? "cmux34/opus-lane" : <AgentIdChip id="cmux34/opus-lane" label="cmux34/opus-lane" look={look} />;
  return (
    <div className="cv-assistant" style={{ padding: 16 }}>
      <p className="cv-p">
        The flaky test went to helper {helper}, which merged it as{" "}
        <UrlChip
          href="https://github.com/manaflow-ai/cmux/commit/3f9a2c1"
          icon={<GitHubMark size={14} className="cv-link__icon cv-link__icon--gh" />}
        >
          3f9a2c1
        </UrlChip>
        ; {session} is still on the docs pass.
      </p>
    </div>
  );
}
