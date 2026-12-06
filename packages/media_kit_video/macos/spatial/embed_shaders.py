#!/usr/bin/env python3
"""Immuch360 (IMMUCH360-NOTE.md, patches 18 and 22): writes the Swift files of the Metal sources of this folder.

SpatialShaders.metal is the Metal source of the Spatial passes, the one of the app's iOS player (mobile/ios/Runner/
Spatial/SpatialShaders.metal of github.com/freeKC/Immuch360), copied here as it was, then given the 360 view of renderer
C (patch 20: the part of the sphere an eye covers, renderer C's filters): SpatialMetalShaders.swift. ProjectionShaders.metal
is renderer C's stitches of the raw 360 cameras ported from common/renderer/projection_shaders.h (patch 22):
ProjectionMetalShaders.swift. The plugin compiles each when it is first needed (MTLDevice.makeLibrary(source:)), so that
neither Swift Package Manager nor CocoaPods has to build a .metal file. Run from this folder:

    python3 embed_shaders.py           # writes the Swift files
    python3 embed_shaders.py --check   # fails when a Swift file is not the one this script writes
"""

import hashlib
import pathlib
import sys

HERE = pathlib.Path(__file__).resolve().parent
PLUGIN = HERE.parent / "media_kit_video" / "Sources" / "media_kit_video" / "plugin" / "spatial"

# (Metal source, Swift file, Swift enum, what the source is)
EMBEDDED = [
    (
        "SpatialShaders.metal",
        "SpatialMetalShaders.swift",
        "SpatialMetalShaders",
        "// Immuch360 (IMMUCH360-NOTE.md, patch 18): written by macos/spatial/embed_shaders.py from\n"
        "// macos/spatial/SpatialShaders.metal, the Metal source of the app's iOS Spatial player with the 360 view of\n"
        "// renderer C (patch 20). Do not edit by hand.\n",
    ),
    (
        "ProjectionShaders.metal",
        "ProjectionMetalShaders.swift",
        "ProjectionMetalShaders",
        "// Immuch360 (IMMUCH360-NOTE.md, patch 22): written by macos/spatial/embed_shaders.py from\n"
        "// macos/spatial/ProjectionShaders.metal, renderer C's stitches of the raw 360 cameras ported from\n"
        "// common/renderer/projection_shaders.h. Do not edit by hand.\n",
    ),
]


def swift_text(source: str, enum: str, comment: str) -> str:
    metal = (HERE / source).read_text(encoding="utf-8")
    if '"""#' in metal:
        raise SystemExit(f"{source} holds the end of a Swift raw string")
    digest = hashlib.sha256(metal.encode("utf-8")).hexdigest()
    return (
        comment + f"// SHA-256 of the Metal source: {digest}\n"
        "\n"
        f"enum {enum} {{\n"
        f'  static let sha256 = "{digest}"\n'
        "\n"
        '  static let source = #"""\n'
        f"{metal}"
        '"""#\n'
        "}\n"
    )


def main() -> int:
    check = "--check" in sys.argv[1:]
    failed = False
    for source, target_name, enum, comment in EMBEDDED:
        target = PLUGIN / target_name
        text = swift_text(source, enum, comment)
        if check:
            current = target.read_text(encoding="utf-8") if target.exists() else ""
            if current != text:
                print(f"{target_name} is not the one embed_shaders.py writes from {source}: run the script")
                failed = True
            else:
                print(f"{target_name} matches {source}")
            continue
        target.write_text(text, encoding="utf-8")
        print(f"wrote {target}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
