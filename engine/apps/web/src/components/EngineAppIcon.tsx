// The cmux app icon, whatever this build's channel.
import appIconUrl from "../cmux/cmux-app-icon-180.png";

export function EngineAppIcon(props: { readonly className?: string }) {
  return <img src={appIconUrl} alt="" className={props.className} />;
}
