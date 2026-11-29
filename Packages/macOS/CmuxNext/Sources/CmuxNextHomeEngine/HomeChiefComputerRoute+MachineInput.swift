import Foundation

/// The person's input on a Cloud machine while they hold control, by the steps of `cmux cloud computer`
/// (cmux-tui cli/mcp/cloud_tools.rs DESKTOP_PRELUDE and desktop_step): the machine's own cmux Computer Use, run
/// through its exec as the Computer tab's session ``machineSession``, so x and y are pixels of the last frame
/// ``machineScreenCommand`` showed them. The session idles after each call, so the cursor the input draws on the
/// machine's display hides again at once: what moves while the person drives is theirs, not an agent's.
nonisolated extension HomeChiefComputerRoute {
    static let machineDesktopPrelude = ##"""
export HOME=/home/cmux PATH=/opt/cmux/current/bin:$PATH CMUX_COMPUTER_USE_SESSION=person; command -v cmux >/dev/null 2>&1 && cmux computer-use help 2>/dev/null | grep -q 'computer-use call' || { echo 'this machine has no cmux Computer Use: its cmux is too old for computer use' >&2; exit 127; }; cux() { cmux --json --session cloud computer-use "$@"; }; cu() { e=$(mktemp); out=$(cux call "$1" --args "$2" 2>"$e"); rc=$?; err=$(cat "$e"); rm -f "$e"; if [ "$rc" -ne 0 ]; then printf 'cmux computer-use %s: %s %s\n' "$1" "$out" "$err" | tail -c 800 >&2; return 1; fi; printf '%s\n' "$out"; }; shot() { e=$(mktemp); out=$(cux screenshot --out "$@" 2>"$e"); rc=$?; err=$(cat "$e"); rm -f "$e"; if [ "$rc" -ne 0 ] || [ ! -s "$1" ]; then printf 'cmux computer-use screenshot: %s %s\n' "$out" "$err" | tail -c 800 >&2; return 1; fi; printf '%s\n' "$out"; }; cu_shown() { e=$(mktemp); out=$(cux call "$1" --args "$2" 2>"$e"); rc=$?; if [ "$rc" -ne 0 ] && grep -q 'display screenshot' "$e" && mkdir -p "$(dirname /home/cmux/.cache/cmux-computer/panel.png)" && shot /home/cmux/.cache/cmux-computer/panel.png >/dev/null; then out=$(cux call "$1" --args "$2" 2>"$e"); rc=$?; fi; err=$(cat "$e"); rm -f "$e"; if [ "$rc" -ne 0 ]; then printf 'cmux computer-use %s: %s %s\n' "$1" "$out" "$err" | tail -c 800 >&2; return 1; fi; printf '%s\n' "$out"; }; CU_PICK='import json,os,struct,sys
def fail(m): sys.stderr.write(m+"\n"); sys.exit(1)
ws=[w for w in json.loads(os.environ["CU_WINDOWS"]).get("windows",[]) if w.get("on_screen",True) and not w.get("minimized")]
if not ws: fail("no window is on the screen")
a=json.loads(os.environ["CU_ARGS"])
if sys.argv[1]=="front":
  a["window_id"]=next((w for w in ws if w.get("focused")),ws[0])["window_id"]; print(json.dumps(a)); sys.exit()
if sys.argv[1]=="at":
  ds=json.loads(os.environ["CU_DISPLAYS"]).get("displays",[])
  d=next((d for d in ds if d.get("main")),ds[0] if ds else None)
  if not d: fail("the machine reports no display")
  try: sw=struct.unpack(">I",open(os.environ["CU_SCREEN"],"rb").read(24)[16:20])[0]
  except Exception: fail("take a screenshot first: x and y are pixels of your latest screenshot")
  f=d["frame"]; k=f["width"]/sw; p=[float(v) for v in os.environ["CU_POINTS"].split()]
  g=[(f["x"]+p[i]*k,f["y"]+p[i+1]*k) for i in range(0,len(p),2)]
  x,y=g[0]; hit=[w for w in ws if w["frame"]["x"]<=x<w["frame"]["x"]+w["frame"]["width"] and w["frame"]["y"]<=y<w["frame"]["y"]+w["frame"]["height"]]
  if not hit: fail("no window at (%g, %g) of the screenshot"%(p[0],p[1]))
  print(hit[0]["window_id"]); print(json.dumps({"frame":hit[0]["frame"],"global":g})); sys.exit()
plan=json.loads(os.environ["CU_PLAN"]); f=plan["frame"]; k=float(json.loads(os.environ["CU_SHOT"])["width"])/f["width"]
keys=os.environ["CU_KEYS"].split(); vals=[]
for gx,gy in plan["global"]: vals+=[round(min(max(gx-f["x"],0),f["width"]-1)*k),round(min(max(gy-f["y"],0),f["height"]-1)*k)]
a.update(zip(keys,vals)); a["window_id"]=sys.argv[2]; print(json.dumps(a))'; cu_front() { w=$(cu list_windows '{}') || return 1; a=$(CU_WINDOWS="$w" CU_ARGS="$2" python3 -c "$CU_PICK" front) || return 1; cu "$1" "$a"; }; cu_at() { w=$(cu list_windows '{}') && d=$(cu list_displays '{}') || return 1; p=$(CU_WINDOWS="$w" CU_DISPLAYS="$d" CU_SCREEN=/home/cmux/.cache/cmux-computer/panel.png CU_POINTS="$3" CU_ARGS='{}' python3 -c "$CU_PICK" at) || return 1; wid=$(printf '%s\n' "$p" | sed -n 1p); plan=$(printf '%s\n' "$p" | sed -n 2p); s=$(shot /home/cmux/.cache/cmux-computer/panel-window.png --window "$wid") || return 1; a=$(CU_WINDOWS="$w" CU_PLAN="$plan" CU_SHOT="$s" CU_KEYS="$2" CU_ARGS="$4" python3 -c "$CU_PICK" px "$wid") || return 1; cu "$1" "$a"; }; 
"""##

    /// The shell for `input`; nil for an input with nothing to do on the machine (a bare pointer move).
    public static func machineInputCommand(_ input: HomeChiefComputerInput) -> String? {
        let step: String
        switch input {
        case let .click(x, y, button, count):
            let name = button == 3 ? "right" : button == 2 ? "middle" : "left"
            step = "cu_shown click \(quoted(json(["x": x, "y": y, "button": name, "count": min(max(count, 1), 3)])))"
        case .move:
            return nil
        case let .drag(fromX, fromY, toX, toY):
            step = "cu_at drag 'from_x from_y to_x to_y' '\(fromX) \(fromY) \(toX) \(toY)' '{}'"
        case let .scroll(x, y, direction, amount):
            let lines = max(amount, 1)
            let (dx, dy) = switch direction {
            case "up": (0, -lines)
            case "left": (-lines, 0)
            case "right": (lines, 0)
            default: (0, lines)
            }
            step = "cu_at scroll 'x y' '\(x) \(y)' \(quoted(json(["dx": dx, "dy": dy])))"
        case let .type(text):
            step = "cu_front type_text \(quoted(json(["text": text])))"
        case let .key(keys):
            let chord = keys.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "+")
            step = "cu_front press_key \(quoted(json(["keys": chord])))"
        }
        return machineDesktopPrelude + step
    }

    private static func json(_ value: [String: Any]) -> String {
        // main-actor-ok: one input's args (a point, a key chord or a typed text); the order is read: sorted keys
        // write the same command bytes as Rust's desktop_step (serde_json's sorted map).
        (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    private static func quoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
