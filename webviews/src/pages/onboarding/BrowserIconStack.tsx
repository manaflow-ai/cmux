import type { CSSProperties } from "react";
import { fanSlot } from "./browserImportModel";
import "./browserImport.css";

export function BrowserIconStack({ icons }: { icons: readonly { name: string; src: string }[] }) {
  // Reserve the same fan while the first scan is in flight.
  const slots = icons.length ? icons : [null, null, null];
  return (
    <div className="bi-icon-stack" aria-hidden="true">
      {slots.map((browser, i) => {
        const slot = fanSlot(i, slots.length);
        const style = {
          "--fan-x": `${slot.x}px`,
          "--fan-y": `${slot.y}px`,
          "--fan-rot": `${slot.rot}deg`,
          "--fan-scale": slot.scale,
          "--fan-x-hover": `${(slot.x * 1.18).toFixed(1)}px`,
          "--fan-rot-hover": `${(slot.rot * 1.15).toFixed(1)}deg`,
          zIndex: slot.z,
        } as CSSProperties;
        return browser ? (
          <img key={browser.name} className="bi-stack-icon" src={browser.src} alt="" draggable={false} style={style} />
        ) : (
          <span key={i} className="bi-stack-icon bi-stack-placeholder" data-empty="" style={style} />
        );
      })}
    </div>
  );
}
