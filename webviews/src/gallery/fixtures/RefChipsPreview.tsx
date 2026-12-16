// l10n-allow-file: public gallery sample prose, not shipped UI.
import { Markdown } from "../../agent-session/acpmux/conversation/Markdown";

// One reply naming an open, a merged, a closed and a draft pull request and two issues.
const REPLY = [
  "Status of the lane:",
  "",
  "- Open: acme/widgets#101, still in review.",
  "- Merged: acme/widgets#102 landed this morning.",
  "- Closed: acme/widgets#103 was superseded.",
  "- Draft: acme/widgets#104 waits on a design.",
  "- Issues: [acme/widgets#105](https://github.com/acme/widgets/issues/105) open and [acme/widgets#106](https://github.com/acme/widgets/issues/106) closed.",
  "",
  "Still text: `acme/widgets#1` in code.",
].join("\n");

export function RefChipsPreview() {
  return (
    <div className="github-ref-preview">
      <Markdown>{REPLY}</Markdown>
    </div>
  );
}
