// Shared visual atoms for the 3-column model picker (QuickModelColumns): account avatar and
// check/plus glyphs.
import { AgentMark } from "../../shared/AgentMark";
import { initialOf } from "../quickModelMenuModel";
import type { Face } from "./avatarUtils";

const HUES = [250, 160, 30, 300, 200, 90];

export function Avatar({ face, size, badge }: { face?: Face; size: number; badge?: string }) {
  let sum = 0;
  for (let i = 0; i < (face?.id.length ?? 0); i++) sum += face!.id.charCodeAt(i);
  const hue = HUES[sum % HUES.length]!;
  const b = Math.round(size * 0.5);
  return (
    <span className="acpmux-cols-avatar-wrap" style={{ width: size, height: size }}>
      <span
        className="acpmux-cols-avatar"
        data-empty={face ? undefined : ""}
        aria-hidden="true"
        style={{
          width: size,
          height: size,
          fontSize: Math.round(size * 0.45),
          ...(face
            ? { background: `oklch(0.62 0.09 ${hue})` /* colour-allow: deterministic per-account avatar hue */ }
            : {}),
        }}
      >
        {!face || face.glyph === "person" ? (
          <svg width={size * 0.56} height={size * 0.56} viewBox="0 0 12 12">
            <circle cx="6" cy="4.2" r="2.1" fill="none" stroke="currentColor" strokeWidth="1.1" />
            <path
              d="M2.2 10.6c.6-2 2-3 3.8-3s3.2 1 3.8 3"
              fill="none"
              stroke="currentColor"
              strokeWidth="1.1"
              strokeLinecap="round"
            />
          </svg>
        ) : face.glyph === "key" ? (
          <svg width={size * 0.5} height={size * 0.5} viewBox="0 0 12 12">
            <circle cx="4" cy="6" r="2.4" fill="none" stroke="currentColor" strokeWidth="1.4" />
            <path d="M6.3 6H11M9.4 6v1.8" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" />
          </svg>
        ) : (
          initialOf(face.name)
        )}
      </span>
      {badge && (
        <span className="acpmux-cols-avatar-badge" style={{ width: b, height: b }}>
          <AgentMark agent={badge} size={Math.round(b * 0.72)} />
        </span>
      )}
    </span>
  );
}

export const CheckIcon = () => (
  <svg width="12" height="12" viewBox="0 0 12 12" aria-hidden="true">
    <path
      d="M2.5 6.2 5 8.6l4.6-5.2"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.6"
      strokeLinecap="round"
      strokeLinejoin="round"
    />
  </svg>
);

export const PlusIcon = () => (
  <svg width="12" height="12" viewBox="0 0 12 12" aria-hidden="true">
    <path d="M6 2v8M2 6h8" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" />
  </svg>
);
