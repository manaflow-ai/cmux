// l10n-allow-file: gallery fixtures (public-safe sample chats), not shipped UI.
// The sidebar's chat history blocks (cmux-page://cmux.sidebar-chats/): the page's own mount over the mock
// host, in a 260 wide strip standing in for the sidebar list's gap. The look is the AppKit block's
// (SidebarChatHistoryView, deleted with this page): the header in the section header's quiet style,
// rows at the row height with the row hover fill, Earlier's titles in secondary ink. Chosen: the
// native look (`few-rows` and the rest). `v2-dense-meta` and `v3-no-marks` are the alternatives it was
// weighed against.
import { useEffect, useRef } from "react";
import { componentEntry } from "../../gallery/format";
import { FIXTURE_METRICS, FIXTURE_STRINGS, fixtureBlock, fixtureRows } from "./fixtures";
import type { SidebarChatsBlock, SidebarChatsSlice, SidebarChatsStrings } from "./model";

type Props = {
  block: SidebarChatsBlock;
  hover?: number;
  slice?: Omit<SidebarChatsSlice, "revision">;
  strings?: SidebarChatsStrings;
};

// Stress fixtures: names no row width holds, so the title must give way before the age and the chevron do.
const UNBROKEN = "leo--oec-sidebar/webviews/src/pages/sidebar-chats/SidebarChats.tsx#an-unbroken-path-with-no-spaces";
const LONG =
  "Investigate why the sidebar's chat history jumps after a relaunch when the session tree is on and the window is narrow";
const LONG_STRINGS: SidebarChatsStrings = {
  pinned: "Angeheftete Unterhaltungen aus allen Projekten",
  earlier: "Frühere Unterhaltungen aus allen Projekten und Geräten",
  showMore: "Weitere Unterhaltungen aus allen Projekten anzeigen",
  loading: "Unterhaltungen werden von allen Geräten geladen…",
};

function SidebarChatsGallery(props: Props) {
  const host = useRef<HTMLDivElement>(null);
  const key = JSON.stringify(props);
  useEffect(() => {
    const root = host.current;
    if (!root) return;
    const { block, hover, slice, strings } = JSON.parse(key) as Props;
    let dispose = () => {};
    let live = true;
    void Promise.all([import("./mount"), import("./mockHost")]).then(
      ([{ mountSidebarChats }, { MockSidebarChatsHost }]) => {
        if (!live) return;
        const chats = mountSidebarChats(
          root,
          new MockSidebarChatsHost(block, slice ?? null),
          strings ?? FIXTURE_STRINGS,
        );
        dispose = chats.unmount;
        // Drawn now, not after the mock's stream answers, so the stage's first frame has the rows.
        chats.show(block);
        if (slice) chats.showSlice({ ...slice, revision: block.revision });
        if (hover !== undefined) root.querySelectorAll(".sc-row")[hover]?.classList.add("sc-gallery-hover");
      },
    );
    return () => {
      live = false;
      dispose();
    };
  }, [key]);
  return (
    <div className="sidebar-chats-gallery">
      <div className="sidebar-chats-gallery-strip" ref={host} />
    </div>
  );
}

export default componentEntry<Props>({
  id: "pages.sidebar-chats",
  title: "Sidebar chat history",
  area: "Pages",
  height: 420,
  widths: { narrow: 200, normal: 260, wide: 340 },
  covers: ["page:cmux.sidebar-chats", "pages/sidebar-chats/SidebarChats.tsx"],
  keywords: ["sidebar", "chat history", "earlier", "pinned", "recents", "session tree"],
  load: async () => SidebarChatsGallery,
  styles: async () => {
    await import("../shared/pageBase.css");
    await import("./styles.css");
    await import("./sidebar-chats.gallery.css");
  },
  variants: {
    "few-rows": {
      note: "Earlier with three chats and Show More (chosen, ships: the AppKit block's look).",
      props: { block: fixtureBlock() },
    },
    pinned: {
      note: "Pinned: titles in primary ink, a header that does not fold, no Show More.",
      props: { block: fixtureBlock({ part: "pinned", rows: fixtureRows(2), tail: null }) },
    },
    "many-rows": {
      note: "A second page of Earlier (20 rows of the 20-row page size, then Show More); every fifth harness is unknown.",
      props: { block: fixtureBlock({ rows: fixtureRows(20) }) },
    },
    windowed: {
      note: "1,000 chats with the host's slice (the top 300 px in sight): only the rows in it and one slice height past it mount; spacers keep the block's full height.",
      props: { block: fixtureBlock({ rows: fixtureRows(1000) }), slice: { top: 0, height: 300 } },
    },
    hover: {
      note: "The pointer over the second row: the sidebar's hover fill (there is no selected state; a click opens the chat).",
      props: { block: fixtureBlock(), hover: 1 },
    },
    "long-title": {
      note: "A title longer than the row: it ends in an ellipsis before the age, which keeps its place.",
      props: {
        block: fixtureBlock({
          rows: [
            {
              id: "long",
              title: "Investigate why the sidebar's chat history jumps after a relaunch when the session tree is on",
              meta: "3h",
              harness: "claude-code",
            },
            ...fixtureRows(2, 1),
          ],
        }),
      },
    },
    empty: {
      note: "Empty state: acpmux has not sent Earlier's chats yet, so Earlier keeps its header and a Loading row.",
      props: { block: fixtureBlock({ rows: [], tail: "loading" }) },
    },
    folded: {
      note: "Earlier folded to its header: the chevron points right, no rows.",
      props: { block: fixtureBlock({ folded: true }) },
    },
    "stress-unbroken-title": {
      note: "Stress: a title with no spaces (a path) and a long one without an age; each ends in an ellipsis, the age keeps its slot.",
      props: {
        block: fixtureBlock({
          rows: [
            { id: "unbroken", title: UNBROKEN, meta: "2d", harness: "codex" },
            { id: "no-age", title: LONG, meta: null, harness: "claude-code" },
            { id: "plain", title: UNBROKEN, meta: "6d", harness: null },
          ],
        }),
      },
    },
    "stress-long-strings": {
      note: "Stress: long localized header, Show More and Loading strings; the header name ends in an ellipsis clear of the chevron.",
      props: {
        block: fixtureBlock({ rows: [{ id: "long", title: LONG, meta: "3h", harness: "claude-code" }] }),
        strings: LONG_STRINGS,
      },
    },
    "stress-long-strings-loading": {
      note: "Stress: the long Loading string under a long header, no rows yet.",
      props: { block: fixtureBlock({ rows: [], tail: "loading" }), strings: LONG_STRINGS },
    },
    "stress-large-text": {
      note: "Stress: larger type in a taller row (a large density); titles stay on one line and nothing clips vertically.",
      props: {
        block: fixtureBlock({
          rows: [{ id: "long", title: LONG, meta: "12m", harness: "codex" }, ...fixtureRows(3, 1)],
          metrics: {
            ...FIXTURE_METRICS,
            header: 34,
            row: 36,
            titleSize: 17,
            metaSize: 14,
            headerSize: 14,
            iconBox: 20,
            glyph: 18,
            textX: 36,
          },
        }),
      },
    },
    "stress-many-long": {
      note: "Stress: 40 rows, every one too long for the strip, with the hover on one; ages stay in one column.",
      props: {
        block: fixtureBlock({
          rows: fixtureRows(40).map((row, index) => ({ ...row, title: index % 2 ? LONG : UNBROKEN })),
        }),
        hover: 3,
      },
    },
    "v2-dense-meta": {
      note: "V2 (not chosen): a tighter row (24) with the age in the title's size; denser but off the workspace rows' grid.",
      props: { block: fixtureBlock({ metrics: { ...FIXTURE_METRICS, row: 24, metaSize: 13 } }) },
    },
    "v3-no-marks": {
      note: "V3 (not chosen): no harness marks, titles at the plain text column; quieter, but which agent ran a chat is lost.",
      props: {
        block: fixtureBlock({ rows: fixtureRows(3).map((row) => ({ ...row, harness: null, markColor: null })) }),
      },
    },
  },
});
