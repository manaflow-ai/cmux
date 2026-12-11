import type { CSSProperties } from "react";

type MarkProps = {
  size?: number;
  className?: string;
  style?: CSSProperties;
};

/** Exact Claude Spark mark from agent-chat/src/agentBrands.generated.ts. */
export function ClaudeMark({
  size = 14,
  className,
  style,
  fill = "#D97757",
}: MarkProps & { fill?: string }) {
  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 94 94"
      fill={fill}
      className={className}
      style={style}
      aria-hidden="true"
    >
      <path d="m18.77 62.44 18.41-10.32.3-.9-.3-.51h-.9l-3.1-.19-10.52-.28-9.1-.38-8.86-.47-2.23-.47L.4 46.16l.2-1.37 1.87-1.26 2.69.23 5.92.42 8.9.61 6.43.38 9.56.99h1.52l.2-.61-.5-.38-.41-.38-9.21-6.24-9.97-6.57-5.2-3.8-2.8-1.93-1.4-1.78-.62-3.94 2.53-2.82 3.44.23.86.24 3.5 2.67 7.43 5.78 9.72 7.13 1.41 1.18.57-.39.1-.27-.67-1.08-5.26-9.53-5.61-9.72-2.53-4.03-.66-2.4c-.26-1-.4-1.83-.4-2.86L24.88.72 26.5.2l3.9.52 1.61 1.4 2.43 5.54 3.9 8.69 6.07 11.83 1.77 3.52.96 3.24.35.98h.61v-.56l.5-6.67.92-8.16.9-10.52.31-2.96 1.47-3.56 2.93-1.93 2.28 1.08 1.87 2.68-.25 1.73-1.11 7.23-2.18 11.32-1.42 7.6h.81l.96-.99 3.85-5.07 6.43-8.07 2.83-3.2 3.34-3.51 2.12-1.7h4.05l2.93 4.42-1.31 4.55-4.15 5.26-3.44 4.46-4.93 6.6-3.06 5.32.27.44.74-.06 11.13-2.4 6.02-1.07 7.18-1.23 3.24 1.5.36 1.56-1.27 3.14-7.69 1.88-9 1.83-13.42 3.16-.14.12.17.26 6.05.54 2.58.14h6.32l11.8.9 3.08 2.01L94 56.5l-.3 1.92-4.76 2.4-6.37-1.51-14.93-3.57-5.11-1.27h-.7v.43l4.24 4.17 7.84 7.05 9.77 9.1.5 2.25-1.26 1.79-1.32-.19-8.6-6.48-3.34-2.9-7.48-6.34h-.51V64l1.72 2.54 9.16 13.75.45 4.23-.65 1.36-2.38.84-2.58-.47-5.42-7.55-5.51-8.45-4.45-7.6-.54.33-2.65 28.3-1.22 1.45-2.83 1.08-2.38-1.78-1.26-2.91 1.26-5.78 1.52-7.5 1.22-5.97 1.1-7.42.69-2.47-.06-.17-.54.1-5.6 7.66-8.5 11.5-6.73 7.18-1.61.66-2.79-1.46.26-2.58 1.56-2.3 9.31-11.83 5.62-7.37 3.62-4.23-.04-.6-.2-.03L16.5 72.63l-4.4.56-1.93-1.78.26-2.91.9-.94z" />
    </svg>
  );
}

/** Exact OpenAI / Codex blossom mark from agentBrands.generated.ts. */
export function OpenAIMark({ size = 14, className, style }: MarkProps) {
  return (
    <svg
      width={size}
      height={size}
      viewBox="180.4 180.4 354.9 354.9"
      fill="currentColor"
      className={className}
      style={style}
      aria-hidden="true"
    >
      <path d="M508.7 317.4a90.2 90.2 0 0 0-110.4-110.5 90.2 90.2 0 0 0-151 40.5A90.2 90.2 0 0 0 207 398.3a90.2 90.2 0 0 0 110.5 110.5 90.2 90.2 0 0 0 151-40.5 90.2 90.2 0 0 0 40.3-150.9M471 244.8c16 16 22.6 37.8 19.8 58.6L415.6 260c-3.2-1.8-7-1.8-10.3 0l-87.9 50.8v-33.3c0-2.3 1.3-4.5 3.3-5.7l67-38.6a70 70 0 0 1 83.2 11.6m-113 66.3 40.4 23.4v46.7l-40.5 23.3-40.4-23.3v-46.7zm-93.1-41.4A69.7 69.7 0 0 1 377 215.6l-75 43.3a10 10 0 0 0-5.2 8.9v101.5L268 352.7a7 7 0 0 1-3.3-5.7zm-61.4 46.8a70 70 0 0 1 40.9-46.5v86.7c0 3.7 2 7 5 8.9l88 50.8-28.8 16.6a7 7 0 0 1-6.6 0l-67-38.6a70 70 0 0 1-31.5-78m41.4 154.4a70 70 0 0 1-19.8-58.6l75.1 43.3c3.2 1.9 7 1.9 10.2 0l88-50.7V438c0 2.4-1.3 4.6-3.3 5.7l-67 38.7a70 70 0 0 1-83.2-11.6m206.1-25A69.7 69.7 0 0 1 338.5 500l75.2-43.4c3.1-1.8 5-5.2 5-8.8V346.3l29 16.7c2 1.1 3.2 3.3 3.2 5.7zm61.4-46.7a70 70 0 0 1-40.9 46.5v-86.8c0-3.6-2-7-5.1-8.8l-88-50.8 28.9-16.6c2-1.2 4.5-1.2 6.5 0l67 38.6a70 70 0 0 1 31.6 78" />
    </svg>
  );
}

/** Exact Gemini star mark with multi-stop gradients (or monochrome fill for tab icons, 7.20.28 PM). */
export function GeminiMark({
  size = 14,
  className,
  style,
  idSuffix = "g",
  fill,
}: MarkProps & { idSuffix?: string; fill?: string }) {
  const path =
    "M11.04 19.32Q12 21.51 12 24q0-2.49.93-4.68.96-2.19 2.58-3.81t3.81-2.55Q21.51 12 24 12q-2.49 0-4.68-.93a12 12 0 0 1-3.81-2.58 12 12 0 0 1-2.58-3.81Q12 2.49 12 0q0 2.49-.96 4.68-.93 2.19-2.55 3.81a12 12 0 0 1-3.81 2.58Q2.49 12 0 12q2.49 0 4.68.96 2.19.93 3.81 2.55t2.55 3.81";
  if (fill) {
    return (
      <svg width={size} height={size} viewBox="0 0 24 24" className={className} style={style} aria-hidden="true">
        <path d={path} fill={fill} />
      </svg>
    );
  }
  return (
    <svg width={size} height={size} viewBox="0 0 24 24" className={className} style={style} aria-hidden="true">
      <defs>
        <linearGradient id={`gem-g1-${idSuffix}`} x1="7" y1="15.5" x2="11" y2="12" gradientUnits="userSpaceOnUse">
          <stop offset="0" stopColor="#08B962" stopOpacity="1" />
          <stop offset="1" stopColor="#08B962" stopOpacity="0" />
        </linearGradient>
        <linearGradient id={`gem-g2-${idSuffix}`} x1="8" y1="5.5" x2="11.5" y2="11" gradientUnits="userSpaceOnUse">
          <stop offset="0" stopColor="#F94543" stopOpacity="1" />
          <stop offset="1" stopColor="#F94543" stopOpacity="0" />
        </linearGradient>
        <linearGradient id={`gem-g3-${idSuffix}`} x1="3.5" y1="13.5" x2="17.5" y2="12" gradientUnits="userSpaceOnUse">
          <stop offset="0" stopColor="#FABC12" stopOpacity="1" />
          <stop offset="0.46" stopColor="#FABC12" stopOpacity="0" />
        </linearGradient>
      </defs>
      <path d={path} fill="#3186FF" />
      <path d={path} fill={`url(#gem-g1-${idSuffix})`} />
      <path d={path} fill={`url(#gem-g2-${idSuffix})`} />
      <path d={path} fill={`url(#gem-g3-${idSuffix})`} />
    </svg>
  );
}

/** Exact OpenCode mark from agentBrands.generated.ts. */
export function OpenCodeMark({ size = 14, className, style }: MarkProps) {
  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 240 300"
      fill="none"
      className={className}
      style={style}
      aria-hidden="true"
    >
      <path d="M180 60H60v180h120zm60 240H0V0h240z" fill="currentColor" fillRule="evenodd" />
      <path d="M180 240H60V120h120z" fill="currentColor" fillOpacity="0.35" />
    </svg>
  );
}

/** Exact Pi mark from agentBrands.generated.ts. */
export function PiMark({ size = 14, className, style }: MarkProps) {
  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 560 560"
      fill="currentColor"
      className={className}
      style={style}
      aria-hidden="true"
    >
      <path d="M420 280H280V140H0V0h420z" />
      <path d="M560 560H420V280h140z" />
      <path d="M140 560H0V140h140v140h140v140H140z" />
    </svg>
  );
}

/** Exact GitHub Copilot mark from agentBrands.generated.ts (used as bottom icon in Screenshot 6 rail). */
export function CopilotMark({ size = 14, className, style }: MarkProps) {
  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 24 24"
      fill="currentColor"
      className={className}
      style={style}
      aria-hidden="true"
    >
      <path d="M23.92 17c-.86 1.5-5.86 5.02-11.92 5.02S.94 18.49.08 17L0 16.74v-2.87l.05-.22c.38-.93 1.35-2.29 2.6-2.65.18-.43.42-1.06.65-1.52a10 10 0 0 1-.05-1.09c0-1.33.28-2.5 1.13-3.37q.6-.6 1.48-.95a9.5 9.5 0 0 1 6.12-2.09c2.73 0 4.76.96 6.16 2.1q.88.34 1.48.95c.85.86 1.13 2.03 1.13 3.36q0 .56-.05 1.09c.23.46.48 1.09.64 1.52 1.26.36 2.23 1.72 2.6 2.65l.06.22v2.87zm-11.75-6h-.34a4 4 0 0 1-.36.51c-.77.95-1.91 1.5-3.5 1.5-1.73 0-3-.36-3.79-1.26l-.08-.1-.1.1v6.58c1.44.78 4.51 2.18 8 2.18s6.57-1.4 8-2.18v-6.58l-.1-.1-.08.1c-.8.9-2.06 1.25-3.78 1.25-1.6 0-2.74-.54-3.51-1.49a4 4 0 0 1-.36-.5m2.33 3.25a1 1 0 0 1 1 1v2a1 1 0 0 1-1 1 1 1 0 0 1-1-1v-2a1 1 0 0 1 1-1m-5 0a1 1 0 0 1 1 1v2a1 1 0 0 1-1 1 1 1 0 0 1-1-1v-2a1 1 0 0 1 1-1" />
    </svg>
  );
}

/** Exact GitHub mark from agentBrands.generated.ts. */
export function GitHubMark({ size = 14, className, style }: MarkProps) {
  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 16 16"
      fill="currentColor"
      className={className}
      style={style}
      aria-hidden="true"
    >
      <path d="M6.77 11.33c-2.07-.25-3.52-1.74-3.52-3.66 0-.78.28-1.62.75-2.19a3.3 3.3 0 0 1 .06-2.06c.63-.08 1.47.25 1.97.7.6-.18 1.22-.28 1.99-.28q1.13 0 1.95.27a2.8 2.8 0 0 1 1.97-.69c.22.42.25 1.52.04 2.05.5.6.77 1.39.77 2.2 0 1.92-1.45 3.38-3.55 3.64.53.35.9 1.1.9 1.96v1.62c0 .47.38.73.85.55A7.9 7.9 0 0 0 16 8.03a8 8 0 1 0-16 0 7.9 7.9 0 0 0 5.17 7.42c.42.16.83-.12.83-.54v-1.25a2 2 0 0 1-.75.15c-1.03 0-1.64-.56-2.08-1.6-.17-.43-.36-.68-.72-.73q-.26-.03-.25-.18c0-.2.32-.33.63-.33.45 0 .84.28 1.25.86q.45.66 1.03.65c.58 0 .64-.14 1-.5q.38-.4.66-.65" />
    </svg>
  );
}

/** Crisp X mark for the X tab in Screenshot 3. */
export function XMark({ size = 13, className, style }: MarkProps) {
  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 24 24"
      fill="currentColor"
      className={className}
      style={style}
      aria-hidden="true"
    >
      <path d="M18.244 2.25h3.308l-7.227 8.26 8.502 11.24H16.17l-5.214-6.817L4.99 21.75H1.68l7.73-8.835L1.254 2.25H8.08l4.713 6.231zm-1.161 17.52h1.833L7.084 4.126H5.117z" />
    </svg>
  );
}

/** Monochrome harness mark shown inside agent chat tabs (Claude, Codex/OpenAI, Gemini, OpenCode, Copilot). */
export function HarnessTabIcon({
  provider = "claude",
  size = 12,
  className,
}: {
  provider?: "claude" | "openai" | "gemini" | "opencode" | "copilot";
  size?: number;
  className?: string;
}) {
  if (provider === "openai") return <OpenAIMark size={size} className={className} />;
  if (provider === "gemini") return <GeminiMark size={size} fill="currentColor" className={className} />;
  if (provider === "opencode") return <OpenCodeMark size={size - 1} className={className} />;
  if (provider === "copilot") return <CopilotMark size={size} className={className} />;
  return <ClaudeMark size={size} fill="currentColor" className={className} />;
}

/** The `>_` terminal glyph cmux draws on terminal tabs and headers. */
export function TerminalGlyph({ size = 13, className, style }: MarkProps) {
  return (
    <svg
      width={size}
      height={Math.round(size * 0.85)}
      viewBox="0 0 14 12"
      fill="none"
      className={className}
      style={style}
      aria-hidden="true"
    >
      <path
        d="M1.5 2L6 6L1.5 10"
        stroke="currentColor"
        strokeWidth="1.45"
        strokeLinecap="round"
        strokeLinejoin="round"
      />
      <path d="M8 10h4.2" stroke="currentColor" strokeWidth="1.45" strokeLinecap="round" />
    </svg>
  );
}
