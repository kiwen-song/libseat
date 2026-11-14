#!/usr/bin/env python3
"""Render app/assets/brand/icon.svg into iOS AppIcon sizes. Requires librsvg and Pillow."""
import json
from pathlib import Path
import subprocess
import tempfile

from PIL import Image

ROOT = Path(__file__).resolve().parents[2]
ICONS = ROOT / "app/ios/Runner/Assets.xcassets/AppIcon.appiconset"


def main():
    # iOS applies its own corner mask and requires opaque App Store artwork.
    artwork = (ROOT / "app/assets/brand/icon.svg").read_text().replace(
        '<rect width="512" height="512" rx="114"', '<rect width="512" height="512" rx="0"', 1)
    manifest = json.loads((ICONS / "Contents.json").read_text())
    with tempfile.TemporaryDirectory(prefix="zuoyue-icons-") as directory:
        source = Path(directory) / "icon.svg"
        source.write_text(artwork)
        for entry in manifest["images"]:
            size = round(float(entry["size"].split("x")[0]) * float(entry["scale"].removesuffix("x")))
            target = ICONS / entry["filename"]
            subprocess.run(["rsvg-convert", "-w", str(size), "-h", str(size), "-o", str(target), str(source)], check=True)
            with Image.open(target) as image:
                image.convert("RGB").save(target)
    print("iOS AppIcon artwork generated")


if __name__ == "__main__":
    main()
