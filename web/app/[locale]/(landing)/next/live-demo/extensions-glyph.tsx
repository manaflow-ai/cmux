import type { CSSProperties } from "react";

/** Chrome's extensions glyph: a rounded square with knobs on the top and the right and a notch on the left, 20x18. */
export function ExtensionsGlyph({
  className,
  style,
}: {
  className?: string;
  style?: CSSProperties;
}) {
  return (
    <svg className={className} style={style} width="20" height="18" viewBox="0 0 20 18" fill="none">
      <path
        d="M1.85 5.4a1.2 1.2 0 0 1 1.2-1.2H6.9a1.6 1.6 0 0 1 3.2 0h3.5a1.2 1.2 0 0 1 1.2 1.2V7.9a3.4 1.7 0 0 1 0 3.4v4.2a1.2 1.2 0 0 1-1.2 1.2H3.05a1.2 1.2 0 0 1-1.2-1.2V12.2a1.7 1.7 0 0 0 0-3.4Z"
        stroke="currentColor"
        strokeWidth="1.7"
        strokeLinejoin="round"
      />
    </svg>
  );
}
