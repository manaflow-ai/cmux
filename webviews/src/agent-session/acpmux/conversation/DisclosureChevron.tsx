// Message, thought and inner tool rows draw their disclosure chevron after the visible label words.
// A top-level tool row instead places the same glyph at the row edge, after its status and duration
// metadata. Both use the shared disclosure gap and glyph tokens in conversation.css; the browser
// geometry tests measure the two row grammars separately. This carries Leo's 2026-11-25 decision:
// "chevron spacing bad".
import { ChevronRight } from "./icons";

export function DisclosureChevron({
  open,
  look = "tool",
  reserved = false,
}: {
  open: boolean;
  /// `tool`: a tool row's chevron, shown on hover while closed; `worked`: the turn header's, always shown.
  look?: "tool" | "worked";
  /// Holds the chevron's slot unseen (a running turn's header, WorkingFor.tsx).
  reserved?: boolean;
}) {
  const part = look === "worked" ? "cv-worked__chevron" : "cv-tool__chevron";
  const state = open ? " is-open" : look === "tool" ? " is-hover" : "";
  return (
    <ChevronRight
      size={14}
      className={`cv-disclosure-chevron ${part} cv-rotor${state}${reserved ? " is-reserved" : ""}`}
    />
  );
}
