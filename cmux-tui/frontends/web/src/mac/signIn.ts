// The page before the page: scripts/signIn.mjs serves it until this browser has a cmux sign-in.
import { locale } from "../i18n";
import "./signIn.css";
import { m, type MacText } from "./strings";

const POLL_MS = 2_000;
const root = document.getElementById("sign-in")!;
document.documentElement.lang = locale();

const title = document.createElement("h1");
title.textContent = "cmux";
const text = document.createElement("p");
text.setAttribute("role", "status");
const button = document.createElement("button");
button.type = "button";
const link = document.createElement("a");
link.target = "_blank";
link.rel = "noopener noreferrer";
link.textContent = m("signInOpen");
link.hidden = true;
root.append(title, text, button, link);

const ask = async (path: string): Promise<{ state: string; link?: string }> => {
  try {
    const response = await fetch(path, { method: "POST" });
    return response.ok ? await response.json() : { state: "failed" };
  } catch {
    return { state: "offline" };
  }
};

function rest(message: MacText, action: MacText) {
  text.textContent = m(message);
  button.textContent = m(action);
  button.disabled = false;
  link.hidden = true;
}

let round = 0;
button.onclick = async () => {
  const mine = ++round;
  button.disabled = true;
  text.textContent = m("connecting");
  // Opened during the click, or the browser blocks it.
  const tab = window.open("", "_blank");
  if (tab) tab.opener = null;
  const started = await ask("/sign-in/start");
  if (!started.link) {
    tab?.close();
    return rest("signInFailed", "retry");
  }
  link.href = started.link;
  link.hidden = false;
  if (tab) tab.location.replace(started.link);
  text.textContent = m("signInConfirm");
  button.textContent = m("signInAgain");
  button.disabled = false;
  while (mine === round) {
    await new Promise((resolve) => setTimeout(resolve, POLL_MS));
    if (mine !== round) return;
    const { state } = await ask("/sign-in/poll");
    if (mine !== round) return;
    if (state === "done") return location.replace("/");
    if (state === "other") return rest("signInOther", "retry");
    if (state === "ended" || state === "failed") return rest("signInFailed", "retry");
  }
};
rest("signInBody", "signIn");
