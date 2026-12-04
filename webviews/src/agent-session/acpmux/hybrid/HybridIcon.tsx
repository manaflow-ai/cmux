// Hybrid's icon in the Where menu and on its face (hybrid/chatStartMode.ts): Cloud's cloud with an up-and-down arrow
// inside, a chat on this Mac that can go up to Cloud and come back. Drawn as the other location icons (14 px, 1.25 stroke).
export function HybridIcon() {
  return (
    <svg
      className="acpmux-icon acpmux-location-icon acpmux-env-icon ui-ghost-icon acpmux-hybrid-icon"
      width={14}
      height={14}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth={1.25}
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      focusable="false"
    >
      <path d="M4.6 12.5h7a2.6 2.6 0 0 0 .4-5.17A3.6 3.6 0 0 0 5.1 6.2 3.15 3.15 0 0 0 4.6 12.5Z" />
      <path d="M6.9 8.2v2.6M5.9 9.2l1-1 1 1M9.1 10.8V8.2M8.1 9.8l1 1 1-1" />
    </svg>
  );
}
