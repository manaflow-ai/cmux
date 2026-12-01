// The production icon, as GitHub shows the cmux app, whatever this build's channel.
import appIconUrl from "../../../../assets/prod/cmux-engine-black-web-apple-touch-180.png";

export function EngineAppIcon(props: { readonly className?: string }) {
  return <img src={appIconUrl} alt="" className={props.className} />;
}
