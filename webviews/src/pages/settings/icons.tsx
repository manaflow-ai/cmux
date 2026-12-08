// Inline SVG icons for the SF Symbol names the schema uses, plus the page's own glyphs.
// Stroke icons in currentColor, 16 x 16.
import type { ReactNode } from "react";

const paths: Record<string, ReactNode> = {
  // General: crisp 6-tooth rounded cogwheel.
  gearshape: (
    <>
      <path d="M6.66 3.81 6.89 2.21h2.22l.23 1.6 1.62.93 1.5-.6 1.11 1.93-1.27 1v1.86l1.27 1-1.11 1.93-1.5-.6-1.62.93-.23 1.6H6.89l-.23-1.6-1.62-.93-1.5.6-1.11-1.93 1.27-1V7.07l-1.27-1 1.11-1.93 1.5.6 1.62-.93Z" />
      <circle cx="8" cy="8" r="1.95" />
    </>
  ),
  // Appearance: Codex/Aside half-filled contrast circle.
  paintbrush: (
    <>
      <circle cx="8" cy="8" r="5.8" />
      <path d="M8 2.2a5.8 5.8 0 0 1 0 11.6Z" fill="currentColor" stroke="none" />
    </>
  ),
  // Terminal: Aside-style sleek rounded terminal box with >_.
  terminal: (
    <>
      <rect x="2" y="2.8" width="12" height="10.4" rx="2.2" />
      <path d="m4.7 6.3 1.9 1.7-1.9 1.7M8.2 9.8h2.8" />
    </>
  ),
  // Browser: minimalist globe.
  globe: (
    <>
      <circle cx="8" cy="8" r="5.8" />
      <path d="M2.2 8h11.6" />
      <ellipse cx="8" cy="8" rx="2.5" ry="5.8" />
    </>
  ),
  // Settings > Integrations: Codex-style puzzle piece.
  link: (
    <path d="M3.2 5.4h2.2a1.5 1.5 0 1 1 3 0h2.4v2.2a1.5 1.5 0 1 1 0 3v2.2H8.4a1.5 1.5 0 1 0-3 0H3.2v-2.2a1.5 1.5 0 1 0 0-3V5.4Z" />
  ),
  "link.slash": (
    <path d="M9 4.6l1.4-1.4a2.6 2.6 0 0 1 3.7 3.7l-1.4 1.4M7 11.4l-1.4 1.4a2.6 2.6 0 0 1-3.7-3.7l1.4-1.4M5 1.8v1.8M1.8 5h1.8M11 14.2v-1.8M14.2 11h-1.8" />
  ),
  house: <path d="M2.4 7.4 8 2.6l5.6 4.8M3.8 6.2v7.2h3V10h2.4v3.4h3V6.2" />,
  // Settings > Customize: two switches, one on, one off (SF Symbol switch.2).
  "switch.2": (
    <>
      <rect x="1.8" y="2.4" width="12.4" height="4.6" rx="2.3" />
      <circle cx="11.9" cy="4.7" r="1.2" fill="currentColor" />
      <rect x="1.8" y="9" width="12.4" height="4.6" rx="2.3" />
      <circle cx="4.1" cy="11.3" r="1.2" />
    </>
  ),
  // Sidebar: Codex-style clean window with left rail.
  "sidebar.left": (
    <>
      <rect x="2" y="2.8" width="12" height="10.4" rx="2.2" />
      <path d="M5.8 2.8v10.4" />
    </>
  ),
  // Tabs and Panes: clean split panes frame.
  "rectangle.split.2x1": (
    <>
      <rect x="2" y="2.8" width="12" height="10.4" rx="2.2" />
      <path d="M8 2.8v10.4" />
    </>
  ),
  "plus.square": (
    <>
      <rect x="2.2" y="2.2" width="11.6" height="11.6" rx="2.4" />
      <path d="M8 5.4v5.2M5.4 8h5.2" />
    </>
  ),
  // Chat: Codex-style minimal speech bubble.
  "bubble.left": (
    <path d="M3.6 3.2h8.8a1.6 1.6 0 0 1 1.6 1.6v5.1a1.6 1.6 0 0 1-1.6 1.6H6.1l-3.1 2.1v-2.1A1.6 1.6 0 0 1 2 9.9V4.8a1.6 1.6 0 0 1 1.6-1.6Z" />
  ),
  // Keyboard: Codex-style sleek rounded keyboard.
  keyboard: (
    <>
      <rect x="1.8" y="3.8" width="12.4" height="8.4" rx="1.8" />
      <path d="M4.4 6.6h.01M6.8 6.6h.01M9.2 6.6h.01M11.6 6.6h.01M5 9.6h6" />
    </>
  ),
  // Notifications: Codex-style smooth minimalist bell.
  bell: <path d="M4.2 10.5V7.1a3.8 3.8 0 0 1 7.6 0v3.4l1.1 1.2H3.1l1.1-1.2ZM6.6 13.5a1.5 1.5 0 0 0 2.8 0" />,
  // Accounts: Codex/Linear clean user silhouette.
  "person.crop.circle": (
    <>
      <circle cx="8" cy="5.2" r="2.5" />
      <path d="M3.1 13.4c.7-2.4 2.5-3.7 4.9-3.7s4.2 1.3 4.9 3.7" />
    </>
  ),
  // Browser Profiles: clean two-person silhouette matching the 16x16 stroke style.
  "person.2": (
    <>
      <circle cx="6.2" cy="5.4" r="2.2" />
      <path d="M2.2 13.2c.6-2.1 2-3.2 4-3.2s3.4 1.1 4 3.2" />
      <circle cx="11.1" cy="6" r="1.7" />
      <path d="M10.4 10.2c1.6.2 2.8 1.2 3.4 3" />
    </>
  ),
  // Keys / Developer API: Codex-style diagonal key.
  key: (
    <>
      <circle cx="10.3" cy="5.7" r="2.5" />
      <path d="m8.5 7.5-5.3 5.3M5.3 10.7l1.5 1.5M3.9 12.1l1.2 1.2" />
    </>
  ),
  "square.stack": (
    <>
      <rect x="3.2" y="5" width="9.6" height="8.6" rx="1.6" />
      <path d="M4.8 3.2h6.4M6.2 1.6h3.6" />
    </>
  ),
  // MCP Servers: Codex-style minimalist two-prong plug.
  "server.rack": <path d="M6.1 2.2v2.4M9.9 2.2v2.4M4.3 4.6h7.4v2.6a3.7 3.7 0 0 1-7.4 0V4.6ZM8 10.9v3" />,
  // Code Editor: Linear-style razor-sharp </> brackets.
  "chevron.left.forwardslash.chevron.right": <path d="M5.1 4.8 2 8l3.1 3.2M10.9 4.8 14 8l-3.1 3.2M9.2 3.1 6.8 12.9" />,
  curlybraces: (
    <path d="M5.6 2.2c-1.6 0-2 .7-2 2v1.4c0 1-.5 1.9-1.6 2.4 1.1.5 1.6 1.4 1.6 2.4v1.4c0 1.3.4 2 2 2M10.4 2.2c1.6 0 2 .7 2 2v1.4c0 1 .5 1.9 1.6 2.4-1.1.5-1.6 1.4-1.6 2.4v1.4c0 1.3-.4 2-2 2" />
  ),
  paintpalette: (
    <>
      <path d="M8 1.8a6.2 6.2 0 1 0 0 12.4c.9 0 1.4-.6 1.4-1.3 0-.8-.6-1.1-.6-1.8 0-.7.5-1.2 1.2-1.2h1.5a2.7 2.7 0 0 0 2.7-2.7C14.2 4.3 11.4 1.8 8 1.8Z" />
      <path d="M4.6 7.4h.01M6.2 4.6h.01M9.6 4.4h.01M11.6 6.8h.01" />
    </>
  ),
  photo: (
    <>
      <rect x="1.8" y="2.8" width="12.4" height="10.4" rx="2" />
      <path d="m2.1 11.5 3.8-3.9 2.4 2.3 2-2 3.6 3.6" />
      <circle cx="10.4" cy="5.8" r=".8" />
    </>
  ),
  textformat: <path d="m2.5 12 3.4-8 3.4 8M3.6 9.4h4.6m1.6 2.6 2-4.6 2 4.6m-3.4-1.5h2.8" />,
  "speaker.wave.2": <path d="M2 6h2.6L8 3.3v9.4L4.6 10H2ZM10 5.5a3.5 3.5 0 0 1 0 5m1.7-6.8a6 6 0 0 1 0 8.6" />,
  // Agents: Codex/Aside crisp single 4-point geometric star.
  sparkles: <path d="M8 2c.55 3.1 2.9 5.45 6 6-3.1.55-5.45 2.9-6 6-.55-3.1-2.9-5.45-6-6 3.1-.55 5.45-2.9 6-6Z" />,
  "cursorarrow.click.2": (
    <>
      <path d="M6.6 6.6v7.2l1.9-1.8 1.3 2.9 1.4-.6-1.3-2.9h2.6L6.6 6.6Z" />
      <path d="M6.6 1.6v2M2.6 6.6h2M3.8 3.8l1.4 1.4M9.4 3.8 8 5.2" />
    </>
  ),
  // Ask cmux: a wand with two stars (SF Symbol wand.and.stars).
  "wand.and.stars": (
    <path d="M2.4 13.6 10 6M8.8 4.8l2.4 2.4M5.4 2.2l.5 1.4 1.4.5-1.4.5-.5 1.4-.5-1.4L3.5 4.1l1.4-.5.5-1.4ZM12.4 9.4l.5 1.3 1.3.5-1.3.5-.5 1.3-.5-1.3-1.3-.5 1.3-.5.5-1.3ZM12 1.8l.35 1 1 .35-1 .35-.35 1-.35-1-1-.35 1-.35.35-1Z" />
  ),
  crown: <path d="M2.6 11.4 2 4.6l3.4 2.6L8 2.8l2.6 4.4L14 4.6l-.6 6.8H2.6ZM2.8 13.6h10.4" />,
  // Privacy and Security: Codex-style sleek minimalist shield.
  "hand.raised": <path d="M8 2 3.1 3.9v3.8c0 3 2.1 5.2 4.9 6.3 2.8-1.1 4.9-3.3 4.9-6.3V3.9L8 2Z" />,
  // Devices: Codex/Aside laptop + phone pair.
  laptopcomputer: (
    <>
      <path d="M2.6 10.6V4.6a1.2 1.2 0 0 1 1.2-1.2h6.8a1.2 1.2 0 0 1 1.2 1.2v1.2M1.6 11.8h6.8" />
      <rect x="10.2" y="6.2" width="4" height="6.6" rx="1" />
    </>
  ),
  hammer: (
    <path d="M9.6 2.2 13.8 6.4l-1.6 1.6-1-1-6.6 6.6a1.2 1.2 0 0 1-1.7 0l-.5-.5a1.2 1.2 0 0 1 0-1.7L9 4.8l-1-1 1.6-1.6Z" />
  ),
  flask: <path d="M6.2 1.8h3.6M6.8 1.8v4.4L2.9 12.6a1 1 0 0 0 .9 1.6h8.4a1 1 0 0 0 .9-1.6L9.2 6.2V1.8M4.6 9.8h6.8" />,
  filter: <path d="M2.4 3.4h11.2L9.4 8.4v4.4l-2.8-1.4v-3L2.4 3.4Z" />,
  layers: <path d="M8 2.4 14 5.6 8 8.8 2 5.6 8 2.4ZM2 8.4l6 3.2 6-3.2M2 11l6 3.2 6-3.2" />,
  check: <path d="m3.6 8.4 2.8 2.8 6-6.4" />,
  star: <path d="m8 1.9 1.85 3.85 4.2.55-3.08 2.92.78 4.17L8 11.37l-3.75 2.02.78-4.17L1.95 6.3l4.2-.55L8 1.9Z" />,
  lock: (
    <>
      <rect x="3.2" y="7" width="9.6" height="6.8" rx="1.4" />
      <path d="M5.4 7V5a2.6 2.6 0 0 1 5.2 0v2" />
    </>
  ),
  warning: <path d="M8 2.2 14.2 13H1.8L8 2.2ZM8 6.4v3.2M8 11.4h.01" />,
  update: <path d="M8 11.2V4.8M5.4 7.4 8 4.8l2.6 2.6M8 14.2A6.2 6.2 0 1 0 8 1.8a6.2 6.2 0 0 0 0 12.4Z" />,
  reset: <path d="M3.2 6.2A5 5 0 1 1 3 9.4M3 2.8v3.6h3.6" />,
  play: <path d="M5 3.2v9.6L12.6 8 5 3.2Z" />,
  undo: <path d="M5.8 3.6 2.6 6.8l3.2 3.2M2.8 6.8h6.8a3.4 3.4 0 0 1 0 6.8H7.6" />,
  redo: <path d="m10.2 3.6 3.2 3.2-3.2 3.2M13.2 6.8H6.4a3.4 3.4 0 0 0 0 6.8h2" />,
  search: (
    <>
      <circle cx="7" cy="7" r="4.4" />
      <path d="m10.3 10.3 3.6 3.6" />
    </>
  ),
  // The app areas What's New and the Updated popover group changes under (changelog/SheetPage.tsx
  // AREA_SYMBOLS; Leo 2026-11-14 on the popover's blobby cloud and its blank Other: "theese are kinda
  // poor looking icons and stuff").
  // Cloud: Codex-style smooth minimalist cloud.
  folder: (
    <path d="M2.2 4.6a1.2 1.2 0 0 1 1.2-1.2h3l1.4 1.6h4.8a1.2 1.2 0 0 1 1.2 1.2v6a1.2 1.2 0 0 1-1.2 1.2H3.4a1.2 1.2 0 0 1-1.2-1.2Z" />
  ),
  cloud: <path d="M4.8 12.2h6.8a2.5 2.5 0 0 0 .35-4.97 3.7 3.7 0 0 0-7.15-.78 2.95 2.95 0 0 0 0 5.75Z" />,
  command: (
    <path d="M6 6H4.5A1.5 1.5 0 1 1 6 4.5V6Zm4 0V4.5A1.5 1.5 0 1 1 11.5 6H10Zm0 4h1.5a1.5 1.5 0 1 1-1.5 1.5V10Zm-4 0v1.5A1.5 1.5 0 1 1 4.5 10H6ZM6 6h4v4H6Z" />
  ),
  macwindow: (
    <>
      <rect x="1.8" y="2.8" width="12.4" height="10.4" rx="2" />
      <path d="M1.8 5.8h12.4M3.9 4.3h.01M5.5 4.3h.01" />
    </>
  ),
  "rectangle.tabs": (
    <>
      <rect x="1.8" y="2.8" width="12.4" height="10.4" rx="2" />
      <path d="M1.8 6.2h12.4M6 2.8v3.4M10.2 2.8v3.4" />
    </>
  ),
  "ellipsis.circle": (
    <>
      <circle cx="8" cy="8" r="6.2" />
      <circle cx="5.2" cy="8" r=".85" fill="currentColor" stroke="none" />
      <circle cx="8" cy="8" r=".85" fill="currentColor" stroke="none" />
      <circle cx="10.8" cy="8" r=".85" fill="currentColor" stroke="none" />
    </>
  ),
  // Updates: sleek circular release/update arrow.
  "icloud.and.arrow.down": (
    <>
      <circle cx="8" cy="8" r="5.8" />
      <path d="M8 10.7V5.3M5.7 7.5 8 5.2l2.3 2.3" />
    </>
  ),
  // Settings > Import: Codex-style tray with downward arrow.
  "square.and.arrow.down": (
    <>
      <path d="M3 9.2v2.4a1.6 1.6 0 0 0 1.6 1.6h6.8a1.6 1.6 0 0 0 1.6-1.6V9.2" />
      <path d="M8 2.6v6.8M5.6 7.1 8 9.5l2.4-2.4" />
    </>
  ),
  // Settings > Mobile: sleek minimalist smartphone.
  iphone: (
    <>
      <rect x="4.5" y="1.9" width="7" height="12.2" rx="1.7" />
      <path d="M6.9 11.9h2.2" />
    </>
  ),
  // Settings > Devices: crisp 1.4px outline hardware glyphs matching the rest of Settings.
  ipad: (
    <>
      <rect x="3" y="2.2" width="10" height="11.6" rx="1.8" />
      <path d="M6.8 11.6h2.4" />
    </>
  ),
  macbook: (
    <>
      <rect x="2.6" y="3.2" width="10.8" height="7.6" rx="1.4" />
      <path d="M1.4 12.4h13.2" />
    </>
  ),
  "mac-mini": (
    <>
      <rect x="2" y="5.4" width="12" height="5.2" rx="1.8" />
      <path d="M4.6 8h1.4M10.3 8h.01M11.8 8h.01" />
    </>
  ),
  display: (
    <>
      <rect x="2.2" y="2.8" width="11.6" height="8.2" rx="1.6" />
      <path d="M5.6 13.4h4.8M8 11v2.4" />
    </>
  ),
  chevron: <path d="m4.5 6.2 3.5 3.6 3.5-3.6" />,
  // A pop-up button's caret: a small down chevron, centered on the box (Settings menus, Lucas 2026-11-12).
  "chevron.backward": <path d="m9.5 4-4 4 4 4" />,
  "chevron.forward": <path d="m6.5 4 4 4-4 4" />,
  "chevron.popup": <path d="m4.75 6.4 3.25 3.25 3.25-3.25" />,
  pawprint: (
    <>
      <path d="M8 8.6c-2 0-3.4 1.7-3.4 3.2 0 1 .8 1.6 1.7 1.6.7 0 1.1-.4 1.7-.4s1 .4 1.7.4c.9 0 1.7-.6 1.7-1.6 0-1.5-1.4-3.2-3.4-3.2Z" />
      <circle cx="3.9" cy="6.9" r="1.1" />
      <circle cx="6.4" cy="4.3" r="1.1" />
      <circle cx="9.6" cy="4.3" r="1.1" />
      <circle cx="12.1" cy="6.9" r="1.1" />
    </>
  ),
  "square.and.pencil": (
    <>
      <path d="M7.2 3.5H4.3a1 1 0 0 0-1 1v7.2a1 1 0 0 0 1 1h7.2a1 1 0 0 0 1-1V8.8" />
      <path d="m11.3 2.7 2 2-5.6 5.6-2.4.4.4-2.4Z" />
    </>
  ),
  checkmark: <path d="m3.5 8 3 3 6-6" />,
  minus: <path d="M4 8h8" />,
  "arrow.up.right": <path d="M5 11l6-6M5 5h6v6" />,
  xmark: <path d="m4.5 4.5 7 7M11.5 4.5l-7 7" />,
  "contextualmenu.and.cursorarrow": (
    <>
      <rect x="1.6" y="1.8" width="9.4" height="8.6" rx="1.6" />
      <path d="M3.8 4.6h5M3.8 7.6h3.4M10 9.4l4.2 1.6-1.8.7-.7 1.8L10 9.4Z" />
    </>
  ),
  "puzzlepiece.extension": (
    <path d="M3 5h2.4a1.6 1.6 0 1 1 3.2 0H11v2.4a1.6 1.6 0 1 1 0 3.2V13H8.6a1.6 1.6 0 1 0-3.2 0H3v-2.4a1.6 1.6 0 1 0 0-3.2Z" />
  ),
  "arrow.turn.down.right": <path d="M3.5 3v4.6a2.4 2.4 0 0 0 2.4 2.4h7M10 7l3 3-3 3" />,
  grip: <path d="M6 4h.01M10 4h.01M6 8h.01M10 8h.01M6 12h.01M10 12h.01" />,
  "eye.slash": (
    <path d="M2.6 2.6l10.8 10.8M6.4 4.1A6.4 6.4 0 0 1 8 3.9c3.3 0 5.6 3.1 6 4.1-.2.5-.8 1.5-1.8 2.4M4 5.3C2.9 6.2 2.2 7.4 2 8c.4 1 2.7 4.1 6 4.1 1 0 1.9-.3 2.7-.7M6.7 6.8a1.8 1.8 0 0 0 2.5 2.5" />
  ),
  eye: (
    <>
      <path d="M2 8c.4-1 2.7-4.1 6-4.1S13.6 7 14 8c-.4 1-2.7 4.1-6 4.1S2.4 9 2 8Z" />
      <circle cx="8" cy="8" r="1.8" />
    </>
  ),
  "arrow.up.to.line": <path d="M3.4 2.6h9.2M8 13.4V5.4M4.8 8.4 8 5.2l3.2 3.2" />,
  // Settings > Models: Codex-style sleek rounded microchip.
  cpu: (
    <>
      <rect x="4.3" y="4.3" width="7.4" height="7.4" rx="1.6" />
      <rect x="6.7" y="6.7" width="2.6" height="2.6" rx=".5" />
      <path d="M6.4 2.1v2.2M9.6 2.1v2.2M6.4 11.7v2.2M9.6 11.7v2.2M2.1 6.4h2.2M2.1 9.6h2.2M11.7 6.4h2.2M11.7 9.6h2.2" />
    </>
  ),
  // Settings > Automations: Aside-style sleek repeat/routine arrows.
  bolt: <path d="M3 6.2h9.4l-2-2M13 9.8H3.6l2 2" />,
  // The overflow menu of a row (Settings > Models connections).
  ellipsis: <path d="M3.6 8h.01M8 8h.01M12.4 8h.01" />,
  plus: <path d="M8 3v10M3 8h10" />,
  "arrow.down.to.more": <path d="M8 2.6v7.6M4.8 7.2 8 10.4l3.2-3.2M4 13.4h.01M8 13.4h.01M12 13.4h.01" />,
};

export function Icon({ name, className }: { name: string; className?: string }) {
  return (
    <svg
      className={className ? `icon ${className}` : "icon"}
      viewBox="0 0 16 16"
      width="16"
      height="16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.4"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      {paths[name] ?? paths.gearshape}
    </svg>
  );
}

export function hasIcon(name: string): boolean {
  return name in paths;
}
