"""Identify the app's main stack in the call graph printed by macOS sample."""
import re


THREAD = re.compile(r"^\s*\d+\s+Thread_\d+\b")
MAIN = re.compile(r":\s*(?:Main Thread|com\.apple\.main-thread)(?:\s|$)")


def main_stack(lines):
    """Return the main thread header and whether the passkey call was sampled."""
    header = None
    has_frame = blocked = False
    for line in lines:
        if THREAD.match(line):
            if header:
                break
            if MAIN.search(line):
                header = line.strip()
        elif header:
            if line.startswith("Total number in stack"):
                break
            if line.lstrip().startswith("+"):
                has_frame = True
                blocked |= "isDeviceConfiguredForPasskeys" in line
    return (header if has_frame else None), blocked
