// l10n-allow-file: gallery fixtures, not shipped UI.
import { componentEntry } from "../../gallery/format";
import { CHAT_ROWS, type CloudStudioGalleryProps } from "./galleryFixture";

export default componentEntry<CloudStudioGalleryProps>({
  id: "pages.cloud-studio",
  title: "Cloud Workspace Chat",
  area: "Pages",
  height: 720,
  widths: { narrow: 420, normal: 900, wide: 1300 },
  covers: [
    "page:cmux.cloud-studio",
    "pages/cloud-studio/CloudStudioPage.tsx#CloudStudioPage",
    "pages/cloud-studio/CloudStudioPage.tsx#CloudStudioScreen",
    "pages/cloud-studio/CloudComposer.tsx#CloudComposer",
    "pages/cloud-studio/CloudControls.tsx#CloudChips",
    "pages/cloud-studio/CloudControls.tsx#CloudPlace",
    "pages/cloud-studio/CloudControls.tsx#CloudPlus",
    "pages/cloud-studio/CloudControls.tsx#CloudSend",
    "pages/cloud-studio/CloudNewChat.tsx#CloudNewChat",
    "pages/cloud-studio/CloudTranscript.tsx#CloudTranscript",
    "pages/cloud-studio/galleryFixture.tsx",
  ],
  load: async () => {
    await (await import("./paneStrings")).ensurePaneStrings();
    return (await import("./galleryFixture")).CloudStudioGallery;
  },
  styles: async () => {
    await import("./sheet");
  },
  variants: {
    "new-chat": {
      note: "The local New Tab's screen, with Cloud and the workspace as its place.",
      props: {},
    },
    chat: {
      note: "The local transcript: tool work folds under the turn, a diff is a diff and Markdown draws.",
      props: { state: { rows: CHAT_ROWS, sent: true } },
    },
    working: {
      note: "A turn running: Stop replaces Send.",
      props: { state: { rows: CHAT_ROWS.slice(0, 3), sent: true, busy: true } },
    },
    question: {
      note: "The agent asks: its choices stand over the composer.",
      props: {
        state: {
          rows: CHAT_ROWS.slice(0, 2),
          sent: true,
          busy: true,
          question: {
            seq: 3,
            at: 0,
            kind: "approval",
            turn: "t1",
            id: "q1",
            label: "Run a command",
            text: "npm install",
            choices: ["Allow", "Deny"],
          },
        },
      },
    },
    "signed-out": {
      note: "Sign in stands over the composer; the draft stays.",
      props: { state: { link: "signin" }, draft: "Fix the parser" },
    },
    offline: {
      note: "Another copy of the app holds Cloud: the reason, and Reconnect.",
      props: {
        state: { link: "missing", notice: "Cloud is already open in another copy of this app." },
      },
    },
  },
});
