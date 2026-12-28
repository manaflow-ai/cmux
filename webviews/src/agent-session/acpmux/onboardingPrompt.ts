import { isPageHidden } from "../../ui/visibleInterval";
import "./onboardingPrompt.css";

// The first tour turn uses the same text in the New Tab field and the chat transcript.
export const onboardingPromptText =
  "Add dark mode support across the dashboard and verify contrast in the live browser.";

const rhythm = [19, 24, 18, 26, 21, 19, 25, 22, 18, 24];
let layer: HTMLDivElement | undefined;
let frame: number | undefined;

function clear() {
  if (frame !== undefined) cancelAnimationFrame(frame);
  frame = undefined;
  layer?.remove();
  layer = undefined;
}

function prepare() {
  const fields = document.querySelectorAll<HTMLElement>(
    ".nt-field.acpmux-md-field, .acpmux-newtab-field.acpmux-md-field",
  );
  let field: HTMLElement | undefined;
  for (let i = 0; i < fields.length; i += 1) {
    const el = fields[i]!;
    if (el.offsetWidth > 20 && el.offsetHeight > 10 && getComputedStyle(el).visibility === "visible") {
      field = el;
      break;
    }
  }
  if (!field) return false;
  clear();
  layer = document.createElement("div");
  layer.className = "cmux-onb-prompt";
  layer.setAttribute("aria-hidden", "true");
  field.appendChild(layer);
  return true;
}

function start() {
  if (!layer?.isConnected && !prepare()) return false;
  const prompt = layer;
  if (!prompt || frame !== undefined) return false;
  let count = 0;
  let next = performance.now();
  function type(now: number) {
    frame = undefined;
    if (!prompt?.isConnected) return;
    if (isPageHidden(prompt.ownerDocument)) {
      count = onboardingPromptText.length;
      prompt.textContent = onboardingPromptText;
      return;
    }
    const previous = count;
    while (count < onboardingPromptText.length && now >= next) {
      next += onboardingPromptText[count] === " " ? 34 : rhythm[count % rhythm.length];
      count++;
    }
    if (count !== previous) {
      prompt.textContent = onboardingPromptText.slice(0, count);
    }
    if (count < onboardingPromptText.length) frame = requestAnimationFrame(type);
  }
  // Replace the placeholder and paint the first character in the same frame.
  type(next);
  return true;
}

export const onboardingPrompt = {
  prepare,
  start,
  clear,
  typedLength: () => (layer?.textContent === onboardingPromptText ? onboardingPromptText.length : -1),
};
