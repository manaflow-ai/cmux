import { createRoot } from "react-dom/client";
import { locale } from "../i18n";
import { MacApp } from "./MacApp";
import "./mac.css";

document.documentElement.lang = locale();
createRoot(document.getElementById("root")!).render(<MacApp />);
