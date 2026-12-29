// The Run button of a shell code block (runbook.ts): mounted only once its block comes within a
// screen of the viewport, so a long runbook builds the buttons the reader can reach and none of
// the rest. The button sits in the block's language row, absolutely placed, so mounting it and its
// confirm state never moves the code. A destructive command asks first, in the same row.
import { hasIntersectionObserver, observeElementIntersection } from "../../ui/sharedIntersectionObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { fromTranscript, runAsks, runnableCommand } from "./runbook";

export type RunLabel = "run" | "runTitle" | "runAsk" | "runAskLines" | "runConfirm" | "runCancel" | "runSent";

export interface RunButtonHost {
  /** Sends `command` to a new terminal in the doc's repository (the host op needs this click);
   * rejects when the host refused it. */
  runBlock(command: string): Promise<void>;
  label(key: RunLabel): string;
}

/** The nearest ancestor that scrolls vertically, or null for the page itself. */
function scrollParent(element: Element): Element | null {
  for (let at = element.parentElement; at; at = at.parentElement) {
    const overflow = getComputedStyle(at).overflowY;
    if (overflow === "auto" || overflow === "scroll" || overflow === "overlay") return at;
  }
  return null;
}

/**
 * Mounts each watched block's controls once, when it first comes near the viewport, and stops
 * watching it then. `disconnect` (the editor's teardown) ends the observer.
 */
export class NearRunBlocks {
  private rootResolved = false;
  private root: Element | null = null;
  private readonly mounts = new Map<Element, () => void>();
  private readonly stops = new Map<Element, () => void>();
  private readonly deferred = new Set<Element>();
  private stopVisibility: (() => void) | undefined;

  constructor(private readonly editor: Element) {}

  private resolveRoot(): Element | null {
    if (!this.rootResolved) {
      this.root = scrollParent(this.editor);
      this.rootResolved = true;
    }
    return this.root;
  }

  private deferUntilVisible(element: Element): void {
    const stop = this.stops.get(element);
    if (stop) {
      this.stops.delete(element);
      stop();
    }
    this.deferred.add(element);
    if (this.stopVisibility) return;
    const doc = element.ownerDocument ?? this.editor.ownerDocument;
    this.stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) return;
      this.stopVisibility?.();
      this.stopVisibility = undefined;
      const ready = Array.from(this.deferred);
      this.deferred.clear();
      for (let i = 0; i < ready.length; i += 1) {
        const el = ready[i]!;
        const fn = this.mounts.get(el);
        this.forget(el);
        fn?.();
      }
    }, doc);
  }

  watch(element: Element, mount: () => void): void {
    this.stops.get(element)?.();
    this.stops.delete(element);
    this.deferred.delete(element);
    if (!hasIntersectionObserver(element)) {
      if (isPageHidden(element.ownerDocument)) {
        this.mounts.set(element, mount);
        this.deferUntilVisible(element);
        return;
      }
      return mount();
    }
    this.mounts.set(element, mount);
    const stop = observeElementIntersection(
      element,
      (entry) => {
        if (!entry.isIntersecting) return;
        if (isPageHidden(element.ownerDocument)) {
          this.deferUntilVisible(element);
          return;
        }
        const fn = this.mounts.get(element);
        this.forget(element);
        fn?.();
      },
      { root: this.resolveRoot(), rootMargin: "100% 0px" },
    );
    if (this.mounts.has(element) && !this.deferred.has(element)) this.stops.set(element, stop);
    else stop();
  }

  forget(element: Element): void {
    this.mounts.delete(element);
    this.deferred.delete(element);
    if (this.deferred.size === 0 && this.stopVisibility) {
      this.stopVisibility();
      this.stopVisibility = undefined;
    }
    const stop = this.stops.get(element);
    if (stop) {
      this.stops.delete(element);
      stop();
    }
  }

  disconnect(): void {
    this.stopVisibility?.();
    this.stopVisibility = undefined;
    this.deferred.clear();
    for (const stop of this.stops.values()) stop();
    this.stops.clear();
    this.mounts.clear();
    this.rootResolved = false;
    this.root = null;
  }
}

/**
 * The controls of one block: Run, or for a destructive command or one read from several transcript
 * lines the question and its Run and Cancel. `block` reads the block at click time, so an edited
 * block runs what it shows.
 */
export function runControls(host: RunButtonHost, block: () => { language: string; text: string }): HTMLElement {
  const command = () => {
    const { language, text } = block();
    return runnableCommand(language, text);
  };
  const row = document.createElement("span");
  row.className = "md-run";
  row.contentEditable = "false";
  const button = (className: string, text: string, onPress: () => void): HTMLButtonElement => {
    const element = document.createElement("button");
    element.type = "button";
    element.className = className;
    element.textContent = text;
    // The editor keeps its selection: a press on a control never moves the caret.
    element.addEventListener("mousedown", (event) => event.preventDefault());
    element.addEventListener("click", (event) => {
      event.preventDefault();
      event.stopPropagation();
      onPress();
    });
    return element;
  };
  // "Sent" only once the host took the command: a refused one (too long, the page closed) leaves Run.
  // Pointer gone before the answer: nothing would clear it, so it is not shown.
  let left = false;
  const send = (text: string) => {
    left = false;
    host.runBlock(text).then(
      () => {
        if (left || !row.isConnected || row.dataset.state === "ask") return;
        row.dataset.state = "sent";
        run.textContent = host.label("runSent");
      },
      (error: unknown) => console.warn("cmux markdown run", error),
    );
  };
  const idle = () => {
    delete row.dataset.state;
    run.textContent = host.label("run");
    row.replaceChildren(run);
  };
  const run = button("md-run-button", host.label("run"), () => {
    const text = command();
    if (!text) return;
    const lines = fromTranscript(block().language, text);
    if (!runAsks(text) && !lines) return send(text);
    row.dataset.state = "ask";
    const ask = document.createElement("span");
    ask.className = "md-run-ask";
    ask.textContent = host.label(runAsks(text) ? "runAsk" : "runAskLines");
    // The lines that would run, on hover.
    ask.title = text;
    // Confirm sends the command the question showed, and only while the block still holds it: a block
    // that changed meanwhile (an edit, a reload from disk) asks again for what it holds now.
    const confirm = button("md-run-button md-run-confirm", host.label("runConfirm"), () => {
      idle();
      if (command() === text) send(text);
    });
    row.replaceChildren(ask, confirm, button("md-run-button", host.label("runCancel"), idle));
    confirm.focus();
  });
  run.title = host.label("runTitle");
  // ui-allow: Esc cancels the row's own Run question; the row lives in the editor's DOM, outside any React scope.
  row.addEventListener("keydown", (event) => {
    if (event.key === "Escape" && row.dataset.state === "ask") {
      event.stopPropagation();
      idle();
    }
  });
  // "Sent" reads as the button's state until the pointer leaves it: no timer to stop.
  row.addEventListener("pointerleave", () => {
    left = true;
    if (row.dataset.state === "sent") idle();
  });
  row.append(run);
  return row;
}
