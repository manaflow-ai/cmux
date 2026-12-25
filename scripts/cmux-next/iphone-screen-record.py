"""Record a USB-connected iPhone's screen to a .mov until SIGINT or SIGTERM.

The iPhone's screen is the capture device QuickTime's New Movie Recording uses: CoreMediaIO
lists it once a process allows screen capture devices. For phones that `devicectl device
capture screen-record` refuses ("Screen Recording is not supported by this device").
Needs PyObjC (pyobjc-framework-AVFoundation) and the terminal's camera access; it never
opens a window.

usage: iphone-screen-record.py OUT.mov [--udid-hint TEXT] | --list
"""
import ctypes, signal, sys, time
import AVFoundation, CoreMedia, Foundation
from PyObjCTools import AppHelper

cmio = ctypes.CDLL("/System/Library/Frameworks/CoreMediaIO.framework/CoreMediaIO")
class Addr(ctypes.Structure):
    _fields_ = [("sel", ctypes.c_uint32), ("scope", ctypes.c_uint32), ("elem", ctypes.c_uint32)]
def fourcc(s): return int.from_bytes(s.encode(), "big")
addr = Addr(fourcc("yes "), fourcc("glob"), 0)
allow = ctypes.c_uint32(1)
rc = cmio.CMIOObjectSetPropertyData(ctypes.c_uint32(1), ctypes.byref(addr), 0, None, 4, ctypes.byref(allow))
if rc: print(f"allow screen capture devices failed: {rc}", file=sys.stderr)

def devices():
    found = list(AVFoundation.AVCaptureDevice.devicesWithMediaType_(AVFoundation.AVMediaTypeMuxed))
    return [d for d in found if "iOS" in (d.modelID() or "") or "iPhone" in (d.localizedName() or "")]

args = sys.argv[1:]
hint = None
if "--udid-hint" in args:
    i = args.index("--udid-hint"); hint = args[i + 1]; del args[i:i + 2]
deadline = time.time() + 15
found = []
while time.time() < deadline:
    Foundation.NSRunLoop.currentRunLoop().runUntilDate_(Foundation.NSDate.dateWithTimeIntervalSinceNow_(0.5))
    found = devices()
    if found and (hint is None or any(hint.lower() in (d.uniqueID() or "").lower() for d in found)):
        break
for d in found:
    print(f"device: {d.localizedName()} id={d.uniqueID()} model={d.modelID()}", file=sys.stderr)
if "--list" in args or not args:
    sys.exit(0)
pick = [d for d in found if hint is None or hint.lower() in (d.uniqueID() or "").lower()]
if not pick:
    print("no iPhone screen device", file=sys.stderr); sys.exit(3)
device = pick[0]
session = AVFoundation.AVCaptureSession.alloc().init()
inp, err = AVFoundation.AVCaptureDeviceInput.deviceInputWithDevice_error_(device, None)
if inp is None:
    print(f"input failed: {err}", file=sys.stderr); sys.exit(4)
session.addInput_(inp)
out = AVFoundation.AVCaptureMovieFileOutput.alloc().init()
session.addOutput_(out)
session.startRunning()
# The iPhone's stream starts a moment after the session: recording before its first frame fails (-11805).
for _ in range(20):
    Foundation.NSRunLoop.currentRunLoop().runUntilDate_(Foundation.NSDate.dateWithTimeIntervalSinceNow_(0.25))
    conn = out.connectionWithMediaType_(AVFoundation.AVMediaTypeVideo)
    if conn is not None and conn.isActive() and session.isRunning():
        break
print(f"running={session.isRunning()} conn={out.connectionWithMediaType_(AVFoundation.AVMediaTypeVideo)}", file=sys.stderr)

# A launch or rotation changes the stream's format, which ends a movie file ("maximum allowable
# length", a discontinuity): each one starts the next segment, and the segments are joined at the end.
target = Foundation.NSURL.fileURLWithPath_(args[0]).path()
stem, _, ext = target.rpartition(".")
segments = []
stopping = False


def next_segment():
    path = f"{stem}.part{len(segments):02d}.{ext}"
    segments.append(path)
    out.startRecordingToOutputFileURL_recordingDelegate_(Foundation.NSURL.fileURLWithPath_(path), delegate)


def join():
    import os, subprocess, tempfile
    kept = [p for p in segments if os.path.exists(p) and os.path.getsize(p) > 0]
    if not kept:
        return
    if len(kept) == 1:
        os.replace(kept[0], target)
        return
    with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False) as listing:
        for p in kept:
            listing.write(f"file '{p}'\n")
    # Re-encoded: the segments' sizes differ (a rotation), which a stream copy can't join.
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "concat", "-safe", "0", "-i", listing.name,
                    "-vf", "scale=1080:-2:force_original_aspect_ratio=decrease,pad=ceil(iw/2)*2:ceil(ih/2)*2",
                    "-c:v", "libx264", "-preset", "veryfast", "-pix_fmt", "yuv420p", "-an", target], check=False)
    for p in kept:
        os.remove(p)
    os.remove(listing.name)


class Delegate(Foundation.NSObject):
    def captureOutput_didFinishRecordingToOutputFileAtURL_fromConnections_error_(self, o, url, conns, error):
        print(f"segment {url.path()} error={error}", file=sys.stderr, flush=True)
        if stopping:
            session.stopRunning()
            join()
            print(f"finished {target}", file=sys.stderr, flush=True)
            AppHelper.stopEventLoop()
        else:
            next_segment()


def stop(*_):
    global stopping
    stopping = True
    out.stopRecording()


delegate = Delegate.alloc().init()
next_segment()
print("recording", file=sys.stderr, flush=True)
signal.signal(signal.SIGINT, stop)
signal.signal(signal.SIGTERM, stop)
AppHelper.runConsoleEventLoop(installInterrupt=False, maxTimeout=0.2)
