import Foundation

/// The person's input on a Cloud machine, by the steps of `cmux cloud computer` (cloud_tools.rs
/// DESKTOP_PRELUDE and desktop_step), run through the machine's exec while they hold control. The
/// capture scope stays on desktop afterwards: this runs beside the screen reads, and putting it back
/// could change it under one of them.
extension HomeChiefComputerRoute {
    private static let machineDesktopPrelude = ##"""
export HOME=/home/cmux PATH=/opt/cmux/current/bin:$PATH DISPLAY=:99 XAUTHORITY=/home/cmux/.cache/cmux-display/Xauthority-99 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/cmux-agent-a11y-99/bus; command -v cmux-cua >/dev/null 2>&1 || { echo 'this machine has no cmux-cua: it is too old for computer use' >&2; exit 127; }; cmux-cua status >/dev/null 2>&1 || sudo -n systemctl start cmux-agent-cua.service >/dev/null 2>&1 || { echo 'the computer-use driver did not start (systemctl status cmux-agent-cua.service)' >&2; exit 1; }; cua() { e=$(mktemp); out=$(cmux-cua call "$1" "$2" 2>"$e"); rc=$?; err=$(cat "$e"); rm -f "$e"; first=$(printf '%s\n' "$out" | sed -n '/[^[:space:]]/{p;q;}'); case "$first" in '{'*|'✅'*|'Agent cursor '*) ok=1 ;; *) ok= ;; esac; if [ "$rc" -ne 0 ] || [ -z "$ok" ] || printf '%s\n' "$out" | grep -Eq '^  "(code|error)"[[:space:]]*:|^[{][[:space:]]*"(code|error)"[[:space:]]*:'; then printf 'cmux-cua %s: %s %s\n' "$1" "$out" "$err" | tail -c 800 >&2; return 1; fi; printf '%s\n' "$out"; }; cua_scope=$(cmux-cua call get_config '{}' 2>/dev/null | sed -n 's/^[[:space:]]*"capture_scope":[[:space:]]*"\([a-z]*\)".*/\1/p'); if [ "$cua_scope" != desktop ]; then cua set_config '{"capture_scope":"desktop"}' >/dev/null || exit 1; fi; CUA_PICK='import json,os,sys
ws=[w for w in json.loads(os.environ["CUA_WINDOWS"]).get("windows",[]) if w.get("pid") and w.get("is_on_screen",True)]
ws.sort(key=lambda w:-w.get("z_index",0))
at=os.environ["CUA_AT"].split()
if at:
    px,py=float(at[0]),float(at[1])
    ws=[w for w in ws if w["x"]<=px<w["x"]+w["width"] and w["y"]<=py<w["y"]+w["height"]]
if not ws: sys.exit("no app window there on the desktop: open one with open_url, or take a screenshot")
w=ws[0]; a=json.loads(os.environ["CUA_ARGS"])
for k,o,n in (("x","x","width"),("from_x","x","width"),("to_x","x","width"),("y","y","height"),("from_y","y","height"),("to_y","y","height")):
    if k in a: a[k]=int(min(max(a[k]-w[o],0),w[n]-1))
a.update(pid=w["pid"],window_id=w["window_id"],delivery_mode="foreground")
print(json.dumps(a))'; cua_win() { j=$(cua list_windows '{"on_screen_only":true}') || return 1; a=$(CUA_WINDOWS="$j" CUA_AT="$1" CUA_ARGS="$3" python3 -c "$CUA_PICK") || return 1; cua "$2" "$a"; }; pointer_to() { out=$(agent-desktop --headed mouse-move --xy "$1,$2" 2>&1); printf '%s' "$out" | grep -q '"ok":true' || { printf 'agent-desktop mouse-move: %s\n' "$out" | tail -c 600 >&2; return 1; }; cua move_cursor "{\"x\":$1,\"y\":$2}"; }; app_windows() { cmux-cua call list_windows '{"on_screen_only":true}' 2>/dev/null | python3 -c 'import json,sys;print(sum(1 for w in json.load(sys.stdin).get("windows",[]) if w.get("pid")))' 2>/dev/null || echo 0; }; chief_chrome() { c=$(python3 -c 'import json;print(json.load(open("/etc/cmux/roles.json"))["roles"]["browser"]["env"]["CMUX_BROWSER_HOST_CHROMIUM"])' 2>/dev/null); [ -x "$c" ] || c=$(command -v google-chrome-stable || command -v google-chrome || command -v chromium); [ -n "$c" ] || { echo 'this machine has no Chrome' >&2; return 1; }; n0=$(app_windows); setsid -f "$c" --user-data-dir=/home/cmux/.cache/cmux-computer/chrome --no-first-run --no-default-browser-check --force-renderer-accessibility --window-position=0,0 --window-size=1280,800 --new-window "$1" >/dev/null 2>&1 </dev/null; end=$(($(date +%s) + 8)); while [ "$(date +%s)" -lt "$end" ]; do [ "$(app_windows)" -gt "$n0" ] && { echo '{"opened":true}'; return 0; }; sleep 0.25; done; echo 'Chrome showed no new window in 8 s' >&2; return 1; }; 
"""##

    /// Punctuation keys by the character they type, as keysym names.
    package static let punctuation: [Character: String] = [
        "-": "minus", "=": "equal", ",": "comma", ".": "period", "/": "slash", ";": "semicolon",
        "'": "apostrophe", "[": "bracketleft", "]": "bracketright", "\\": "backslash", "`": "grave", " ": "space",
        // What Shift makes of a key (`charactersIgnoringModifiers` keeps Shift): ctrl+shift+question.
        "!": "exclam", "@": "at", "#": "numbersign", "$": "dollar", "%": "percent", "^": "asciicircum",
        "&": "ampersand", "*": "asterisk", "(": "parenleft", ")": "parenright", "_": "underscore", "+": "plus",
        "{": "braceleft", "}": "braceright", "|": "bar", ":": "colon", "\"": "quotedbl", "<": "less",
        ">": "greater", "?": "question", "~": "asciitilde",
    ]

    private static let punctuationByKeysym: [String: String] = {
        var map: [String: String] = [:]
        map.reserveCapacity(punctuation.count)
        for (character, name) in punctuation {
            map[name] = String(character)
        }
        return map
    }()

    /// The shell for `input`; nil for an input with nothing to do on the machine (a bare pointer move).
    public static func machineInputCommand(_ input: HomeChiefComputerInput) -> String? {
        let step: String
        switch input {
        case let .click(x, y, button, count):
            let name = button == 3 ? "right" : button == 2 ? "middle" : "left"
            let payload = "{\"button\":\"\(name)\",\"x\":\(x),\"y\":\(y)}"
            let one = "cua click \(quoted(payload))"
            switch min(max(count, 1), 3) {
            case 2: step = "\(one) && \(one)"
            case 3: step = "\(one) && \(one) && \(one)"
            default: step = one
            }
        case .move:
            return nil
        case let .drag(fromX, fromY, toX, toY):
            let payload = "{\"from_x\":\(fromX),\"from_y\":\(fromY),\"to_x\":\(toX),\"to_y\":\(toY)}"
            step = onWindow("\(fromX) \(fromY)", "drag", payload)
        case let .scroll(x, y, direction, amount):
            let payload = "{\"amount\":\(max(amount, 1)),\"by\":\"line\",\"direction\":\(jsonString(direction)),\"x\":\(x),\"y\":\(y)}"
            step = onWindow("\(x) \(y)", "scroll", payload)
        case let .type(text):
            let payload = "{\"text\":\(jsonString(text))}"
            step = onWindow("", "type_text", payload)
        case let .key(keys):
            let parts = keys.split(separator: "+").map { machineKey($0.trimmingCharacters(in: .whitespaces)) }
            if parts.count == 1 {
                step = onWindow("", "press_key", "{\"key\":\(jsonString(parts[0]))}")
            } else {
                var payload = "{\"keys\":["
                for (index, part) in parts.enumerated() {
                    if index > 0 { payload.append(",") }
                    payload.append(jsonString(part))
                }
                payload.append("]}")
                step = onWindow("", "hotkey", payload)
            }
        }
        return machineDesktopPrelude + step
    }

    /// A key name of ``HomeChiefComputerKeys`` (xdotool's) as `cmux-cua` names it: lower case, Page Up and Down as
    /// `pageup` and `pagedown`, and a punctuation keysym it does not know (`apostrophe`, `question`) as its character.
    package static func machineKey(_ name: String) -> String {
        switch name {
        case "Prior": return "pageup"
        case "Next": return "pagedown"
        case "space": return "space"
        default:
            if let character = punctuationByKeysym[name] { return character }
            return name.lowercased()
        }
    }

    private static func onWindow(_ at: String, _ tool: String, _ jsonPayload: String) -> String {
        "cua_win \(quoted(at)) \(tool) \(quoted(jsonPayload))"
    }

    /// Direct JSON string literal matching `JSONSerialization.data(withJSONObject:)` escaping (including `\/`).
    private static func jsonString(_ text: String) -> String {
        var copy = text
        return copy.withUTF8 { buf in
            var needsEscape = false
            for i in 0..<buf.count {
                let b = buf[i]
                if b < 0x20 || b == 0x22 || b == 0x5C || b == 0x2F {
                    needsEscape = true
                    break
                }
            }
            if !needsEscape { return "\"\(text)\"" }
            var out: [UInt8] = []
            out.reserveCapacity(buf.count + 8)
            out.append(0x22)
            let hex: [UInt8] = [0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x61, 0x62, 0x63, 0x64, 0x65, 0x66]
            for i in 0..<buf.count {
                let b = buf[i]
                switch b {
                case 0x22: out.append(0x5C); out.append(0x22)
                case 0x5C: out.append(0x5C); out.append(0x5C)
                case 0x2F: out.append(0x5C); out.append(0x2F)
                case 0x08: out.append(0x5C); out.append(0x62)
                case 0x0C: out.append(0x5C); out.append(0x66)
                case 0x0A: out.append(0x5C); out.append(0x6E)
                case 0x0D: out.append(0x5C); out.append(0x72)
                case 0x09: out.append(0x5C); out.append(0x74)
                case 0x00..<0x20:
                    out.append(0x5C); out.append(0x75); out.append(0x30); out.append(0x30)
                    out.append(hex[Int(b >> 4)])
                    out.append(hex[Int(b & 0x0F)])
                default:
                    out.append(b)
                }
            }
            out.append(0x22)
            return String(decoding: out, as: UTF8.self)
        }
    }

    private static func quoted(_ text: String) -> String {
        if !text.utf8.contains(0x27) { return "'\(text)'" }
        return "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
