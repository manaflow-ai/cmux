// Separate module from TerminalCursorPicker.tsx so Fast Refresh keeps component-only exports
// (scripts/check-refresh-exports.mjs).

export type CursorShapeValue = "block" | "bar" | "underline" | "block_hollow";

export type CursorShapeOption = {
  readonly value: CursorShapeValue;
  readonly label: string;
};

export const TERMINAL_CURSOR_STYLE_KEY = "terminal.cursorStyle";
export const TERMINAL_CURSOR_BLINK_KEY = "terminal.cursorBlink";
export const TERMINAL_FONT_FAMILY_KEY = "terminal.fontFamily";

export const TERMINAL_CURSOR_KEYS: ReadonlySet<string> = new Set([
  TERMINAL_CURSOR_STYLE_KEY,
  TERMINAL_CURSOR_BLINK_KEY,
]);

export const CURSOR_SHAPE_OPTIONS: readonly CursorShapeOption[] = [
  { value: "block", label: "Block" },
  { value: "bar", label: "Bar" },
  { value: "underline", label: "Underline" },
  { value: "block_hollow", label: "Hollow" },
];

export function isCursorShape(value: unknown): value is CursorShapeValue {
  return value === "block" || value === "bar" || value === "underline" || value === "block_hollow";
}

export function cursorStatusSummary(style: unknown, blink: unknown): string {
  const shapeOption = CURSOR_SHAPE_OPTIONS.find((opt) => opt.value === style);
  if (!shapeOption && blink !== "on" && blink !== "off") return "Ghostty config";
  const shapeText = shapeOption ? shapeOption.label : "Ghostty shape";
  const blinkText = blink === "on" ? "Blinking" : blink === "off" ? "Steady" : "Ghostty blink";
  return `${shapeText} · ${blinkText}`;
}
