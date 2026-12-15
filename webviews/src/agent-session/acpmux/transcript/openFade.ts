// The fade a chat read cold opens with, for both transcript lists (VirtualTranscript.tsx, list/AnchoredList.tsx).
import { MOTION_MS } from "../../../motion/scale.generated";
import { entranceAllowed } from "../../shared/pageReveal";

/// Longest a cold-opened chat takes to fade in (Leo 2026-10-21: "a fast fade in").
const CHAT_OPEN_FADE_MS = 150; // motion-allow: ceiling on the host's fade-in token (micro, 120 ms)

/// Fades in a cold-opened chat's transcript over the host's fade-in token (motion scale's micro
/// step), at most CHAT_OPEN_FADE_MS: opacity only, from the frame rows first draw. None when motion
/// is off or the token is 0 (Reduce Motion, ui.animationSpeed off), or the page is away (entranceAllowed).
export function fadeInOpenedChat(node: HTMLElement | null): Animation | undefined {
  if (!node || typeof node.animate !== "function" || !entranceAllowed()) return undefined;
  if (window.matchMedia?.("(prefers-reduced-motion: reduce)").matches) return undefined;
  const style = getComputedStyle(document.documentElement);
  const token = style.getPropertyValue("--agent-motion-in").trim();
  const value = Number.parseFloat(token);
  const asked = !token || !Number.isFinite(value) ? MOTION_MS.micro : token.endsWith("ms") ? value : value * 1000;
  const duration = Math.min(asked, CHAT_OPEN_FADE_MS);
  if (!(duration > 0)) return undefined;
  return node.animate([{ opacity: 0 }, { opacity: 1 }], {
    duration,
    easing: style.getPropertyValue("--agent-ease-out").trim() || "ease-out",
  });
}
