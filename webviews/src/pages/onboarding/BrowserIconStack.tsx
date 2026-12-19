import type { CSSProperties } from "react";
import { fanSlot } from "./browserImportModel";
import "./browserImport.css";

export function BrowserIconStack({ icons }: { icons: readonly { name: string; src: string }[] }) {
  return (
    <div className="bi-icon-stack" aria-hidden="true">
      {icons.map((browser, i) => {
        const slot = fanSlot(i, icons.length);
        return (
          <img
            key={browser.name}
            className="bi-stack-icon"
            src={browser.src}
            alt=""
            draggable={false}
            style={
              {
                "--fan-x": `${slot.x}px`,
                "--fan-y": `${slot.y}px`,
                "--fan-rot": `${slot.rot}deg`,
                "--fan-scale": slot.scale,
                "--fan-x-hover": `${(slot.x * 1.18).toFixed(1)}px`,
                "--fan-rot-hover": `${(slot.rot * 1.15).toFixed(1)}deg`,
                zIndex: slot.z,
              } as CSSProperties
            }
          />
        );
      })}
    </div>
  );
}
