// l10n-allow-file: gallery fixtures (build rows and change titles stand in for the host's), not shipped UI.
// Going back to an earlier build from the Updated card's changes (GoBack.tsx). Leo 2026-11-11:
// reverting the app to the previous nightly was slow, sometimes did not work, and needed a better
// UI. One entry names the build ("Go Back to nightly 4288034 from Nov 10"); "Other builds" opens
// the last few, each with its date and first change. `none` ships since 2026-11-23; the looks below are kept for reference.
import { useEffect, useState } from "react";
import { componentEntry } from "../../gallery/format";
import { installScrollers, SCROLLER_FADE_ATTRIBUTE } from "../../scrollers";
import { createStrings } from "../shared/i18n";
import type { GoBackLook } from "./GoBack";
import table from "./generated/strings.json";
import type { RecentBuildRow, UpdateHighlights } from "./updateHighlights";
import { UpdatedNotes } from "./UpdatedNotes";

const data: UpdateHighlights = {
  version: "1.0.0-nightly.4291415492601",
  build: "4291415492601",
  fromVersion: "1.0.0-nightly.4288034619601",
  fromBuild: "4288034619601",
  date: "2026-11-11",
  builtAt: "2026-11-11T00:12:40Z",
  head: "23c9f5a8c51b7d2f0e9a4d6b1c3e5f7a9b0d2e4f",
  source: "whatsNew",
  language: "en",
  items: [
    {
      id: "restart",
      title: "Restart to Update opens the new build in about a second",
      summary: "The update opens with your sessions and workspace ready.",
      category: "improved",
    },
    { id: "composer", title: "The composer keeps its height while a reply streams", summary: null, category: "fixed" },
    { id: "cloud", title: "Cloud chats retry a relay that never opened", summary: null, category: "fixed" },
  ],
  moreCount: 0,
  changelog: { from: "1.0.0-nightly.4288034619601", to: "1.0.0-nightly.4291415492601" },
  goBack: {
    build: "4288034619601",
    label: "nightly 4288034 from Nov 10",
    kept: true,
    title: "Go Back to nightly 4288034 from Nov 10",
  },
};

const extraChanges: UpdateHighlights["items"] = [
  { id: "tabs", title: "Pinned tabs stay visible in narrow windows", summary: null, category: "improved" },
  { id: "search", title: "Search keeps the selected result in view", summary: null, category: "fixed" },
  { id: "files", title: "Folders open from the Files page", summary: null, category: "fixed" },
  { id: "keyboard", title: "Keyboard focus returns to the previous tab", summary: null, category: "fixed" },
  { id: "notes", title: "Release notes remember where you left off", summary: null, category: "fixed" },
];

const builds: RecentBuildRow[] = [
  {
    build: "4291415492601",
    version: "1.0.0-nightly.4291415492601",
    date: "2026-11-11",
    installed: true,
    kept: false,
    switchable: false,
    pulled: false,
    titles: ["Restart to Update opens the new build in about a second"],
  },
  {
    build: "4288034619601",
    version: "1.0.0-nightly.4288034619601",
    date: "2026-11-10",
    installed: false,
    kept: true,
    switchable: true,
    pulled: false,
    titles: ["Sidebar rows keep their place while a chat streams"],
  },
  {
    build: "4285120073301",
    version: "1.0.0-nightly.4285120073301",
    date: "2026-11-10",
    installed: false,
    kept: false,
    switchable: false,
    pulled: true,
    titles: ["Agent pane footer without the slow indicator"],
  },
  {
    build: "4279903318201",
    version: "1.0.0-nightly.4279903318201",
    date: "2026-11-09",
    installed: false,
    kept: false,
    switchable: true,
    pulled: false,
    titles: ["Selected tabs join the content surface"],
  },
];

const manyBuilds: RecentBuildRow[] = [
  ...builds,
  {
    build: "4274811904401",
    version: "1.0.0-nightly.4274811904401",
    date: "2026-11-08",
    installed: false,
    kept: false,
    switchable: true,
    pulled: false,
    titles: ["Tighten startup listener sizing and workspace wrapper admission"],
  },
  {
    build: "4269304112201",
    version: "1.0.0-nightly.4269304112201",
    date: "2026-11-07",
    installed: false,
    kept: false,
    switchable: true,
    pulled: false,
    titles: ["Use sparse checkout pattern for fast worktree clones"],
  },
];

type State = { kind: "idle" } | { kind: "going"; build?: string } | { kind: "failed"; message: string };

type Props = {
  look: GoBackLook;
  open?: boolean;
  state?: State;
  /** No kept build: the entry is gone and only the list offers a way back (a download). */
  nothingKept?: boolean;
  theme?: "dark" | "light";
  compact?: boolean;
  many?: boolean;
};

function GoBackGallery({
  look,
  open,
  state,
  nothingKept = false,
  theme = "dark",
  compact = false,
  many = false,
}: Props) {
  const [strings] = useState(() => createStrings(table));
  const noop = () => undefined;
  const rows = many ? manyBuilds : builds;
  useEffect(() => {
    const root = document.documentElement;
    const hadFade = root.hasAttribute(SCROLLER_FADE_ATTRIBUTE);
    root.setAttribute(SCROLLER_FADE_ATTRIBUTE, "");
    installScrollers(document);
    return () => {
      if (!hadFade) root.removeAttribute(SCROLLER_FADE_ATTRIBUTE);
    };
  }, []);
  const width = compact ? 288 : 340;
  return (
    <div className="wn-gallery-stage" style={{ colorScheme: theme, width: width + 20, padding: "var(--ds-space-2)" }}>
      <div
        style={{
          // The hover card window beside the sidebar, 340 wide, as UpdatedNotes stands in it.
          width,
          display: "flex",
          flexDirection: "column",
          maxHeight: compact ? 320 : 460,
          borderRadius: "var(--ds-radius-control)",
          background: "var(--page-elevated)",
          boxShadow: "0 0 0 1px var(--page-separator)",
          overflow: "hidden",
        }}
      >
        <UpdatedNotes
          data={{
            ...data,
            goBack: nothingKept ? null : data.goBack,
            items: compact ? [...data.items, ...extraChanges] : data.items,
          }}
          strings={strings}
          actions={{
            openChangelog: noop,
            dismiss: noop,
            goBack: async () => null,
            builds: async () => rows,
          }}
          look="release"
          goBackLook={look}
          goBackFixture={{ builds: rows, open, state }}
        />
      </div>
    </div>
  );
}

export default componentEntry<Props>({
  id: "pages.changelog.go-back",
  title: "Go back to an earlier build",
  area: "Pages",
  covers: ["pages/changelog/GoBack.tsx#GoBack", "pages/changelog/GoBack.tsx#GoBackHeaderLink"],
  load: async () => GoBackGallery,
  styles: async () => {
    await import("../shared/pageBase.css");
    await import("./styles.css");
    await import("./updateSurfaces.css");
  },
  variants: {
    shipped: {
      note: 'Shipped (Lawrence 2026-11-23: "go back and other builds button is unnecessary"): the Updated card has no way back; Settings > Channels keeps it.',
      props: { look: "none" },
    },
    footer: {
      note: 'Was shipped until 2026-11-23 (Leo 2026-11-11: "reverting the app to previous nightly is really slow/doesn\'t work very well sometimes?/needs less [bad] ui"): one entry at the foot of the Updated card\'s changes names the build and its day, "Go Back to nightly 4288034 from Nov 10", with "Other builds" beside it. Chosen over the header link because it says where it goes before the click, and over the open list because the list is rarely needed and would push the changes up. The click quits with every session and opens the kept build; the sidebar\'s card names each step.',
      props: { look: "footer" },
      play: async (ctx) => {
        await ctx.waitFor(
          () => ctx.document.querySelector(".wn-goback-entry")?.textContent?.includes("Nov 10") === true,
        );
      },
    },
    "footer-open": {
      note: "The shipped look with Other builds open: the last builds, newest first, each with its day and first change. Running marks the build in use; Pulled marks one taken off the feed (no Go back); a build not kept downloads first.",
      props: { look: "footer", open: true },
      play: async (ctx) => {
        await ctx.waitFor(() => ctx.document.querySelectorAll(".wn-goback-build").length === builds.length);
      },
    },
    "footer-open-scrolling": {
      note: "Six builds overflowing the list: the reserved composer scrollbar lane stays clear of the clickable rows and their Go back pills.",
      props: { look: "footer", open: true, many: true },
      play: async (ctx) => {
        await ctx.waitFor(() => {
          const list = ctx.document.querySelector<HTMLElement>(".wn-goback-builds");
          return list != null && list.scrollHeight > list.clientHeight;
        });
      },
    },
    "footer-light": {
      note: "The shipped look in the light theme, list open.",
      props: { look: "footer", open: true, theme: "light" },
    },
    "footer-capped": {
      note: "A narrow, short popover with enough changes to scroll while Other builds and Go Back stay visible.",
      props: { look: "footer", compact: true },
      play: async (ctx) => {
        await ctx.waitFor(() => {
          const notes = ctx.document.querySelector(".wn-notes-scroll");
          const footer = ctx.document.querySelector(".wn-goback");
          return (
            notes != null &&
            footer != null &&
            notes.scrollHeight > notes.clientHeight &&
            notes.getBoundingClientRect().bottom <= footer.getBoundingClientRect().top
          );
        });
      },
    },
    "footer-failed": {
      note: "It did not run: the reason, in place, with what to do (here the kept copy failed its signature check, so the card offers the download).",
      props: {
        look: "footer",
        state: {
          kind: "failed",
          message:
            "The kept copy of nightly 4288034 no longer passes its signature check. Pick it under Other builds to download it again.",
        },
      },
    },
    "footer-nothing-kept": {
      note: "Nothing kept (an update from before keeping): no entry, Other builds offers the builds the feed still has; going to one downloads and checks it first.",
      props: { look: "footer", open: true, nothingKept: true },
    },
    header: {
      note: "Variant: a quiet \"Go Back\" link on the title's line beside What's New. Compact, but it does not say where it goes until hovered, and there is no room for the list.",
      props: { look: "header" },
    },
    list: {
      note: "Variant: the builds always open, the previous one marked. Every way back at a glance, but the list takes the card's height from the changes it exists to show.",
      props: { look: "list" },
    },
  },
});
