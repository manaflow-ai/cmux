"use client";

/**
 * Slim hairline Chromium toolbar icons matched pixel-for-pixel to cmux NEXT's actual
 * 13-14px toolbar weight, spacing, and hairline vertical separators.
 */
export function NavBackIcon({ size = 14, className }: { size?: number; className?: string }) {
  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.45"
      strokeLinecap="round"
      strokeLinejoin="round"
      className={className}
      aria-hidden="true"
    >
      <path d="M12.6 8H3.4" />
      <path d="M7.3 4.1 3.4 8l3.9 3.9" />
    </svg>
  );
}

export function NavForwardIcon({ size = 14, className }: { size?: number; className?: string }) {
  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.45"
      strokeLinecap="round"
      strokeLinejoin="round"
      className={className}
      aria-hidden="true"
    >
      <path d="M3.4 8h9.2" />
      <path d="M8.7 4.1 12.6 8l-3.9 3.9" />
    </svg>
  );
}

export function NavReloadIcon({ size = 13.5, className }: { size?: number; className?: string }) {
  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.45"
      strokeLinecap="round"
      strokeLinejoin="round"
      className={className}
      aria-hidden="true"
    >
      <path d="M12.7 8a4.7 4.7 0 1 1-1.25-3.2L12.7 6" />
      <path d="M12.7 2.8V6H9.5" />
    </svg>
  );
}

export function OmniboxTuneIcon({ size = 14, className }: { size?: number; className?: string }) {
  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.35"
      strokeLinecap="round"
      className={className}
      aria-hidden="true"
    >
      <circle cx="5.4" cy="5.5" r="1.55" />
      <path d="M7.2 5.5h5.6" />
      <path d="M3.2 5.5h.5" />
      <path d="M3.2 10.5h5.6" />
      <circle cx="10.6" cy="10.5" r="1.55" />
      <path d="M12.3 10.5h.5" />
    </svg>
  );
}

export function OmniboxSearchIcon({ size = 13.5, className }: { size?: number; className?: string }) {
  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.45"
      strokeLinecap="round"
      className={className}
      aria-hidden="true"
    >
      <circle cx="7.1" cy="7.1" r="4.4" />
      <path d="m13 13-2.75-2.75" />
    </svg>
  );
}

export function OmniboxCuIcon({ size = 14, className }: { size?: number; className?: string }) {
  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.25"
      strokeLinecap="round"
      strokeLinejoin="round"
      className={className}
      aria-hidden="true"
    >
      <path d="M7 7.1 13.1 9.6l-2.4.85-.85 2.4L7 7.1Z" />
      <path d="M5.5 2.8v1.5" />
      <path d="M2.8 5.5h1.5" />
      <path d="m3.5 3.5 1.1 1.1" />
    </svg>
  );
}

export function OmniboxStarIcon({ size = 14, className }: { size?: number; className?: string }) {
  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.35"
      strokeLinejoin="round"
      className={className}
      aria-hidden="true"
    >
      <path d="M8 2.3 9.72 5.8l3.86.56-2.79 2.72.66 3.84L8 11.1l-3.45 1.82.66-3.84L2.42 6.36l3.86-.56L8 2.3Z" />
    </svg>
  );
}

export function ExtensionsPuzzleIcon({ size = 14, className }: { size?: number; className?: string }) {
  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.32"
      strokeLinecap="round"
      strokeLinejoin="round"
      className={className}
      aria-hidden="true"
    >
      <path d="M3.6 5.3h2.45a1.35 1.35 0 1 1 2.7 0H11.2a.8.8 0 0 1 .8.8v2.1a1.35 1.35 0 1 1 0 2.7V13a.8.8 0 0 1-.8.8H3.6a.8.8 0 0 1-.8-.8v-2.1a1.25 1.25 0 0 0 0-2.5V6.1a.8.8 0 0 1 .8-.8Z" />
    </svg>
  );
}

export function MoreVerticalIcon({ size = 14.5, className }: { size?: number; className?: string }) {
  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 16 16"
      fill="currentColor"
      className={className}
      aria-hidden="true"
    >
      <circle cx="8" cy="3.4" r="1.15" />
      <circle cx="8" cy="8" r="1.15" />
      <circle cx="8" cy="12.6" r="1.15" />
    </svg>
  );
}

export function HistoryClockIcon({ size = 13.5, className }: { size?: number; className?: string }) {
  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.35"
      strokeLinecap="round"
      strokeLinejoin="round"
      className={className}
      aria-hidden="true"
    >
      <circle cx="8" cy="8" r="5.5" />
      <path d="M8 5v3.2l2.1 1.3" />
    </svg>
  );
}

export function OmniboxGlobeIcon({ size = 13.5, className }: { size?: number; className?: string }) {
  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.3"
      className={className}
      aria-hidden="true"
    >
      <circle cx="8" cy="8" r="5.5" />
      <path d="M2.6 8h10.8" />
      <ellipse cx="8" cy="8" rx="2.7" ry="5.5" />
    </svg>
  );
}
