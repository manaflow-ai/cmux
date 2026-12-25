// Exact 3-icon subset of cmuxIcons.json used by the unpacked first-window sidebar-chats page.
// Tested verbatim against cmuxIcons.json in test/startup-pages-icons-subset.test.tsx so these
// entries stay in sync while keeping the 442 kB icon pack out of every sidebar chat block.
import type { IconPack } from "../../agent-session/acpmux/icons/types";

type IconEntry = IconPack["icons"][string];

export const SIDEBAR_CHAT_ICONS = {
  account: {
    line: [
      {
        d: "M20.5 12C20.5 16.694 16.694 20.5 12 20.5C7.306 20.5 3.5 16.694 3.5 12C3.5 7.306 7.306 3.5 12 3.5C16.694 3.5 20.5 7.306 20.5 12Z",
        op: "stroke",
        w: 1.5,
      },
      {
        d: "M15 10C15 11.657 13.657 13 12 13C10.343 13 9 11.657 9 10C9 8.343 10.343 7 12 7C13.657 7 15 8.343 15 10Z",
        op: "stroke",
        w: 1.5,
      },
      {
        d: "M6.25 18.4C7.478 16.402 9.655 15.186 12 15.186C14.345 15.186 16.522 16.402 17.75 18.4",
        op: "stroke",
        w: 1.5,
      },
    ],
    solid: [
      {
        d: "M20.5 12C20.5 16.694 16.694 20.5 12 20.5C7.306 20.5 3.5 16.694 3.5 12C3.5 7.306 7.306 3.5 12 3.5C16.694 3.5 20.5 7.306 20.5 12Z",
        op: "fill",
      },
      {
        d: "M20.5 12C20.5 16.694 16.694 20.5 12 20.5C7.306 20.5 3.5 16.694 3.5 12C3.5 7.306 7.306 3.5 12 3.5C16.694 3.5 20.5 7.306 20.5 12Z",
        op: "stroke",
        w: 1.5,
      },
      {
        d: "M15 10C15 11.657 13.657 13 12 13C10.343 13 9 11.657 9 10C9 8.343 10.343 7 12 7C13.657 7 15 8.343 15 10Z",
        op: "clearStroke",
        w: 1.75,
      },
      {
        d: "M6.25 18.4C7.478 16.402 9.655 15.186 12 15.186C14.345 15.186 16.522 16.402 17.75 18.4",
        op: "clearStroke",
        w: 1.75,
      },
    ],
  },
  "disclosure.collapsed": {
    line: [
      {
        d: "M9.5 4.75L16.5 12L9.5 19.25",
        op: "stroke",
        w: 1.5,
      },
    ],
    solid: [
      {
        d: "M9.5 4.75L16.5 12L9.5 19.25",
        op: "stroke",
        w: 2.0,
      },
    ],
  },
  "disclosure.expanded": {
    line: [
      {
        d: "M5.25 8.625L12 15.375L18.75 8.625",
        op: "stroke",
        w: 1.5,
      },
    ],
    solid: [
      {
        d: "M5.25 8.625L12 15.375L18.75 8.625",
        op: "stroke",
        w: 2.0,
      },
    ],
  },
} as const satisfies Record<string, IconEntry>;

export type SidebarChatIconName = keyof typeof SIDEBAR_CHAT_ICONS;
