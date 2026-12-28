export const CONTEXT_LABELS = {
  computer: "composer.computer",
  folder: "composer.folder",
  local: "composer.thisMac",
  chooseComputer: "composer.chooseComputer",
  chooseFolder: "composer.chooseFolder",
  chooseFolderMenu: "composer.addFolder",
  folderSearch: "composer.folderSearch",
  cloud: "composer.cloud",
  connectSSH: "composer.connectSSH",
  addComputer: "composer.addComputer",
  newCloudMachine: "composer.newCloudMachine",
  newChatHere: "composer.newChatHere",
  machine: "composer.machine",
  chooseMachine: "composer.chooseMachine",
  noProject: "project.noFolder",
  newProject: "project.new",
  environment: "composer.environment",
} as const;

/// A name split for a cut in the middle: the head takes the ellipsis, the tail always shows. Names
/// under 7 characters are not split (they fit, or a cut would leave nothing to read). The tail is
/// the name's last word when that word is 3 to 10 characters ("atlas-web-checkout-service" reads
/// "atlas-we…service", never "…ervice"); otherwise a third of the name, 3 to 6 characters.
export function splitForMiddleTruncation(value: string): [string, string] {
  let hasSurrogate = false;
  for (let i = 0; i < value.length; i += 1) {
    const c = value.charCodeAt(i);
    if (c >= 0xd800 && c <= 0xdfff) {
      hasSurrogate = true;
      break;
    }
  }
  if (!hasSurrogate) {
    if (value.length < 7) return [value, ""];
    let separator = -1;
    for (let i = value.length - 1; i >= 0; i -= 1) {
      const c = value.charCodeAt(i);
      if (c === 45 || c === 95 || c === 46 || c === 32) {
        separator = i;
        break;
      }
    }
    const word = value.length - 1 - separator;
    const tail =
      separator > 0 && word >= 3 && word <= 10 ? word : Math.min(6, Math.max(3, Math.floor(value.length / 3)));
    return [value.slice(0, -tail), value.slice(-tail)];
  }
  const chars = Array.from(value);
  if (chars.length < 7) return [value, ""];
  let separator = -1;
  for (let i = chars.length - 1; i >= 0; i -= 1) {
    const ch = chars[i];
    if (ch === "-" || ch === "_" || ch === "." || ch === " ") {
      separator = i;
      break;
    }
  }
  const word = chars.length - 1 - separator;
  const tail = separator > 0 && word >= 3 && word <= 10 ? word : Math.min(6, Math.max(3, Math.floor(chars.length / 3)));
  return [chars.slice(0, -tail).join(""), chars.slice(-tail).join("")];
}

/// The folder chip's face while no folder is picked, on every target (This Mac, Cloud, another
/// machine): No folder, a settled choice in the same weight as a picked folder. The chat starts
/// in a folder of its own there (this Mac's private agent-home folder, the machine's work folder),
/// and Choose folder stays an optional row in the chip's menu. Leo, 2026-11-09: "this no folder
/// selected should be, like, good as well." test/composer-no-folder-chip.test.tsx keeps the old
/// placeholder face from coming back.
export const emptyFolderLabel = CONTEXT_LABELS.noProject;

/// The size name a location menu keeps when the person drags it (ui/PopupResize.tsx), or none. Only a
/// list that grows with the person's data resizes: the folder list does, the Computer menu (a few
/// places) keeps its fit, like the other fixed composer menus.
export function locationMenuResize(kind: "computer" | undefined): { id: string } | undefined {
  return kind === "computer" ? undefined : { id: "composer.location" };
}
