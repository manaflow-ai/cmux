// l10n-allow-file: gallery fixtures, not shipped UI.
// The Review inbox page (cmux-page://cmux.review/): the same ReviewPage main.tsx mounts, over the mock
// `cmux.review.*` provider instead of the host bridge, in each of its three layouts.
import { useEffect, useState } from "react";
import { componentEntry } from "../../gallery/format";
import { createStrings } from "../shared/i18n";
import table from "./generated/strings.json";
import { ReviewPage } from "./ReviewPage";
import { MockReviewProvider, type MockReviewKind } from "./mockProvider";
import { ReviewStore } from "./store";
import type { ReviewLayout } from "./types";

type Props = { kind?: MockReviewKind; layout?: ReviewLayout; select?: number };

function ReviewGallery({ kind = "cards", layout = "list", select }: Props) {
  const [store] = useState(() => new ReviewStore(new MockReviewProvider(kind), {}, layout));
  const [strings] = useState(() => createStrings(table));
  useEffect(() => {
    void store.start().then(() => (select ? store.select(select) : undefined));
  }, [store, select]);
  return <ReviewPage store={store} strings={strings} />;
}

export default componentEntry<Props>({
  id: "pages.review",
  title: "Review inbox",
  area: "Pages",
  height: 720,
  widths: { narrow: 560, normal: 1000, wide: 1400 },
  covers: ["page:cmux.review", "pages/review/ReviewPage.tsx"],
  load: async () => ReviewGallery,
  styles: async () => {
    await import("../shared/pageBase.css");
    await import("./styles.css");
  },
  variants: {
    list: {
      note: "(A) The cards as a list, the chosen one whole beside it: before/after pictures side by side.",
      props: { layout: "list" },
    },
    focus: {
      note: "(B) One big card at a time, its media first: decide and the next one comes.",
      props: { layout: "focus" },
    },
    grid: { note: "(C) Media-first tiles; the chosen one opens below.", props: { layout: "grid" } },
    held: { note: "A held, high-risk card: the badge and why.", props: { layout: "list", select: 82739 } },
    red: {
      note: "Red checks name the failed ones; four same-change PRs fold into one card.",
      props: { layout: "list", select: 83555 },
    },
    empty: {
      note: "Nothing needs a decision; the footer still says what was approved without you.",
      props: { kind: "empty" },
    },
  },
});
