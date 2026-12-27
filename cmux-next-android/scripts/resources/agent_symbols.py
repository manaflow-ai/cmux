"""Convert the shared Regular-M glyphs to Android vectors without bundling the SVG template."""
import re
import sys
from pathlib import Path
from xml.etree import ElementTree as ET


def vector(source: Path) -> str:
    root = ET.parse(source)
    paths = root.findall(".//{*}g[@id='Symbols']/{*}g[@id='Regular-M']/{*}path")
    if len(paths) != 1 or set(paths[0].attrib) != {"d"}:
        raise ValueError(f"Unexpected template in {source.name}")
    data = paths[0].attrib["d"]
    if not re.fullmatch(r"[MLCZ0-9.,\s-]+", data):
        raise ValueError(f"Expected absolute SVG paths in {source.name}")
    values = [float(n) for n in re.findall(r"-?[0-9]+(?:\.[0-9]+)?", data)]
    if not values or len(values) % 2:
        raise ValueError(f"Invalid coordinate list in {source.name}")
    xs, ys = values[::2], values[1::2]
    size = max(max(xs) - min(xs), max(ys) - min(ys))
    dx = (size - min(xs) - max(xs)) / 2
    dy = (size - min(ys) - max(ys)) / 2
    return f"""<vector xmlns:android="http://schemas.android.com/apk/res/android"
    android:width="24dp" android:height="24dp"
    android:viewportWidth="{size:.3f}" android:viewportHeight="{size:.3f}">
    <group android:translateX="{dx:.4f}" android:translateY="{dy:.4f}">
        <path android:fillColor="#FF000000" android:pathData="{data}" />
    </group>
</vector>
"""


def generate(catalog: Path, output: Path) -> None:
    output.mkdir(parents=True, exist_ok=True)
    for name in ("claude", "codex"):
        source = catalog / f"cmux.agent.{name}.symbolset" / f"cmux.agent.{name}.svg"
        (output / f"agent_{name}.xml").write_text(vector(source), encoding="utf-8")
    for name in ("stack", "stack.fill", "panes.fill", "sidebar", "sidebar.fill"):
        base = f"cmux.workspaces.{name}"
        source = catalog / f"{base}.symbolset" / f"{base}.svg"
        (output / f"workspaces_{name.replace('.', '_')}.xml").write_text(vector(source), encoding="utf-8")


if __name__ == "__main__":
    generate(Path(sys.argv[1]), Path(sys.argv[2]))
