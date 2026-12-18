// Self-contained 16x16 inline SVG language glyphs for file path chips (no external icon font).
// Colors come from CSS custom properties (`currentColor` and `--cv-lang-color-2`) so brand-color,
// muted-tint, and monochrome variants share one vector set.
import { CodeBrackets, FileDoc } from "../conversation/icons";
import type { FileLang } from "./fileKindIconModel";

export function FileLangGlyph({ lang, size = 14, className }: { lang: FileLang; size?: number; className?: string }) {
  if (lang === "code") return <CodeBrackets size={size} className={className} />;
  if (lang === "doc") return <FileDoc size={size} className={className} />;

  const common = {
    width: size,
    height: size,
    viewBox: "0 0 16 16",
    className,
    "aria-hidden": true as const,
  };

  switch (lang) {
    case "rust":
      // Crisp 10-tooth Rust gear ring with centered geometric R (evenodd counter).
      return (
        <svg {...common} fill="currentColor">
          <path
            fillRule="evenodd"
            clipRule="evenodd"
            d="M7.11 2.12 L7.35 0.68 L8.65 0.68 L8.89 2.12 L10.73 2.72 L11.78 1.70 L12.83 2.46 L12.18 3.77 L13.32 5.33 L14.76 5.12 L15.16 6.35 L13.87 7.03 L13.87 8.97 L15.16 9.65 L14.76 10.88 L13.32 10.67 L12.18 12.23 L12.83 13.54 L11.78 14.30 L10.73 13.28 L8.89 13.88 L8.65 15.32 L7.35 15.32 L7.11 13.88 L5.27 13.28 L4.22 14.30 L3.17 13.54 L3.82 12.23 L2.68 10.67 L1.24 10.88 L0.84 9.65 L2.13 8.97 L2.13 7.03 L0.84 6.35 L1.24 5.12 L2.68 5.33 L3.82 3.77 L3.17 2.46 L4.22 1.70 L5.27 2.72 Z M12.55 8.00 A4.55 4.55 0 1 0 3.45 8.00 A4.55 4.55 0 1 0 12.55 8.00 Z"
          />
          <path
            fillRule="evenodd"
            clipRule="evenodd"
            d="M5.75 5.15 H8.45 C9.65 5.15 10.35 5.82 10.35 6.88 C10.35 7.66 9.90 8.22 9.18 8.46 L10.50 10.95 H8.95 L7.78 8.68 H7.08 V10.95 H5.75 Z M7.08 6.28 V7.58 H8.28 C8.78 7.58 9.05 7.32 9.05 6.93 C9.05 6.53 8.78 6.28 8.28 6.28 Z"
          />
        </svg>
      );

    case "swift":
      // Soaring Swift bird silhouette.
      return (
        <svg {...common} fill="currentColor">
          <path d="M13.55 11.1c.7-1.22.88-2.75.34-4.32-.46-1.3-1.34-2.52-2.48-3.56.88 1.76.74 3.8-.42 5.28-1.5-1.05-3.22-2.4-4.64-3.88 1.02 1.62 2.1 3.02 3.26 4.12-1.82-.66-3.8-1.78-5.58-3.26 1.42 1.92 3.2 3.64 5.12 4.66-1.9.6-4.12.44-6.1-.58-.42-.22-.8-.46-1.16-.75 1.34 2.1 3.68 3.52 6.38 3.52 1.58 0 2.98-.4 4.12-1.08.76-.45 1.5-.28 1.96.36.12-.62-.12-1.55-.8-2.41Z" />
        </svg>
      );

    case "typescript":
      // Rounded TS badge with crisp geometric evenodd cutouts.
      return (
        <svg {...common} fill="currentColor">
          <path
            fillRule="evenodd"
            clipRule="evenodd"
            d="M3.7 1.5h8.6A2.2 2.2 0 0 1 14.5 3.7v8.6a2.2 2.2 0 0 1-2.2 2.2H3.7a2.2 2.2 0 0 1-2.2-2.2V3.7A2.2 2.2 0 0 1 3.7 1.5ZM3.35 6.45v1.3h1.48v4.55h1.35V7.75h1.48v-1.3H3.35Zm8.95 1.2c-.36-.25-.84-.4-1.35-.4-.64 0-1.04.22-1.04.58 0 .38.36.54 1.14.78 1.02.3 1.64.78 1.64 1.72 0 1.16-.92 1.98-2.38 1.98-.78 0-1.48-.2-1.96-.52l.46-1.18c.42.26.96.44 1.48.44.62 0 1.02-.24 1.02-.64 0-.38-.32-.58-1.06-.8-1.02-.32-1.66-.8-1.66-1.7 0-1.08.88-1.86 2.26-1.86.7 0 1.3.16 1.74.42l-.39 1.18Z"
          />
        </svg>
      );

    case "javascript":
      // Rounded JS badge with crisp geometric evenodd cutouts.
      return (
        <svg {...common} fill="currentColor">
          <path
            fillRule="evenodd"
            clipRule="evenodd"
            d="M3.7 1.5h8.6A2.2 2.2 0 0 1 14.5 3.7v8.6a2.2 2.2 0 0 1-2.2 2.2H3.7a2.2 2.2 0 0 1-2.2-2.2V3.7A2.2 2.2 0 0 1 3.7 1.5Zm2.35 4.95h1.35v3.95c0 1.32-.8 2.02-1.98 2.02-.66 0-1.18-.18-1.56-.5l.52-1.12c.24.18.54.3.86.3.48 0 .8-.24.8-.8V6.45Zm6.25 1.2c-.36-.25-.84-.4-1.35-.4-.64 0-1.04.22-1.04.58 0 .38.36.54 1.14.78 1.02.3 1.64.78 1.64 1.72 0 1.16-.92 1.98-2.38 1.98-.78 0-1.48-.2-1.96-.52l.46-1.18c.42.26.96.44 1.48.44.62 0 1.02-.24 1.02-.64 0-.38-.32-.58-1.06-.8-1.02-.32-1.66-.8-1.66-1.7 0-1.08.88-1.86 2.26-1.86.7 0 1.3.16 1.74.42l-.39 1.18Z"
          />
        </svg>
      );

    case "python":
      // Interlocking dual-snake emblem (blue + gold in color/muted arms, single ink in monochrome).
      return (
        <svg {...common}>
          <path
            fill="currentColor"
            fillRule="evenodd"
            clipRule="evenodd"
            d="M7.92 1.5c-2.95 0-2.77 1.28-2.77 1.28v1.33h2.83v.4H4.02S2.1 4.29 2.1 7.31c0 3.02 1.67 2.91 1.67 2.91h1.0V8.81s-.05-1.67 1.64-1.67h2.81s1.58.03 1.58-1.53V3.03S11.04 1.5 7.92 1.5ZM6.35 2.4a.56.56 0 1 1 0 1.12.56.56 0 0 1 0-1.12Z"
          />
          <path
            fill="var(--cv-lang-color-2, currentColor)"
            fillRule="evenodd"
            clipRule="evenodd"
            d="M8.08 14.5c2.95 0 2.77-1.28 2.77-1.28v-1.33H8.02v-.4h3.96s1.92.22 1.92-2.8c0-3.02-1.67-2.91-1.67-2.91h-1.0v1.41s.05 1.67-1.64 1.67H6.78s-1.58-.03-1.58 1.53v2.58S4.96 14.5 8.08 14.5ZM9.65 13.6a.56.56 0 1 1 0-1.12.56.56 0 0 1 0 1.12Z"
          />
        </svg>
      );

    case "go":
      // Bold Go speed-mark silhouette.
      return (
        <svg {...common} fill="none" stroke="currentColor" strokeLinecap="round" strokeLinejoin="round">
          <path d="M1.4 6.2h2.1M1.9 8.2h1.3M1.3 10.2h2" strokeWidth="1.25" />
          <path d="M8.9 5.65A2.75 2.75 0 1 0 9.1 8.4H7.2" strokeWidth="1.55" />
          <ellipse cx="12.55" cy="8.15" rx="2.1" ry="2.65" strokeWidth="1.55" />
        </svg>
      );

    case "markdown":
      // Classic Markdown M + down-arrow frame.
      return (
        <svg {...common} fill="none" stroke="currentColor" strokeLinecap="round" strokeLinejoin="round">
          <rect x="1.5" y="3" width="13" height="10" rx="1.8" strokeWidth="1.35" />
          <path d="M3.7 10.4V5.6l1.95 2.25L7.6 5.6v4.8" strokeWidth="1.35" />
          <path d="M11.15 5.6v4.5M9.7 8.75l1.45 1.55 1.45-1.55" strokeWidth="1.35" />
        </svg>
      );

    case "html":
      // Tapered HTML5 shield with crisp geometric 5 cutout.
      return (
        <svg {...common} fill="currentColor">
          <path
            fillRule="evenodd"
            clipRule="evenodd"
            d="M2.55 1.75h10.9l-.98 10.6L8 14.25l-4.47-1.9-.98-10.6Zm2.5 2.55.34 4.15h3.95l-.14 1.65-1.2.36-1.2-.36-.08-.95H5.48l.16 1.95L8 11.8l2.36-.7.34-3.95H6.54l-.12-1.55h4.38l.12-1.3H5.05Z"
          />
        </svg>
      );

    case "css":
      // Crisp slightly slanted CSS selector hash.
      return (
        <svg {...common} fill="none" stroke="currentColor" strokeWidth="1.65" strokeLinecap="round">
          <path d="M6.4 2.5 4.8 13.5M11.2 2.5 9.6 13.5M2.8 6h10.8M2.4 10h10.8" />
        </svg>
      );

    case "data":
      // Structured config/data curly braces with center dot (JSON, TOML, YAML).
      return (
        <svg {...common} fill="none" stroke="currentColor" strokeLinecap="round" strokeLinejoin="round">
          <path
            d="M5.6 2.75c-1.15 0-1.6.55-1.6 1.55v1.9c0 .9-.5 1.45-1.35 1.8.85.35 1.35.9 1.35 1.8v1.9c0 1 .45 1.55 1.6 1.55"
            strokeWidth="1.5"
          />
          <path
            d="M10.4 2.75c1.15 0 1.6.55 1.6 1.55v1.9c0 .9.5 1.45 1.35 1.8-.85.35-1.35.9-1.35 1.8v1.9c0 1-.45 1.55-1.6 1.55"
            strokeWidth="1.5"
          />
          <circle cx="8" cy="8" r="1.2" fill="currentColor" stroke="none" />
        </svg>
      );

    case "shell":
      // Terminal frame with >_ prompt.
      return (
        <svg {...common} fill="none" stroke="currentColor" strokeLinecap="round" strokeLinejoin="round">
          <rect x="1.5" y="2.5" width="13" height="11" rx="2" strokeWidth="1.35" />
          <path d="m4.5 6.1 2.2 1.9-2.2 1.9M8.1 10h3.3" strokeWidth="1.4" />
        </svg>
      );

    case "sql":
      // Three-tier database cylinder.
      return (
        <svg
          {...common}
          fill="none"
          stroke="currentColor"
          strokeWidth="1.35"
          strokeLinecap="round"
          strokeLinejoin="round"
        >
          <ellipse cx="8" cy="4.2" rx="4.75" ry="1.8" />
          <path d="M3.25 4.2v7.6c0 1 2.13 1.8 4.75 1.8s4.75-.8 4.75-1.8V4.2" />
          <path d="M3.25 8c0 1 2.13 1.8 4.75 1.8s4.75-.8 4.75-1.8" />
        </svg>
      );

    case "image":
      // Framed landscape image glyph.
      return (
        <svg {...common} fill="none" stroke="currentColor" strokeLinecap="round" strokeLinejoin="round">
          <rect x="1.75" y="2.25" width="12.5" height="11.5" rx="2" strokeWidth="1.35" />
          <circle cx="5.5" cy="5.75" r="1.15" fill="currentColor" stroke="none" />
          <path d="m2.3 12 3.1-3.15 2.2 2.05 2.35-2.65 3.75 3.75" strokeWidth="1.35" />
        </svg>
      );

    case "video":
      // Framed play triangle glyph.
      return (
        <svg {...common} fill="none" stroke="currentColor" strokeLinecap="round" strokeLinejoin="round">
          <rect x="1.5" y="2.75" width="13" height="10.5" rx="2" strokeWidth="1.35" />
          <path d="M6.4 5.55 10.9 8l-4.5 2.45V5.55Z" fill="currentColor" stroke="none" />
        </svg>
      );

    case "log":
      // Structured log sheet with timestamp dots and lines.
      return (
        <svg {...common} fill="none" stroke="currentColor" strokeLinecap="round" strokeLinejoin="round">
          <rect x="2.25" y="1.75" width="11.5" height="12.5" rx="1.8" strokeWidth="1.3" />
          <circle cx="4.8" cy="5.3" r=".75" fill="currentColor" stroke="none" />
          <circle cx="4.8" cy="8.1" r=".75" fill="currentColor" stroke="none" />
          <circle cx="4.8" cy="10.9" r=".75" fill="currentColor" stroke="none" />
          <path d="M7.1 5.3h4.2M7.1 8.1h3.5M7.1 10.9h4.2" strokeWidth="1.25" />
        </svg>
      );

    case "text":
      // Folded-corner text page with crisp prose lines.
      return (
        <svg {...common} fill="none" stroke="currentColor" strokeLinecap="round" strokeLinejoin="round">
          <path d="M3.5 1.75h5.8l3.2 3.2v8.3a1 1 0 0 1-1 1h-8a1 1 0 0 1-1-1v-10.5a1 1 0 0 1 1-1Z" strokeWidth="1.3" />
          <path d="M9.2 1.9v3.1h3.1" strokeWidth="1.25" />
          <path d="M5.2 7.7h5.6M5.2 10.1h4.2" strokeWidth="1.25" />
        </svg>
      );
  }
}
